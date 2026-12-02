import Foundation
import Virtualization
import Darwin

// MARK: - Paths

enum HarpoonPaths {
    // Production persistent location MUST be ~/Library/Application Support/Harpoon.
    // Never silently fall back to /tmp for persistent Docker data — /tmp is ephemeral.
    // Temporary root allowed ONLY when explicitly enabled for tests/harnesses via env override.
    static var isTestFallbackEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["HARPOON_ALLOW_TMP_FALLBACK"] == "1" || env["HARPOON_TEST_MODE"] == "1" || env["HARPOON_TEST_TMPDIR"] != nil
    }
    static var testFallbackDir: URL {
        if let custom = ProcessInfo.processInfo.environment["HARPOON_TEST_TMPDIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return URL(fileURLWithPath: "/tmp/harpoon-runtime")
    }
    static var appSupportDir: URL {
        if let custom = ProcessInfo.processInfo.environment["HARPOON_TEST_TMPDIR"], !custom.isEmpty {
            let dir = URL(fileURLWithPath: custom)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
            return dir
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let primary = home.appendingPathComponent("Library/Application Support/Harpoon")
        if isTestFallbackEnabled {
            // Test/development: allow fallback to /tmp when primary not writable
            let fm = FileManager.default
            if fm.fileExists(atPath: primary.path) {
                if fm.isWritableFile(atPath: primary.path) { return primary }
                let fallback = testFallbackDir
                try? fm.createDirectory(at: fallback, withIntermediateDirectories: true, attributes: nil)
                if fm.isWritableFile(atPath: fallback.path) { return fallback }
                return primary
            } else {
                do {
                    try fm.createDirectory(at: primary, withIntermediateDirectories: true, attributes: nil)
                    return primary
                } catch {
                    let fallback = testFallbackDir
                    try? fm.createDirectory(at: fallback, withIntermediateDirectories: true, attributes: nil)
                    return fallback
                }
            }
        } else {
            // Production/Finder: never choose /tmp automatically
            return primary
        }
    }
    static var pidFile: URL { appSupportDir.appendingPathComponent("runtime.pid") }
    static var jsonFile: URL { appSupportDir.appendingPathComponent("runtime.json") }
    static var logFile: URL { appSupportDir.appendingPathComponent("harpoon.log") }
    static var logFilePrev: URL { appSupportDir.appendingPathComponent("harpoon.log.1") }
    /// What the running engine has stated once this session (HARPOON_RUNNING and so on). Survives the log rotating. See SessionMarkers.
    static var markersFile: URL { appSupportDir.appendingPathComponent("runtime.markers") }
    static var configFile: URL { appSupportDir.appendingPathComponent("config.json") }
    // The two locks live in HarpoonRoots.lockDir (persistent in production, the test root under HARPOON_TEST_TMPDIR); every other name
    // below lives in HarpoonRoots.runDir: /tmp in production, the test root under HARPOON_TEST_TMPDIR.
    static var lockPath: String { HarpoonRoots.lockDir + "/harpoon.lock" }
    /// The pre-UC-001 lock. Production only. Taken by a new engine only if it exists, never created (it carries no safety of its own).
    static var legacyLockPath: String? { HarpoonRoots.testRoot == nil ? HarpoonRoots.runDir + "/harpoon.lock" : nil }
    static var dockerSocketPath: String { HarpoonRoots.runDir + "/harpoon-docker.sock" }
    static var controlSocketPath: String { HarpoonRoots.runDir + "/harpoon-control" }
    static var mgmtSocketPath: String { HarpoonRoots.runDir + "/harpoon-mgmt.sock" }
    static var lifecycleLockPath: String { HarpoonRoots.lockDir + "/harpoon-lifecycle.lock" }
    static var stopFilePath: String { HarpoonRoots.runDir + "/harpoon-stop" }
}

final class LifecycleControlLock {
    private let fd: Int32

    init?() {
        guard PrivateDirectory.ensure(HarpoonRoots.lockDir) == nil else { return nil }
        let opened = open(HarpoonPaths.lifecycleLockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard opened >= 0, flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            if opened >= 0 { close(opened) }
            return nil
        }
        fd = opened
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}

struct HarpoonUserConfig: Codable {
    var cpus: Int?
    var memory: Int?
    var diskSize: String? // Stage 3C: e.g. "16G", "8GiB"
}

func configFilePath() -> String {
    // Production: only primary ~/Library/...; fallback only when explicitly enabled for tests
    var candidates = [HarpoonPaths.configFile.path]
    if HarpoonPaths.isTestFallbackEnabled && HarpoonRoots.testRoot == nil {
        candidates.append("/tmp/harpoon-runtime/config.json")
        candidates.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Harpoon/config.json").path)
        candidates.append(HarpoonPaths.testFallbackDir.appendingPathComponent("config.json").path)
    }
    for cand in candidates {
        if FileManager.default.fileExists(atPath: cand) { return cand }
    }
    return HarpoonPaths.configFile.path
}

func loadUserConfig() -> (HarpoonUserConfig?, String?) {
    let path = configFilePath()
    guard FileManager.default.fileExists(atPath: path) else { return (nil, nil) }
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        return (nil, "cannot read \(path)")
    }
    if data.isEmpty { return (HarpoonUserConfig(), nil) }
    do {
        let c = try JSONDecoder().decode(HarpoonUserConfig.self, from: data)
        return (c, nil)
    } catch {
        return (nil, "\(error)")
    }
}

func saveUserConfig(_ cfg: HarpoonUserConfig) -> String? {
    let path = HarpoonPaths.configFile.path
    try? FileManager.default.createDirectory(at: HarpoonPaths.appSupportDir, withIntermediateDirectories: true, attributes: nil)
    do {
        let data = try JSONEncoder().encode(cfg)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        return nil
    } catch {
        return "\(error)"
    }
}

struct RuntimeMetadata: Codable {
    let pid: Int32
    let startedAt: String
    let cpus: Int
    let memoryMiB: Int
    let diskPath: String
    let socketPath: String
    let uuid: String
    let binary: String
    let diskIdentity: String?
    let diskResolvedPath: String?
    var failure: RuntimeFailure?
    /// Where the forwarder dials the guest; absent unless the address was discovered (see `ForwardTarget`).
    var forwardTarget: ForwardTarget? = nil
    /// The kernel and initramfs this VM was started with, so a disk expansion can restart it with the same ones. Absent for VMs started by older builds.
    var kernelPath: String? = nil
    var initramfsPath: String? = nil
}

struct RuntimeFailure: Codable {
    let category: String
    let message: String
    let source: String
    let occurredAt: String
    let underlyingError: String?
}

/// Publish (or withdraw, with nil or an unusable address) the forwarder's guest address in this engine's own runtime.json.
/// Only the engine that wrote the file may change it: a file that names another pid is left alone.
func recordForwardTarget(_ address: String?) {
    guard var metadata = readMetadata(), metadata.pid == getpid() else { return }
    if let a = address, isUsableForwardAddress(a) {
        metadata.forwardTarget = ForwardTarget(address: a, source: "discovered", recordedAt: ISO8601DateFormatter().string(from: Date()))
    } else {
        metadata.forwardTarget = nil
    }
    guard let data = try? JSONEncoder().encode(metadata) else { return }
    try? data.write(to: HarpoonPaths.jsonFile, options: .atomic)
}

func recordRuntimeFailure(_ failure: RuntimeFailure) {
    guard var metadata = readMetadata() else { return }
    metadata.failure = failure
    guard let data = try? JSONEncoder().encode(metadata) else { return }
    try? data.write(to: HarpoonPaths.jsonFile, options: .atomic)
}

// MARK: - Process checks

func isProcessAlive(pid: Int32) -> Bool {
    if kill(pid, 0) == 0 { return true }
    if errno == EPERM { return true }
    // fallback: proc_pidpath (works even when sandbox blocks ps/kill via shell)
    var buf = [CChar](repeating: 0, count: 4096)
    let ret = proc_pidpath(pid, &buf, UInt32(buf.count))
    return ret > 0
}

func isHarpoonProcess(pid: Int32) -> Bool {
    // Primary: proc_pidpath (no shellout, sandbox-safe, PID safety)
    var buf = [CChar](repeating: 0, count: 4096)
    let ret = proc_pidpath(pid, &buf, UInt32(buf.count))
    if ret > 0 {
        let path = String(cString: buf)
        if path.lowercased().contains("harpoon") { return true }
        // also check if still harpoon by path basename
        if URL(fileURLWithPath: path).lastPathComponent.lowercased().contains("harpoon") { return true }
        // proc_pidpath succeeded but not harpoon -> not harpoon
        // fall back to ps for edge cases where binary was moved
    }
    // Fallback: ps (may be blocked in sandbox, but try)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-o", "comm=", "-p", "\(pid)"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus == 0 {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let out = String(data: data, encoding: .utf8) {
                let comm = out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !comm.isEmpty && comm.contains("harpoon") { return true }
            }
        }
        let proc2 = Process()
        proc2.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc2.arguments = ["-o", "args=", "-p", "\(pid)"]
        let pipe2 = Pipe()
        proc2.standardOutput = pipe2
        proc2.standardError = FileHandle.nullDevice
        try proc2.run()
        proc2.waitUntilExit()
        let data2 = pipe2.fileHandleForReading.readDataToEndOfFile()
        if let out2 = String(data: data2, encoding: .utf8) {
            if out2.lowercased().contains("harpoon") { return true }
        }
        // if proc_pidpath earlier failed but ps also failed, conservatively assume not harpoon
        return false
    } catch {
        return false
    }
}

