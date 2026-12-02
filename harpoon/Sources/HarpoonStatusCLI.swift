import Foundation
import Virtualization
import Darwin

/// "17d 1h", "3m 20s": how long an engine has been alive, for a person.
func describeAge(_ seconds: Double) -> String {
    let s = Int(seconds)
    if s >= 86_400 { return "\(s / 86_400)d \((s % 86_400) / 3600)h" }
    if s >= 3600 { return "\(s / 3600)h \((s % 3600) / 60)m" }
    if s >= 60 { return "\(s / 60)m \(s % 60)s" }
    return "\(s)s"
}

/// Plain words for the endpoints that are gone, e.g. "Docker socket, management socket".
func describeMissingEndpoints(_ names: [String]) -> String {
    names.map { $0 == "docker" ? "Docker socket (\(HarpoonPaths.dockerSocketPath))"
              : $0 == "management" ? "management socket (\(HarpoonPaths.mgmtSocketPath))"
              : "control socket (\(HarpoonPaths.controlSocketPath))" }.joined(separator: ", ")
}

func handleStatus(args: [String]=[]) -> Int32 {
    // --verify adds a process scan (tens of milliseconds): it is for doctor and one-off checks, never for a poll loop.
    let verify = args.contains("--verify")
    if args.contains("--json") {
        let snap = statusSnapshot(verify: verify)
        let mgmtReady = isMgmtServiceReachable()
        var json: [String: Any] = [
            "state": snap.state,
            "socketPath": HarpoonPaths.dockerSocketPath,
            "lockPath": HarpoonPaths.lockPath,
            "lifecycleLockPath": HarpoonPaths.lifecycleLockPath,
            "controlSocketPath": HarpoonPaths.controlSocketPath,
            "stopFilePath": HarpoonPaths.stopFilePath,
            "isolated": HarpoonRoots.testRoot != nil,
            "logPath": HarpoonPaths.logFile.path,
            "dockerReady": snap.dockerReady,
            "dockerUnverified": snap.dockerUnverified,
            "sockExists": snap.sockExists,
            "lockHeld": snap.lockHeld,
            "mgmtSocketPath": HarpoonPaths.mgmtSocketPath,
            "mgmtReady": mgmtReady,
            // UC-002: why the state is what it is. `reasons` are stable machine-readable codes (docs/runtime-state.md); a consumer that
            // does not know a code must treat it as informational. `live` is true whenever an engine process or lock holder exists.
            "reasons": snap.reasons,
            "missingEndpoints": snap.missingEndpoints,
            "live": snap.live,
            "stopRequested": snap.stopRequested,
            "startupGraceSeconds": RuntimeClassifier.startupGrace(),
            "endpoints": [
                "docker": ["path": HarpoonPaths.dockerSocketPath, "exists": snap.sockExists, "answers": snap.dockerReady],
                "management": ["path": HarpoonPaths.mgmtSocketPath, "exists": snap.mgmtSocketExists, "answers": mgmtReady],
                "control": ["path": HarpoonPaths.controlSocketPath, "exists": snap.controlSocketExists]
            ] as [String: Any]
        ]
        if let age = snap.processAgeSeconds { json["processAgeSeconds"] = (age * 10).rounded() / 10; json["ageSource"] = snap.ageSource }
        if snap.verification.ran {
            json["verification"] = ["complete": snap.verification.complete, "socketOwnerPids": snap.verification.socketOwnerPids,
                                    "diskWriterPids": snap.verification.diskWriterPids, "uninspectablePids": snap.verification.unreadablePids] as [String: Any]
        }
        if let pid = snap.pid { json["pid"] = pid }
        // Lets the desktop show that Start/Stop/Restart would collide with a disk expansion, and which phase it is in.
        if let m = snap.meta {
            json["cpus"] = m.cpus
            json["memoryMiB"] = m.memoryMiB
            json["diskPath"] = m.diskPath
        } else {
            // try config for defaults
            let cfg = RuntimeConfig.fromEnvironment()
            json["cpus"] = cfg.cpuCount
            json["memoryMiB"] = cfg.memoryMIB
            json["diskPath"] = cfg.diskURL.path
        }
        // Logical size of the backing file the desktop shows as "Disk image"; absent when the file does not exist yet.
        if let path = json["diskPath"] as? String,
           let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64 {
            json["diskLogicalBytes"] = size
        }
        if let r = DiskExpansionRecord.load() {
            var e: [String: Any] = ["active": r.isActive, "phase": r.phase, "fromBytes": r.fromBytes, "toBytes": r.toBytes]
            // An interrupted expansion carries what to do next, judged from the disk's actual size, so the desktop can show it as is.
            if !r.isActive { e["recovery"] = r.recovery(currentLogical: json["diskLogicalBytes"] as? UInt64) }
            json["diskExpansion"] = e
        }
        if let failure = snap.failure,
           let data = try? JSONEncoder().encode(failure),
           let value = try? JSONSerialization.jsonObject(with: data) {
            json["failure"] = value
        }
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .prettyPrinted]),
           let s = String(data: data, encoding: .utf8) {
            print(s)
        }
        return 0
    }
    let snap = statusSnapshot(verify: verify)
    // clean obviously stale pid metadata if pid dead or not harpoon, and no lock/socket
    if snap.state == "stale" {
        // optionally clean stale pid file if process gone and no lock
        if let pid = snap.pid, !snap.alive {
            // stale pid file pointing to dead process -> remove
            try? FileManager.default.removeItem(at: HarpoonPaths.pidFile)
            try? FileManager.default.removeItem(at: HarpoonPaths.jsonFile)
        } else if let pid = snap.pid, snap.alive, !snap.isHarpoon {
            // pid reused for unrelated process, do not remove? but mark stale
        }
        if snap.pid != nil && !snap.alive && !snap.lockHeld && !snap.sockExists {
            cliPrint("Harpoon: stopped (stale pid cleaned)")
            cliPrint("PID: \(snap.pid ?? 0) (stale, not running)")
            return 0
        }
    }
    switch snap.state {
    case "failed":
        cliPrint("Harpoon: failed")
        if let failure = snap.failure {
            cliPrint("Failure: \(failure.message)")
            cliPrint("Source: \(failure.source)")
            cliPrint("Occurred: \(failure.occurredAt)")
            if let underlying = failure.underlyingError { cliPrint("Underlying: \(underlying)") }
        }
        cliPrint("Action: inspect diagnostics, then start Harpoon again when ready")
    case "running":
        cliPrint("Harpoon: running")
        if let pid = snap.pid { cliPrint("PID: \(pid)") }
        cliPrint("VM: running")
        cliPrint("Docker: ready")
        let mgmtReady = isMgmtServiceReachable()
        cliPrint("Management: \(mgmtReady ? "ready" : "not ready")")
        if let m = snap.meta {
            cliPrint("CPUs: \(m.cpus)")
            cliPrint("Memory: \(m.memoryMiB) MiB")
            cliPrint("Socket: \(m.socketPath)")
            cliPrint("Disk: \(m.diskPath)")
        } else {
            // fallback to probing log? just not print
            if FileManager.default.fileExists(atPath: HarpoonPaths.dockerSocketPath) {
                cliPrint("Socket: \(HarpoonPaths.dockerSocketPath)")
            }
        }
        cliPrint("Lock: \(HarpoonPaths.lockPath)")
        cliPrint("Log: \(HarpoonPaths.logFile.path)")
        let others = snap.missingEndpoints.filter { $0 != "docker" }
        if !others.isEmpty {
            cliPrint("Note: Docker is serving, but these endpoints are missing: \(describeMissingEndpoints(others))")
        }
        if snap.reasons.contains("lock-not-held") { cliPrint("Note: the lock file is missing or not held, although the engine is alive (run 'harpoon doctor')") }
    case "starting":
        cliPrint("Harpoon: starting")
        if let pid = snap.pid { cliPrint("PID: \(pid)") }
        if let age = snap.processAgeSeconds { cliPrint("Started: \(describeAge(age)) ago (an engine that is still not ready after \(describeAge(RuntimeClassifier.startupGrace())) is reported as degraded)") }
        cliPrint("VM: starting")
        cliPrint("Docker: not ready")
        if let m = snap.meta { cliPrint("CPUs: \(m.cpus) Memory: \(m.memoryMiB) MiB") }
    case "stopping":
        cliPrint("Harpoon: stopping")
        if let pid = snap.pid { cliPrint("PID: \(pid)") }
        cliPrint("A stop was requested and the engine has not exited yet.")
    case "degraded" where snap.live:
        // An engine is alive but cannot be reached. Say exactly that, and nothing more than the evidence supports.
        cliPrint("Harpoon: degraded (the engine is running but unreachable)")
        if let pid = snap.pid { cliPrint("PID: \(pid) alive=\(snap.alive) harpoon=\(snap.isHarpoon)") }
        if let age = snap.processAgeSeconds { cliPrint("Running for: \(describeAge(age))") }
        if !snap.missingEndpoints.isEmpty { cliPrint("Missing endpoints: \(describeMissingEndpoints(snap.missingEndpoints))") }
        if snap.sockExists && !snap.dockerReady { cliPrint("Docker socket exists but the daemon does not answer") }
        cliPrint("Lock held: \(snap.lockHeld)")
        cliPrint("Reasons: \(snap.reasons.joined(separator: ", "))")
        cliPrint("The engine process is alive. Applications may still be running and serving through their forwarded ports; nothing here shows that they stopped.")
        cliPrint("Nothing was started, stopped or repaired. 'harpoon start' will refuse while this engine is alive.")
        cliPrint("Next: run 'harpoon doctor' for the details. To restore the endpoints, back up what you rely on, stop the engine in a controlled way ('harpoon stop') and start it again; see docs/runtime-state.md.")
    case "degraded":
        cliPrint("Harpoon: degraded")
        if let pid = snap.pid { cliPrint("PID: \(pid) alive=\(snap.alive) harpoon=\(snap.isHarpoon)") }
        cliPrint("Lock held: \(snap.lockHeld)")
        cliPrint("Socket exists: \(snap.sockExists) ready=\(snap.dockerReady)")
        cliPrint("Reasons: \(snap.reasons.joined(separator: ", "))")
    case "stale":
        cliPrint("Harpoon: stale")
        if let pid = snap.pid { cliPrint("PID: \(pid) (stale)") }
        cliPrint("Lock held: \(snap.lockHeld) Socket: \(snap.sockExists)")
        if snap.pid != nil && !snap.alive {
            cliPrint("PID file points to dead process; run 'harpoon start' to recover")
        } else if snap.pid != nil && !snap.isHarpoon {
            cliPrint("PID file points to non-harpoon process (PID reuse); not signaling")
        }
    default:
        cliPrint("Harpoon: stopped")
        if let pid = snap.pid { cliPrint("PID: \(pid) stale") }
        if snap.reasons.contains("ownership-unverifiable") { cliPrint("Not verified: some processes could not be inspected, so 'stopped' rests on the runtime files alone") }
    }
    if verify && snap.verification.ran && !snap.verification.complete && snap.state != "stopped" {
        cliPrint("Note: ownership could not be fully verified (uninspectable processes: \(snap.verification.unreadablePids.map(String.init).joined(separator: ", ")))")
    }
    return 0
}

