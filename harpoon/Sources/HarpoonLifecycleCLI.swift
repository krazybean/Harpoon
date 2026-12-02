import Foundation
import Virtualization
import Darwin

enum GuestSyncOutcome {
    case completed
    case unavailable(String)
    case failed(Int32)
    case alreadyStopping
}

func syncGuestFilesystem() -> GuestSyncOutcome {
    if engineStated(["SHUTDOWN_INITIATED"], engineAlive: engineAliveNow()) { return .alreadyStopping }
    guard isMgmtServiceReachable() else { return .unavailable("guest management service unavailable") }
    let result = mgmtExec(argv: ["sync"])
    return result == 0 ? .completed : .failed(result)
}

/// Why `--disk-size ds` would be refused. Pure: reads the disk's size, changes nothing.
func diskSizeRequestError(_ ds: String) -> (code: Int32, lines: [String])? {
    guard let bytes = RuntimeConfig.parseDiskSize(ds) else {
        return (2, ["invalid --disk-size: \(ds) — use e.g. 8G, 16G, 32G, 1024M (G/GiB/M/MiB)"])
    }
    if bytes < RuntimeConfig.minProvisionBytes {
        return (2, ["disk-size must be at least 2G, got \(ds) (\(bytes) bytes)"])
    }
    if let existing = RuntimeConfig.existingUserDiskPath() {
        let (curLogical, _) = RuntimeConfig.backingFileInfo(at: existing)
        if bytes != curLogical {
            return (1, ["disk already exists (\(RuntimeConfig.formatBytes(curLogical)) at \(existing)) — use harpoon disk resize \(ds) to grow (VM must be stopped)",
                        "not resizing on start; --disk-size only provisions when no disk exists"])
        }
    }
    return nil
}

/// Everything a start with these arguments would reject, decided without touching the running
/// engine, its files or its sockets. `restart` calls this BEFORE it stops anything.
func startArgsError(_ args: [String]) -> (code: Int32, lines: [String])? {
    let valued: Set<String> = ["--cpus", "--cpu", "--memory", "--kernel", "--initramfs", "--disk", "--disk-size"]
    // Every token must be a known option, its value, or --disk-size=SIZE. A typo such as --memroy
    // used to be skipped silently, so a restart would stop the engine and start it without the change.
    var i = 0
    while i < args.count {
        let a = args[i]
        if valued.contains(a) {
            if i + 1 >= args.count { return (2, ["\(a) needs a value"]) }
            i += 2
        } else if a.hasPrefix("--disk-size=") {
            i += 1
        } else {
            return (2, ["unknown option or stray argument: \(a)"])
        }
    }
    let parsed = parseResourceArgs(args)
    if let ds = parsed.diskSize, let rejected = diskSizeRequestError(ds) { return rejected }
    let cfg = resolveConfigFromArgs(args)
    if let invalid = cfg.validate() { return (2, [invalid]) }
    // --disk-size on a host with no disk provisions one; otherwise the disk must already be a regular file.
    let provisions = (parsed.diskSize != nil && RuntimeConfig.existingUserDiskPath() == nil) || RuntimeConfig.wouldProvisionRootDisk(cfg.diskURL)
    if !provisions && diskIdentity(at: cfg.diskURL.path) == nil {
        return (1, ["persistent Docker root disk missing or identity invalid: \(cfg.diskURL.path)"])
    }
    return nil
}