/// True while an engine holds the namespace lock, or an older engine holds the legacy lock. A missing file is "not held". This is a
/// cheap probe for status and for `start`; it is NOT the ownership test (that is EngineOwnership plus the process scan).
func isLockHeld() -> Bool {
    func held(_ path: String) -> Bool {
        let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }
    return held(HarpoonPaths.lockPath) || (HarpoonPaths.legacyLockPath.map(held) ?? false)
}

func dockerSocketReady() -> Bool { dockerSocketProbe(path: HarpoonPaths.dockerSocketPath).answered }

// MARK: - Metadata helpers

func readPIDFile() -> Int32? {
    var candidates = [HarpoonPaths.pidFile.path]
    if HarpoonPaths.isTestFallbackEnabled && HarpoonRoots.testRoot == nil {
        candidates.append("/tmp/harpoon-runtime/runtime.pid")
        candidates.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Harpoon/runtime.pid").path)
        candidates.append(HarpoonPaths.testFallbackDir.appendingPathComponent("runtime.pid").path)
    }
    for cand in candidates {
        if let s = try? String(contentsOfFile: cand, encoding: .utf8) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let v = Int32(trimmed) { return v }
        }
    }
    return nil
}

func readMetadata() -> RuntimeMetadata? {
    var candidates = [HarpoonPaths.jsonFile.path]
    if HarpoonPaths.isTestFallbackEnabled && HarpoonRoots.testRoot == nil {
        candidates.append("/tmp/harpoon-runtime/runtime.json")
        candidates.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Harpoon/runtime.json").path)
        candidates.append(HarpoonPaths.testFallbackDir.appendingPathComponent("runtime.json").path)
    }
    for cand in candidates {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: cand)),
           let m = try? JSONDecoder().decode(RuntimeMetadata.self, from: data) {
            return m
        }
    }
    return nil
}