func handleLogs(args: [String]) -> Int32 {
    if args.contains("--path") {
        // print resolved log path (check both locations)
        let candidates = HarpoonRoots.testRoot != nil ? [HarpoonPaths.logFile.path] : [HarpoonPaths.logFile.path, "/tmp/harpoon-runtime/harpoon.log", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Harpoon/harpoon.log").path]
        for cand in candidates {
            if FileManager.default.fileExists(atPath: cand) { cliPrint(cand); return 0 }
        }
        cliPrint(HarpoonPaths.logFile.path)
        return 0
    }
    if args.contains("--help") || args.contains("-h") {
        cliPrint("usage: harpoon logs [--follow] [--lines N] [--path]")
        return 0
    }
    var follow = false
    var lines: Int? = nil
    var i = 0
    while i < args.count {
        if args[i] == "--follow" || args[i] == "-f" { follow = true; i += 1 }
        else if args[i] == "--lines" && i+1 < args.count {
            if let v = Int(args[i+1]) { lines = v } else { cliError("invalid --lines: \(args[i+1])"); return 1 }
            i += 2
        }
        else if args[i].hasPrefix("--lines=") {
            let vStr = args[i].components(separatedBy: "=").last ?? ""
            if let v = Int(vStr) { lines = v } else { cliError("invalid --lines: \(vStr)"); return 1 }
            i += 1
        }
        else if args[i] == "-n" && i+1 < args.count {
            if let v = Int(args[i+1]) { lines = v } else { cliError("invalid -n: \(args[i+1])"); return 1 }
            i += 2
        }
        else if args[i].hasPrefix("-") {
            cliError("unknown option: \(args[i])")
            cliPrint("usage: harpoon logs [--follow] [--lines N] [--path]")
            return 1
        }
        else { i += 1 }
    }
    // resolve actual log path (check both)
    var logPath = HarpoonPaths.logFile.path
    let candidates2 = HarpoonRoots.testRoot != nil ? [HarpoonPaths.logFile.path] : [HarpoonPaths.logFile.path, "/tmp/harpoon-runtime/harpoon.log", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Harpoon/harpoon.log").path, "/tmp/harpoon.log"]
    for cand in candidates2 {
        if FileManager.default.fileExists(atPath: cand) { logPath = cand; break }
    }
    let fm = FileManager.default
    if !fm.fileExists(atPath: logPath) {
        cliError("no log at \(logPath)")
        // also check legacy /tmp/harpoon.log
        if HarpoonRoots.testRoot == nil, fm.fileExists(atPath: "/tmp/harpoon.log") {
            cliError("legacy log at /tmp/harpoon.log")
        }
        return 1
    }
    if follow {
        // simple tail -f implementation via cat + follow loop
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        proc.arguments = ["-F", logPath]
        proc.standardInput = FileHandle.nullDevice
        // tail will run until interrupted; we forward signals
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            cliError("tail failed: \(error)")
            return 1
        }
        return 0
    } else if let n = lines {
        // tail -n
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        proc.arguments = ["-n", "\(n)", logPath]
        let pipe = Pipe()
        proc.standardOutput = pipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let s = String(data: data, encoding: .utf8) { print(s, terminator: "") }
        } catch {
            // fallback read file
            if let s = BoundedLog.tail(path: logPath, maxBytes: 4 * 1024 * 1024) {   // the last lines, not the whole file
                let all = s.components(separatedBy: "\n")
                let tail = all.suffix(n).joined(separator: "\n")
                print(tail)
            }
        }
        return 0
    } else {
        fflush(stdout)
        if !BoundedLog.stream(path: logPath, to: STDOUT_FILENO) {   // in fixed chunks: printing a log never holds it in memory
            cliError("failed to read \(logPath)")
            return 1
        }
        return 0
    }
}