func handleStart(args: [String], controlLock: LifecycleControlLock? = nil) -> Int32 {
    let ownedLock = controlLock ?? LifecycleControlLock()
    guard ownedLock != nil else {
        cliError(controlBusyMessage())
        return 11
    }
    // duplicate check via lock probe
    if isLockHeld() {
        cliError("HARPOON_ALREADY_RUNNING")
        if let pid = readPIDFile(), isProcessAlive(pid: pid) {
            cliError("Harpoon is already running (PID \(pid))")
        } else {
            cliError("Harpoon is already running (lock \(HarpoonPaths.lockPath) held)")
        }
        let snap = statusSnapshot()
        if snap.dockerReady { cliError("Docker: ready") }
        cliError("Try: harpoon status")
        return 10
    }
    // also check pid file alive harpoon
    if let pid = readPIDFile(), isProcessAlive(pid: pid), isHarpoonProcess(pid: pid) {
        // lock not held but pid alive? possible race; treat as running
        cliError("HARPOON_ALREADY_RUNNING")
        cliError("Harpoon already running PID \(pid)")
        // Alive is not the same as reachable: say how to tell, and that nothing was started, stopped or repaired.
        cliError("Run 'harpoon status' to see whether it can be reached (a live engine that lost its endpoints is reported as degraded), and 'harpoon doctor' for details. Nothing was started, stopped or repaired.")
        return 10
    }
    // stale pid cleanup before start
    if let pid = readPIDFile(), !isProcessAlive(pid: pid) {
        try? FileManager.default.removeItem(at: HarpoonPaths.pidFile)
        try? FileManager.default.removeItem(at: HarpoonPaths.jsonFile)
    }
    // also if pid points to non-harpoon, don't kill it, but we allow start (stale recovery)
    if let pid = readPIDFile(), isProcessAlive(pid: pid), !isHarpoonProcess(pid: pid) {
        cliError("WARN stale pid file points to non-harpoon PID \(pid); treating as stale and removing")
        try? FileManager.default.removeItem(at: HarpoonPaths.pidFile)
        try? FileManager.default.removeItem(at: HarpoonPaths.jsonFile)
    }

    // Ownership evidence BEFORE anything is changed on disk, so a refusal leaves a running engine's files (its log, in particular) alone.
    // An isolated namespace never uses the production disk, by alias or hard link. Then an early, advisory check (a snapshot; the engine
    // runs the same one for itself before it boots anything and decides): another writer of the disk, or a live holder of this namespace's
    // endpoints, refuses. It waits briefly (settle) so that a restart does not mistake the previous engine's helper, still exiting, for a
    // competitor. A disk that does not exist yet has no holders.
    do {
        let early = resolveConfigFromArgs(args)
        if let why = HarpoonRoots.isolationDiskError(early.diskURL.path) {
            cliError(why)
            return 5
        }
        if let refusal = EngineOwnership.foreignOwnerRefusal(diskPath: FileManager.default.fileExists(atPath: early.diskURL.path) ? early.diskURL.path : nil,
                                                             socketPaths: [early.dockerSocketPath, early.mgmtSocketPath, early.balloonControlPath], settle: 3) {
            if refusal.exitCode == 10 { cliError("HARPOON_ALREADY_RUNNING") }
            cliError(refusal.exitCode == 10 ? refusal.message : "HARPOON_OWNERSHIP_UNVERIFIED \(refusal.message)")
            return refusal.exitCode
        }
    }

    if let err = ensureAppSupport() {
        cliError(err)
        return 1
    }
    rotateLog()

    // Stage 3C: first-provision sizing via --disk-size (when no disk exists) — must not silently resize existing
    let parsedDiskSize = parseResourceArgs(args).diskSize
    if let ds = parsedDiskSize {
        if let rejected = diskSizeRequestError(ds) {
            rejected.lines.forEach(cliError)
            return rejected.code
        }
        let bytes = RuntimeConfig.parseDiskSize(ds)!
        if RuntimeConfig.existingUserDiskPath() != nil {
            // same size, no-op
        } else {
            // no disk — provision with requested size before VM start
            let template = RuntimeConfig.rootTemplateURL().path
            guard FileManager.default.fileExists(atPath: template) else {
                cliError("template not found for provisioning")
                return 1
            }
            let dest = HarpoonRoots.userDiskCandidates(testFlags: false)[0]
            // Built under a private name and published with an exclusive rename: never over or through an existing disk (DiskProvisioning).
            switch DiskProvisioning.createFromTemplate(template: template, dest: dest, bytes: bytes) {
            case .created: cliPrint("Provisioned disk \(RuntimeConfig.formatBytes(bytes)) at \(dest) from template")
            case .alreadyExists: break
            case .failed(let why):
                cliError("cannot provision the disk: \(why)")
                return 1
            }
        }
    }

    // The child `run` would reject these anyway; refuse here so no process is spawned for them.
    if let rejected = startArgsError(args) {
        rejected.lines.forEach(cliError)
        return rejected.code
    }
    var cfg = resolveConfigFromArgs(args)
    cfg.diskURL = RuntimeConfig.provisionedRootDisk(for: cfg.diskURL) // first run only; the VM is about to start
    guard FileManager.default.fileExists(atPath: cfg.diskURL.path),
          diskIdentity(at: cfg.diskURL.path) != nil else {
        cliError("persistent Docker root disk missing or identity invalid: \(cfg.diskURL.path)")
        return 1
    }
    // parse passthrough for child
    let parsed = parseResourceArgs(args)
    let passthrough = parsed.passthrough

    // Resolve executable path
    let execURL: URL
    if let bundleExec = Bundle.main.executableURL {
        execURL = bundleExec
    } else {
        let arg0 = CommandLine.arguments[0]
        if arg0.hasPrefix("/") {
            execURL = URL(fileURLWithPath: arg0)
        } else if arg0.contains("/") {
            let cwd = FileManager.default.currentDirectoryPath
            execURL = URL(fileURLWithPath: cwd).appendingPathComponent(arg0)
        } else {
            // search PATH
            let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
            var found: URL? = nil
            for dir in pathEnv.split(separator: ":") {
                let cand = URL(fileURLWithPath: String(dir)).appendingPathComponent(arg0)
                if FileManager.default.isExecutableFile(atPath: cand.path) { found = cand; break }
            }
            execURL = found ?? URL(fileURLWithPath: arg0)
        }
    }

    // Prepare log file handle (robust: open with O_TRUNC via FileHandle)
    FileManager.default.createFile(atPath: HarpoonPaths.logFile.path, contents: nil, attributes: [FileAttributeKey.posixPermissions: 0o600])
    var fh: FileHandle? = FileHandle(forWritingAtPath: HarpoonPaths.logFile.path)
    if fh == nil {
        // fallback via URL
        let url = HarpoonPaths.logFile
        try? Data().write(to: url)
        fh = try? FileHandle(forWritingTo: url)
    }
    guard let fh = fh else {
        cliError("failed to open log \(HarpoonPaths.logFile.path)")
        return 1
    }
    try? fh.truncate(atOffset: 0)

    let proc = Process()
    proc.executableURL = execURL
    proc.arguments = ["run"] + passthrough
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = fh
    proc.standardError = fh

    cliPrint("Starting Harpoon...")
    // capture child env? inherit
    do {
        try proc.run()
    } catch {
        cliError("failed to spawn harpoon run: \(error)")
        try? fh.close()
        return 1
    }
    let childPid = proc.processIdentifier

    // write metadata immediately (so status can find it)
    let uuid = UUID().uuidString
    let iso = ISO8601DateFormatter().string(from: Date())
    let resolvedDiskPath = cfg.diskURL.standardized.resolvingSymlinksInPath().path
    let meta = RuntimeMetadata(pid: childPid, startedAt: iso, cpus: cfg.cpuCount, memoryMiB: cfg.memoryMIB, diskPath: cfg.diskURL.path, socketPath: HarpoonPaths.dockerSocketPath, uuid: uuid, binary: execURL.path, diskIdentity: diskIdentity(at: resolvedDiskPath), diskResolvedPath: resolvedDiskPath, failure: nil, kernelPath: cfg.kernelURL.path, initramfsPath: cfg.initramfsURL.path)
    if let data = try? JSONEncoder().encode(meta) {
        try? data.write(to: HarpoonPaths.jsonFile)
    }
    try? "\(childPid)\n".write(to: HarpoonPaths.pidFile, atomically: true, encoding: .utf8)

    // bounded wait for HARPOON_RUNNING / socket ready
    let timeout: TimeInterval = 60
    let start = Date()
    var success = false
    var lastLogCheck = ""
    while Date().timeIntervalSince(start) < timeout {
        // check child still alive
        if !isProcessAlive(pid: childPid) || !isHarpoonProcess(pid: childPid) {
            // child died — check if it became zombie? proc.isRunning false
            if !proc.isRunning {
                // collect exit status
                let status = proc.terminationStatus
                cliError("Harpoon runtime failed to start (exit \(status))")
                // dump log tail
                if let log = BoundedLog.tail(path: HarpoonPaths.logFile.path, maxBytes: 8 * 1024) {
                    let tail = String(log.suffix(4000))
                    cliError("--- harpoon.log tail ---")
                    cliError(tail)
                }
                // cleanup stale files (no socket, no lock should remain; pid/json removed)
                try? FileManager.default.removeItem(at: HarpoonPaths.pidFile)
                if readMetadata()?.failure == nil { try? FileManager.default.removeItem(at: HarpoonPaths.jsonFile) }
                // ensure sockets not leaked (they shouldn't exist since start failed pre-bridges) but check
                try? fh.close()
                return Int32(status != 0 ? status : 1)
            }
        }
        // check log for HARPOON_RUNNING
        // The start wait looks at what this start wrote (the log was just emptied): its first and last 256 KiB, never the whole file.
        if let log = BoundedLog.window(path: HarpoonPaths.logFile.path) {
            lastLogCheck = log
            if log.contains("HARPOON_RUNNING") && FileManager.default.fileExists(atPath: HarpoonPaths.dockerSocketPath) {
                // verify perms 0600
                // perms from stat includes more, but we check via stat -f; use direct check
                var st = stat()
                var okPerms = false
                if stat(HarpoonPaths.dockerSocketPath, &st) == 0 {
                    okPerms = (st.st_mode & 0o777) == 0o600
                }
                if okPerms {
                    success = true
                    break
                }
            }
            if log.contains("HARPOON_ALREADY_RUNNING") {
                cliError("HARPOON_ALREADY_RUNNING")
                try? fh.close()
                // cleanup our pid files since we didn't own
                try? FileManager.default.removeItem(at: HarpoonPaths.pidFile)
                try? FileManager.default.removeItem(at: HarpoonPaths.jsonFile)
                proc.terminate()
                return 10
            }
            if log.contains("HOST_VZ_START_FAILURE") || log.contains("HARPOON_STATE") && log.contains("FAILED") {
                // wait a moment to let process exit, then fail
                // but still need to confirm not just transient log? We'll check child exit later
            }
        }
        Thread.sleep(forTimeInterval: 0.5)
    }

    if success {
        cliPrint("Harpoon running")
        cliPrint("PID: \(childPid)")
        cliPrint("Docker socket: \(HarpoonPaths.dockerSocketPath)")
        cliPrint("export DOCKER_HOST=unix://\(HarpoonPaths.dockerSocketPath)")
        cliPrint("Log: \(HarpoonPaths.logFile.path)")
        // Docker context hint (M8)
        if dockerContextExists(harpoonContextName), let ep = dockerContextEndpoint(harpoonContextName), ep == harpoonSocketEndpoint {
            cliPrint("Docker context: harpoon")
            cliPrint("  docker --context harpoon ps")
        } else {
            cliPrint("Docker context not installed; run: harpoon docker setup")
            cliPrint("  then: docker --context harpoon ps")
        }
        // keep fh open? child holds it; parent should close its copy
        try? fh.close()
        return 0
    } else {
        cliError("Harpoon start timed out after \(Int(timeout))s waiting for HARPOON_RUNNING")
        if let log = BoundedLog.tail(path: HarpoonPaths.logFile.path, maxBytes: 16 * 1024) {
            let tail = String(log.suffix(6000))
            cliError("--- harpoon.log tail ---")
            cliError(tail)
        } else {
            cliError(lastLogCheck.suffix(2000).description)
        }
        // if child still running, terminate it?
        if isProcessAlive(pid: childPid) && isHarpoonProcess(pid: childPid) {
            kill(childPid, SIGTERM)
            // wait briefly
            for _ in 0..<10 {
                if !isProcessAlive(pid: childPid) { break }
                Thread.sleep(forTimeInterval: 0.5)
            }
            if isProcessAlive(pid: childPid) {
                cliError("runtime still running after timeout, leaving for diagnosis")
            }
        }
        // do not leave stale pid if not actually running (but if still running we keep pid?)
        if !isProcessAlive(pid: childPid) {
            try? FileManager.default.removeItem(at: HarpoonPaths.pidFile)
            try? FileManager.default.removeItem(at: HarpoonPaths.jsonFile)
        }
        try? fh.close()
        return 1
    }
}