func diskIdentity(at path: String) -> String? {
    var st = stat()
    guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    return "\(st.st_dev):\(st.st_ino)"
}

enum DiskIdentityCheck: Equatable {
    case matches
    /// Metadata written by a Harpoon that did not record disk identity.
    case unrecorded
    case changed
}

func checkDiskIdentity(_ metadata: RuntimeMetadata) -> DiskIdentityCheck {
    guard let recordedPath = metadata.diskResolvedPath, let expected = metadata.diskIdentity else { return .unrecorded }
    let currentPath = URL(fileURLWithPath: metadata.diskPath).standardized.resolvingSymlinksInPath().path
    guard currentPath == recordedPath else { return .changed }
    return diskIdentity(at: currentPath) == expected ? .matches : .changed
}

func ensureAppSupport() -> String? {
    let dir = HarpoonPaths.appSupportDir
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        // verify writable
        if !FileManager.default.isWritableFile(atPath: dir.path) {
            return "Application Support directory not writable: \(dir.path) — check permissions (production persistent storage must be under ~/Library/Application Support/Harpoon, not /tmp)"
        }
        return nil
    } catch {
        if HarpoonPaths.isTestFallbackEnabled {
            return nil
        }
        return "Failed to create Application Support directory \(dir.path): \(error) — Persistent user disk must live under ~/Library/Application Support/Harpoon; /tmp is ephemeral and not used in production (enable HARPOON_ALLOW_TMP_FALLBACK=1 only for tests)"
    }
}

