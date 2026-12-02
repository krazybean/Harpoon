import Foundation

// Runtime state classification (UC-002). A pure function from evidence to a state, so every case is testable without a runtime.
//
// The failure it exists for: an engine that is alive and serving but whose communication endpoints (Docker, management and control
// sockets, its lock pathname) have vanished. The old rule was "a live process that is not ready is starting", so that engine read as
// "starting" forever, and the desktop waited out its startup timeout for something that was never going to happen.
//
// States (existing vocabulary, plus `stopping`, which consumers already tolerate and which nothing produced):
//   stopped   nothing is running and nothing claims to be
//   starting  an engine is alive, not ready, and younger than the startup grace: it may still become ready
//   running   an engine is alive and Docker answers; `reasons` may still list endpoints that are missing (a degraded-but-serving runtime)
//   stopping  an engine is alive and a stop was requested
//   stale     runtime metadata names a process that is not a live Harpoon, and nothing else is alive
//   failed    nothing is alive and the runtime recorded a failure
//   degraded  EITHER an engine is alive, older than the startup grace, and not ready (the UC-001 case: it may well still be serving its
//             applications through forwarded ports), OR a socket exists with no engine behind it
// `live` says which: it is true whenever an engine process or a lock holder exists, so nothing may start, stop or repair on a degraded
// state without looking at it.

struct RuntimeEvidence {
    var pidRecorded = false            // runtime.pid exists
    var processAlive = false           // ...and names a live process
    var processIsHarpoon = false       // ...that is a Harpoon engine
    var lockHeld = false               // the namespace lock (or the legacy lock) is held by someone
    var ageSeconds: Double? = nil      // best available age of the engine (see ageSource); nil when none can be established
    var dockerSocketExists = false
    var managementSocketExists = false
    var controlSocketExists = false
    var dockerReady = false            // the daemon answered /_ping
    var dockerUnverified = false       // readiness could not be probed (sandboxed caller)
    var stopRequested = false          // the stop file exists
    var failureRecorded = false
}

struct RuntimeClassification: Equatable {
    var state: String
    var reasons: [String] = []
    var missingEndpoints: [String] = []
    var live = false
}

/// What a process scan found. Opt-in (`status --verify`): a scan is cheap but not free, and the status poll must stay cheap.
struct OwnershipVerification: Equatable {
    var ran = false
    var complete = true
    var socketOwnerPids: [Int32] = []   // processes holding a socket bound to one of the endpoints (the engine)
    var diskWriterPids: [Int32] = []    // other processes with the disk image open for writing (the engine's virtualization helper)
    var unreadablePids: [Int32] = []    // this user's processes the scan could not inspect (why `complete` is false)
}

enum RuntimeClassifier {
    /// The engine gives up on a boot after 120 s (RuntimeConfig.bootTimeout) and exits; the launcher and provisioning add some more.
    /// An engine younger than this and not ready is genuinely starting. One older than this is not, whatever its process says.
    static let startupGraceSeconds: Double = 180
    /// Only inside a test namespace (HARPOON_TEST_TMPDIR) may the grace be shortened, so a test need not wait three minutes. Never in production.
    static func startupGrace() -> Double {
        let env = ProcessInfo.processInfo.environment
        if env["HARPOON_TEST_TMPDIR"] != nil, let raw = env["HARPOON_TEST_STARTUP_GRACE"], let v = Double(raw), v >= 0 { return v }
        return startupGraceSeconds
    }

    static func missingEndpoints(_ e: RuntimeEvidence) -> [String] {
        var m: [String] = []
        if !e.dockerSocketExists { m.append("docker") }
        if !e.managementSocketExists { m.append("management") }
        if !e.controlSocketExists { m.append("control") }
        return m
    }

    private static func endpointReasons(_ e: RuntimeEvidence) -> [String] {
        var r: [String] = []
        if !e.dockerSocketExists { r.append("docker-socket-missing") }
        if !e.managementSocketExists { r.append("management-socket-missing") }
        if !e.controlSocketExists { r.append("control-socket-missing") }
        return r
    }

    static func classify(_ e: RuntimeEvidence) -> RuntimeClassification {
        let identified = e.processAlive && e.processIsHarpoon
        let live = identified || e.lockHeld
        if live {
            var reasons: [String] = []
            // Metadata and observation disagree: say so, whatever the state turns out to be.
            if !identified { reasons.append(e.pidRecorded ? "pid-file-stale" : "pid-file-missing") }
            if identified && !e.lockHeld { reasons.append("lock-not-held") }
            if e.stopRequested {
                return RuntimeClassification(state: "stopping", reasons: reasons + ["stop-requested"], missingEndpoints: missingEndpoints(e), live: true)
            }
            if e.dockerSocketExists && e.dockerReady {
                // Serving. Endpoints beyond Docker that are gone are reported, not escalated: scripts and the desktop wait for `running`.
                return RuntimeClassification(state: "running", reasons: reasons + endpointReasons(e).filter { $0 != "docker-socket-missing" }, missingEndpoints: missingEndpoints(e), live: true)
            }
            if e.dockerUnverified {
                // Not provable either way from here: never claim ready, and never claim degraded without evidence.
                return RuntimeClassification(state: "starting", reasons: reasons + ["docker-readiness-unverified"], missingEndpoints: missingEndpoints(e), live: true)
            }
            if let age = e.ageSeconds, age >= startupGrace() {
                var r = reasons + ["engine-not-ready-after-startup"]
                r.append(e.dockerSocketExists ? "docker-not-answering" : "docker-socket-missing")
                r += endpointReasons(e).filter { $0 != "docker-socket-missing" }
                return RuntimeClassification(state: "degraded", reasons: r, missingEndpoints: missingEndpoints(e), live: true)
            }
            return RuntimeClassification(state: "starting", reasons: reasons + (e.ageSeconds == nil ? ["process-age-unknown"] : []) + ["startup-in-progress"],
                                         missingEndpoints: missingEndpoints(e), live: true)
        }
        if e.failureRecorded { return RuntimeClassification(state: "failed", reasons: ["runtime-failure-recorded"]) }
        if e.pidRecorded { return RuntimeClassification(state: "stale", reasons: ["pid-file-stale"]) }
        if e.dockerSocketExists { return RuntimeClassification(state: "degraded", reasons: ["socket-without-runtime"], missingEndpoints: missingEndpoints(e)) }
        return RuntimeClassification(state: "stopped")
    }

    /// Folds what a process scan found into a classification. The scan can only ADD evidence of a live engine, or say it could not tell:
    /// it never turns a live engine into a stopped one.
    static func reconcile(_ c: RuntimeClassification, recordedPid: Int32?, with v: OwnershipVerification) -> RuntimeClassification {
        guard v.ran else { return c }
        var r = c
        if !v.complete { r.reasons.append("ownership-unverifiable") }
        let found = !v.socketOwnerPids.isEmpty || !v.diskWriterPids.isEmpty
        if !c.live && found {
            // The metadata says nothing is running; the processes say otherwise (a deleted pid file, a replaced one, a foreground engine).
            r.state = "degraded"
            r.live = true
            r.reasons = r.reasons.filter { $0 != "pid-file-stale" && $0 != "socket-without-runtime" } + ["engine-found-without-metadata"]
            if c.state == "stale" { r.reasons.append("pid-file-stale") }
        } else if c.live, !v.socketOwnerPids.isEmpty, let pid = recordedPid, !v.socketOwnerPids.contains(pid) {
            r.reasons.append("ownership-mismatch")
        }
        return r
    }
}