func handleStop(controlLock: LifecycleControlLock? = nil) -> Int32 {
    let ownedLock = controlLock ?? LifecycleControlLock()
    guard ownedLock != nil else {
        cliError(controlBusyMessage())
        return 11
    }
    guard let pid = readPIDFile() else {
        if isLockHeld() || FileManager.default.fileExists(atPath: HarpoonPaths.dockerSocketPath) {
            cliError("no runtime.pid but Harpoon appears running (lock/socket present)")
            cliError("Try: harpoon status or harpoon doctor")
            return 1
        }
        cliPrint("Harpoon is already stopped")
        return 0
    }
    if !isProcessAlive(pid: pid) {
        cliPrint("Harpoon: stopped (PID \(pid) not running, cleaning stale metadata)")
        try? FileManager.default.removeItem(at: HarpoonPaths.pidFile)
        try? FileManager.default.removeItem(at: HarpoonPaths.jsonFile)
        return 0
    }
    if !isHarpoonProcess(pid: pid) {
        cliError("PID \(pid) is not a harpoon process (PID reuse guard); refusing to signal")
        cliError("cleaning stale pid file")
        // do not signal, but stale is not terminable via this path
        // leave lock/socket check to status
        return 1
    }
    // Stopping never touches the disk image (the VM keeps its original disk open
    // until it exits), so an identity mismatch is reported but never blocks stop.
    // Refusing here left runtimes started by older builds impossible to stop.
    if let metadata = readMetadata() {
        switch checkDiskIdentity(metadata) {
        case .matches:
            break
        case .unrecorded:
            cliPrint("Disk identity was not recorded by the Harpoon that started this runtime; stopping anyway")
        case .changed:
            cliError("warning: persistent Docker root disk at \(metadata.diskPath) changed since start; stopping the running VM anyway")
        }
    }
    switch syncGuestFilesystem() {
    case .completed:
        cliPrint("Guest filesystem synced")
    case .unavailable(let reason):
        cliError("Guest filesystem sync unavailable (\(reason)); continuing shutdown")
    case .failed(let code):
        cliError("Guest filesystem sync failed (exit \(code)); continuing shutdown")
    case .alreadyStopping:
        cliPrint("Guest filesystem sync skipped: already stopping")
    }
    cliPrint("Stopping Harpoon (PID \(pid))...")
    // Try SIGTERM (production path)
    kill(pid, SIGTERM)
    // Fallback for sandbox where kill is blocked: create stop file
    FileManager.default.createFile(atPath: HarpoonPaths.stopFilePath, contents: nil, attributes: nil)
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
        if !isProcessAlive(pid: pid) { break }
        Thread.sleep(forTimeInterval: 0.2)
    }
    if isProcessAlive(pid: pid) {
        cliError("Harpoon stop timed out after 10s; PID \(pid) still running")
        cliError("not force-killing; check log \(HarpoonPaths.logFile.path)")
        return 1
    }
    // wait for sockets/lock to clear (including mgmt)
    for _ in 0..<10 {
        if !FileManager.default.fileExists(atPath: HarpoonPaths.dockerSocketPath) && !FileManager.default.fileExists(atPath: HarpoonPaths.controlSocketPath) && !FileManager.default.fileExists(atPath: HarpoonPaths.mgmtSocketPath) && !isLockHeld() {
            break
        }
        Thread.sleep(forTimeInterval: 0.2)
    }
    // clean pid files and stop file
    try? FileManager.default.removeItem(at: HarpoonPaths.pidFile)
    try? FileManager.default.removeItem(at: HarpoonPaths.jsonFile)
    try? FileManager.default.removeItem(atPath: HarpoonPaths.stopFilePath)
    cliPrint("Harpoon stopped")
    return 0
}