/// Before a start: the previous run's log becomes history (harpoon.log -> .1 -> ... -> .N, the oldest dropped). The engine rotates the same
/// chain on its own while it runs, so one policy (LogPolicy) bounds what is kept.
func rotateLog() {
    let path = HarpoonPaths.logFile.path
    if FileManager.default.fileExists(atPath: path) { _ = LogRotation.rotate(path: path, keep: LogPolicy.fromEnvironment().keep) }
    unlink(path + ".next")   // left by an engine that died mid-rotation
}

/// The markers of the engine session that is alive now, or nil. A marker file of an engine that has exited (or whose pid was reused) is
/// history, never evidence about the current session.
func liveSessionMarkers() -> SessionMarkers? {
    guard let m = SessionMarkerFile.read(path: HarpoonPaths.markersFile.path) else { return nil }
    let alive = isProcessAlive(pid: m.pid)
    let current = m.isCurrent(processAlive: alive, processIsHarpoon: alive && isHarpoonProcess(pid: m.pid), processStart: alive ? DiskInUse.startTime(of: m.pid) : nil)
    return current ? m : nil
}

/// Whether the engine that is alive now has stated any of `names`: from its session markers; or, for an engine that predates them, from a
/// bounded window of its log (its start and its latest lines; never the whole file). Never true for an engine that is not alive.
func engineStated(_ names: [String], engineAlive: Bool, logPaths: [String] = [HarpoonPaths.logFile.path]) -> Bool {
    if let m = liveSessionMarkers() { return names.contains { m.has($0) } }
    guard engineAlive else { return false }
    for path in logPaths {
        if let window = BoundedLog.window(path: path), names.contains(where: { window.contains($0) }) { return true }
    }
    return false
}

func engineAliveNow() -> Bool {
    if let p = readPIDFile(), isProcessAlive(pid: p), isHarpoonProcess(pid: p) { return true }
    return isLockHeld()
}

func parseResourceArgs(_ args: [String]) -> (cpus: Int?, memory: Int?, kernel: String?, initramfs: String?, disk: String?, diskSize: String?, passthrough: [String]) {
    var cpus: Int? = nil
    var memory: Int? = nil
    var kernel: String? = nil
    var initramfs: String? = nil
    var disk: String? = nil
    var diskSize: String? = nil
    var passthrough: [String] = []
    var i = 0
    while i < args.count {
        let a = args[i]
        if (a == "--cpus" || a == "--cpu") && i+1 < args.count {
            if let v = Int(args[i+1]) { cpus = v } else { cpus = -1 }
            passthrough.append(a); passthrough.append(args[i+1])
            i += 2
        } else if a == "--memory" && i+1 < args.count {
            if let v = Int(args[i+1]) { memory = v } else { memory = -1 }
            passthrough.append(a); passthrough.append(args[i+1])
            i += 2
        } else if a == "--kernel" && i+1 < args.count {
            kernel = args[i+1]; passthrough.append(a); passthrough.append(args[i+1]); i += 2
        } else if a == "--initramfs" && i+1 < args.count {
            initramfs = args[i+1]; passthrough.append(a); passthrough.append(args[i+1]); i += 2
        } else if a == "--disk" && i+1 < args.count {
            disk = args[i+1]; passthrough.append(a); passthrough.append(args[i+1]); i += 2
        } else if a == "--disk-size" && i+1 < args.count {
            diskSize = args[i+1]; i += 2
        } else if a.hasPrefix("--disk-size=") {
            diskSize = String(a.dropFirst("--disk-size=".count)); i += 1
        } else {
            i += 1
        }
    }
    return (cpus, memory, kernel, initramfs, disk, diskSize, passthrough)
}

func resolveConfigFromArgs(_ args: [String]) -> RuntimeConfig {
    var c = RuntimeConfig.fromEnvironment()
    let parsed = parseResourceArgs(args)
    if let v = parsed.cpus { c.cpuCount = v }
    if let v = parsed.memory { c.memoryMIB = v }
    if let p = parsed.kernel { c.kernelURL = URL(fileURLWithPath: p) }
    if let p = parsed.initramfs { c.initramfsURL = URL(fileURLWithPath: p) }
    if let p = parsed.disk { c.diskURL = URL(fileURLWithPath: p) }
    return c
}

/// What `harpoon status` knows. Member names are the ones the old tuple had, so existing callers read it unchanged; the rest is UC-002.
struct RuntimeSnapshot {
    var state: String
    var pid: Int32?
    var alive: Bool
    var isHarpoon: Bool
    var lockHeld: Bool
    var sockExists: Bool
    var dockerReady: Bool
    var meta: RuntimeMetadata?
    var failure: RuntimeFailure?
    var dockerUnverified: Bool
    /// Machine-readable reasons (documented in docs/runtime-state.md); empty for a clean running or stopped runtime.
    var reasons: [String] = []
    var missingEndpoints: [String] = []
    /// An engine process or a lock holder exists: whatever the state says, nothing may start another engine or assume this one is gone.
    var live = false
    var processAgeSeconds: Double? = nil
    var ageSource = "none"
    var mgmtSocketExists = false
    var controlSocketExists = false
    var stopRequested = false
    var verification = OwnershipVerification()
}

/// The process scan behind `status --verify`, doctor and the desktop's one-time bootstrap check. Never called from a poll loop: it reads
/// every process's descriptors (tens of milliseconds, measured), which a status that is polled every few seconds must not pay.
func verifyRuntimeOwnership(meta: RuntimeMetadata?) -> OwnershipVerification {
    let disk = meta?.diskResolvedPath ?? meta?.diskPath ?? RuntimeConfig.fromEnvironment().diskURL.path
    let r = ProcessScan.run(disk: ProcessScan.identity(ofPath: disk),
                            socketPaths: [HarpoonPaths.dockerSocketPath, HarpoonPaths.mgmtSocketPath, HarpoonPaths.controlSocketPath])
    var v = OwnershipVerification()
    v.ran = true
    v.complete = r.complete
    v.socketOwnerPids = Array(Set(r.sockets.map { $0.pid })).sorted()
    v.diskWriterPids = Array(Set(r.writers.map { $0.pid })).sorted()
    v.unreadablePids = Array(Set(r.gaps.filter { $0.blocking }.map { $0.pid })).sorted()
    return v
}

/// Age of whatever holds the namespace lock, from that process's own start time. A lock FILE's timestamp is not an age: the file is
/// reused across restarts. Only called when a lock is held but no pid file identifies the engine (a foreground `run`).
private func lockHolderAge() -> Double? {
    for path in [HarpoonPaths.lockPath] + (HarpoonPaths.legacyLockPath.map { [$0] } ?? []) {
        guard let id = ProcessScan.identity(ofPath: path) else { continue }
        let r = ProcessScan.run(disk: id, socketPaths: [])
        let ages = r.disk.compactMap { DiskInUse.startTime(of: $0.pid) }.map { max(0, Date().timeIntervalSince($0)) }
        if let oldest = ages.max() { return oldest }
    }
    return nil
}