/// The start arguments a restart (or a disk expansion) reuses so the VM comes back with the settings it had.
func restartStartArgs(_ args: [String]) -> [String] {
    if !args.isEmpty { return args }
    // preserve config: use user config or last metadata, but do not require metadata
    // prefer user config, else last metadata, else defaults (empty means start uses config/defaults)
    let (cfgOpt, _) = loadUserConfig()
    if cfgOpt != nil {
        // config will be loaded by start via RuntimeConfig, so no need to pass args
        return []
    } else if let meta = readMetadata() {
        // fallback to last runtime metadata for surprising preservation (but not persistent)
        // we still pass as CLI so restart preserves previous run's values without persisting
        return ["--cpus", "\(meta.cpus)", "--memory", "\(meta.memoryMiB)"]
    }
    return []
}

func handleRestart(args: [String]) -> Int32 {
    guard let controlLock = LifecycleControlLock() else {
        cliError(controlBusyMessage())
        return 11
    }
    let startArgs = restartStartArgs(args)
    // Nothing below may stop the engine unless the start that follows would be accepted.
    if let rejected = startArgsError(startArgs) {
        rejected.lines.forEach(cliError)
        cliError("restart refused before stopping anything: the running Harpoon was not touched")
        return rejected.code
    }
    let stopCode = handleStop(controlLock: controlLock)
    if stopCode != 0 {
        cliError("restart aborted: Harpoon was not stopped cleanly")
        return stopCode
    }
    Thread.sleep(forTimeInterval: 0.5)
    return handleStart(args: startArgs, controlLock: controlLock)
}