/// `verify` adds the process scan; leave it off in anything polled.
func statusSnapshot(verify: Bool = false) -> RuntimeSnapshot {
    let pid = readPIDFile()
    let meta = readMetadata()
    let alive: Bool
    let isHarpoon: Bool
    if let p = pid {
        alive = isProcessAlive(pid: p)
        isHarpoon = alive ? isHarpoonProcess(pid: p) : false
    } else {
        alive = false; isHarpoon = false
    }
    let lockHeld = isLockHeld()
    let sockExists = FileManager.default.fileExists(atPath: HarpoonPaths.dockerSocketPath)
    let mgmtExists = FileManager.default.fileExists(atPath: HarpoonPaths.mgmtSocketPath)
    let controlExists = FileManager.default.fileExists(atPath: HarpoonPaths.controlSocketPath)
    let stopRequested = FileManager.default.fileExists(atPath: HarpoonPaths.stopFilePath)
    let probe = dockerSocketProbe(path: HarpoonPaths.dockerSocketPath)
    // HARPOON_RUNNING in the log is history, not health: it only marks readiness as unverified when the socket cannot be probed (sandbox)
    // check both primary and fallback locations due to sandbox divergence
    var logHasRunning = false
    let logCandidates = HarpoonRoots.testRoot != nil ? [HarpoonPaths.logFile.path] : [
        HarpoonPaths.logFile.path,
        "/tmp/harpoon-runtime/harpoon.log",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Harpoon/harpoon.log").path,
        "/tmp/harpoon.log"
    ]
    logHasRunning = engineStated(["HARPOON_RUNNING"], engineAlive: (alive && isHarpoon) || lockHeld, logPaths: logCandidates)
    let readiness = dockerReadiness(sockExists: sockExists, probe: probe, logHasRunning: logHasRunning)
    // How old the engine is decides "still starting" versus "lost its endpoints". Best evidence first: the process's own start time.
    var age: Double? = nil
    var ageSource = "none"
    if alive && isHarpoon, let p = pid, let started = DiskInUse.startTime(of: p) {
        age = max(0, Date().timeIntervalSince(started)); ageSource = "process"
    } else if lockHeld, let held = lockHolderAge() {
        age = held; ageSource = "lock-holder"
    } else if let started = meta.flatMap({ ISO8601DateFormatter().date(from: $0.startedAt) }), alive || lockHeld {
        age = max(0, Date().timeIntervalSince(started)); ageSource = "recorded-start"
    }
    var evidence = RuntimeEvidence()
    evidence.pidRecorded = pid != nil
    evidence.processAlive = alive
    evidence.processIsHarpoon = isHarpoon
    evidence.lockHeld = lockHeld
    evidence.ageSeconds = age
    evidence.dockerSocketExists = sockExists
    evidence.managementSocketExists = mgmtExists
    evidence.controlSocketExists = controlExists
    evidence.dockerReady = readiness.ready
    evidence.dockerUnverified = readiness.unverified
    evidence.stopRequested = stopRequested
    evidence.failureRecorded = meta?.failure != nil
    var classification = RuntimeClassifier.classify(evidence)
    var verification = OwnershipVerification()
    if verify {
        verification = verifyRuntimeOwnership(meta: meta)
        classification = RuntimeClassifier.reconcile(classification, recordedPid: pid, with: verification)
    }
    return RuntimeSnapshot(state: classification.state, pid: pid, alive: alive, isHarpoon: isHarpoon, lockHeld: lockHeld, sockExists: sockExists,
                           dockerReady: readiness.ready, meta: meta, failure: meta?.failure, dockerUnverified: readiness.unverified,
                           reasons: classification.reasons, missingEndpoints: classification.missingEndpoints, live: classification.live,
                           processAgeSeconds: age, ageSource: ageSource, mgmtSocketExists: mgmtExists, controlSocketExists: controlExists,
                           stopRequested: stopRequested, verification: verification)
}
