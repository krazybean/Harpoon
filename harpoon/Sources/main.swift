import Foundation
import Virtualization

func log(_ m: String) { EngineLog.shared.write(m) }

private let vmStartDiagnosticMaxDepth = 4
private let vmStartDiagnosticMaxEntries = 24
private let vmStartDiagnosticMaxText = 240

private func boundedDiagnosticText(_ value: String) -> String {
    let singleLine = value.replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
    return String(singleLine.prefix(vmStartDiagnosticMaxText))
}

private func diagnosticKeyIsSensitive(_ key: String) -> Bool {
    let key = key.lowercased()
    return ["password", "secret", "token", "credential", "private", "authorization", "cookie"].contains { key.contains($0) }
}

private func boundedNSErrorDetails(_ error: NSError, depth: Int = 0) -> String {
    guard depth < vmStartDiagnosticMaxDepth else { return "<max-depth>" }
    let fields = error.userInfo.keys.sorted().prefix(vmStartDiagnosticMaxEntries).map { key -> String in
        let value = error.userInfo[key]
        if key == NSUnderlyingErrorKey, let underlying = value as? NSError {
            return "\(boundedDiagnosticText(key))=\(boundedNSErrorDetails(underlying, depth: depth + 1))"
        }
        if diagnosticKeyIsSensitive(key) { return "\(boundedDiagnosticText(key))=<redacted>" }
        if let string = value as? String { return "\(boundedDiagnosticText(key))=\(boundedDiagnosticText(string))" }
        if let number = value as? NSNumber { return "\(boundedDiagnosticText(key))=\(number)" }
        if let nested = value as? NSError { return "\(boundedDiagnosticText(key))=\(boundedNSErrorDetails(nested, depth: depth + 1))" }
        return "\(boundedDiagnosticText(key))=<\(String(describing: type(of: value)))>"
    }
    return "domain=\(boundedDiagnosticText(error.domain)) code=\(error.code) description=\(boundedDiagnosticText(error.localizedDescription)) userInfo={\(fields.joined(separator: ","))}"
}

private func assetDiagnostic(_ role: String, url: URL) -> String {
    let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .fileResourceIdentifierKey])
    let identity = values?.fileResourceIdentifier.map { boundedDiagnosticText(String(describing: $0)) } ?? "unavailable"
    return "role=\(role) path=\(boundedDiagnosticText(url.path)) exists=\(FileManager.default.fileExists(atPath: url.path)) regular=\(values?.isRegularFile ?? false) bytes=\(values?.fileSize ?? 0) identity=\(identity)"
}

private func vmStartDiagnostics(error: NSError, vm: VZVirtualMachine, manager: VMManager, config: RuntimeConfig) {
    log("HARPOON_VZ_START_DIAGNOSTICS state=\(vm.state.rawValue) configuration={\(manager.configurationSummary)}")
    log("HARPOON_VZ_START_ASSET \(assetDiagnostic("kernel", url: config.kernelURL))")
    log("HARPOON_VZ_START_ASSET \(assetDiagnostic("initramfs", url: config.initramfsURL))")
    log("HARPOON_VZ_START_ASSET \(assetDiagnostic("disk", url: config.diskURL))")
    log("HARPOON_VZ_START_ERROR \(boundedNSErrorDetails(error))")
}

func printUsage() {
    fputs("usage: harpoon [--cpus 1|2] [--memory MiB>=512] [--kernel PATH] [--initramfs PATH] [--disk PATH]\n", stderr)
    fputs("defaults: --cpus 2 --memory 4096  (HARPOON_CPUS/HARPOON_MEMORY_MIB override the config file, CLI wins)\n", stderr)
    fputs("precedence: CLI > environment > config > defaults\n", stderr)
}

// A test namespace that cannot be proven separate from production stops everything, before any command.
if let reason = HarpoonRoots.isolationError() {
    fputs("HARPOON_ISOLATION_FAILED: \(reason)\n", stderr)
    exit(2)
}

// CLI dispatch — must be before VM lifecycle side effects
let cliArgs = CommandLine.arguments
if cliArgs.count >= 2 {
    let cmd = cliArgs[1]
    let commandArgs = Array(cliArgs.dropFirst(2))

    // Preserve historical lifecycle help spellings. Container-specific help is
    // always available through commands that do not collide, and lifecycle help
    // has an unambiguous home under `harpoon machine ...`.
    if cliArgs.count>=3 && (cliArgs[2]=="--help" || cliArgs[2]=="-h") {
        switch cmd {
        case "start": fputs("usage: harpoon start [--cpus 1..8] [--memory MiB>=512] [--kernel PATH] [--initramfs PATH] [--disk PATH]\n", stderr); exit(0)
        case "logs": fputs("usage: harpoon logs [--follow] [--lines N] [--path]\n", stderr); exit(0)
        case "config": fputs("usage: harpoon config <show|set|reset|path>\n", stderr); exit(0)
        case "docker": fputs("usage: harpoon docker <setup|status|remove|use|env>\n", stderr); exit(0)
        case "status": fputs("usage: harpoon status [--json]\n", stderr); exit(0)
        case "machine": printMachineUsage(); exit(0)
        default: break
        }
    }

    switch cmd {
    case "diagnostics":
        exit(handleDiagnostics(args: commandArgs))
    case "machine":
        exit(handleMachine(args: commandArgs))

    // Collision-aware compatibility aliases. With no container target these keep
    // the pre-parity machine behavior; with a target they take Docker/Podman
    // semantics and operate against Harpoon's engine socket.
    case "start":
        if commandArgs.isEmpty { exit(handleStart(args: [])) }
        exit(runHarpoonContainerCommand("start", args: commandArgs))
    case "stop":
        if commandArgs.isEmpty { exit(handleStop()) }
        exit(runHarpoonContainerCommand("stop", args: commandArgs))
    case "restart":
        if commandArgs.isEmpty { exit(handleRestart(args: [])) }
        exit(runHarpoonContainerCommand("restart", args: commandArgs))
    case "logs":
        if shouldUseLegacyMachineLogs(commandArgs) { exit(handleLogs(args: commandArgs)) }
        exit(runHarpoonContainerCommand("logs", args: commandArgs))
    case "exec":
        if shouldUseLegacyGuestExec(commandArgs) { exit(handleExec(args: commandArgs)) }
        exit(runHarpoonContainerCommand("exec", args: commandArgs))
    case "run":
        if shouldUseLegacyMachineRun(commandArgs) {
            break // fall through to foreground VM runtime below
        }
        exit(runHarpoonContainerCommand("run", args: commandArgs))

    // Non-colliding machine/runtime management aliases retained for compatibility.
    case "status":
        exit(handleStatus(args: commandArgs))
    case "config":
        exit(handleConfig(args: commandArgs))
    case "doctor":
        exit(handleDoctor())
    case "disk":
        exit(handleDisk(args: commandArgs))
    case "docker":
        exit(handleDocker(args: commandArgs))
    case "shell":
        exit(handleShell(args: commandArgs))
    case "version", "--version", "-v":
        exit(handleVersion())
    case "help", "--help", "-h":
        printUsageFull()
        printContainerParityHelp()
        exit(0)
    default:
        if harpoonContainerCommands.contains(cmd) {
            exit(runHarpoonContainerCommand(cmd, args: commandArgs))
        }
        if cmd.hasPrefix("-") {
            break // legacy bare flags -> foreground VM runtime
        } else {
            fputs("unknown command: \(cmd)\n", stderr)
            fputs("Try 'harpoon help' for usage.\n", stderr)
            exit(2)
        }
    }
}
// also handle bare --help
if cliArgs.count==2 && (cliArgs[1]=="--help" || cliArgs[1]=="-h") {
    printUsageFull()
    printContainerParityHelp()
    exit(0)
}

// Determine foreground args. Reaching this point for `run` means it matched the
// legacy machine-runtime form; ordinary `harpoon run IMAGE ...` exited above.
let foregroundArgs: [String]
if cliArgs.count >= 2 && cliArgs[1] == "run" {
    foregroundArgs = Array(cliArgs.dropFirst(2))
} else {
    foregroundArgs = Array(cliArgs.dropFirst(1))
}

let lifecycle = Lifecycle()
var config = RuntimeConfig.fromEnvironment()

var cliCpusProvided = false
var cliMemoryProvided = false
var cliCpusRaw: String?
var cliMemoryRaw: String?

var i = 0
while i < foregroundArgs.count {
    let a = foregroundArgs[i]
    if a == "--cpus" && i+1 < foregroundArgs.count {
        cliCpusProvided = true
        cliCpusRaw = foregroundArgs[i+1]
        if let v = Int(foregroundArgs[i+1]) { config.cpuCount = v } else { config.cpuCount = -1 }
        i += 2
    } else if a == "--cpu" && i+1 < foregroundArgs.count {
        cliCpusProvided = true
        cliCpusRaw = foregroundArgs[i+1]
        if let v = Int(foregroundArgs[i+1]) { config.cpuCount = v } else { config.cpuCount = -1 }
        i += 2
    } else if a == "--memory" && i+1 < foregroundArgs.count {
        cliMemoryProvided = true
        cliMemoryRaw = foregroundArgs[i+1]
        if let v = Int(foregroundArgs[i+1]) { config.memoryMIB = v } else { config.memoryMIB = -1 }
        i += 2
    } else if a == "--kernel" && i+1 < foregroundArgs.count {
        config.kernelURL = URL(fileURLWithPath: foregroundArgs[i+1]); i += 2
    } else if a == "--initramfs" && i+1 < foregroundArgs.count {
        config.initramfsURL = URL(fileURLWithPath: foregroundArgs[i+1]); i += 2
    } else if a == "--disk" && i+1 < foregroundArgs.count {
        config.diskURL = URL(fileURLWithPath: foregroundArgs[i+1]); i += 2
    } else if a == "--help" || a == "-h" {
        printUsage(); exit(0)
    } else {
        i += 1
    }
}

if !cliCpusProvided && (config.cpuCount < 1 || config.cpuCount > 8) {
    if ProcessInfo.processInfo.environment["HARPOON_CPUS"] != nil {
        log("HARPOON_CPU_CONFIG_WARN raw=\(config.cpuCount) clamped to 2 (allowed 1...8) env fallback")
        config.cpuCount = 2
    }
}

// Ownership is decided before anything else about the host: an occupied namespace is HARPOON_ALREADY_RUNNING (exit 10) even where VMs cannot run.
// Lock order (every step non-blocking except the short admission lock): 1 private lock directory, 2 namespace lock, 3 legacy lock if it
// exists, 4 isolation check of the disk, 5 provisioning (atomic, new disks only), 6 process scan for other writers of the disk and other
// owners of the endpoints, 7 validation, 8 memory admission, 9 the VM.
// No flock is ever held on the disk image: Virtualization.framework locks it itself while the VM runs, and would refuse to start otherwise.
let lockPath = HarpoonPaths.lockPath
let namespaceOwnership: EngineOwnership
switch EngineOwnership.acquireNamespace(lockDir: HarpoonRoots.lockDir, legacyLockPath: HarpoonPaths.legacyLockPath) {
case .success(let owned):
    namespaceOwnership = owned
    log("HARPOON_LOCK_ACQUIRED \(lockPath)" + (owned.legacyLock.map { " legacy=\($0.path)" } ?? ""))
case .failure(let refusal):
    // Deliberately no lifecycle.fail: this process is NOT the engine, and must not write a failure over the running one's state.
    log("HARPOON_OWNERSHIP_REFUSED step=namespace \(refusal.message)")
    fputs(refusal.exitCode == 10 ? "HARPOON_ALREADY_RUNNING\n\(refusal.message)\n" : "HARPOON_OWNERSHIP_UNVERIFIED \(refusal.message)\n", stderr)
    exit(refusal.exitCode)
}
// This process owns the namespace, so it alone may rotate the log it writes to and keep the session markers readers rely on. (A process
// that was refused above must touch neither: it is not the engine.) Rotation applies only when stderr is the log file the launcher opened.
EngineLog.shared.activate(logPath: HarpoonPaths.logFile.path, policy: LogPolicy.fromEnvironment())
EngineLog.shared.beginSession(markersPath: HarpoonPaths.markersFile.path)
// An isolated namespace never uses the production disk, whatever named it (--disk, HARPOON_DISK, the config), by alias or hard link.
// Checked before anything else about the host, so it holds even where VMs cannot run.
if let why = HarpoonRoots.isolationDiskError(config.diskURL.path) {
    lifecycle.fail(why)
    log("HARPOON_ISOLATION_DISK_REFUSED \(why)")
    fputs("\(why)\n", stderr)
    exit(5)
}

log("host \(ProcessInfo.processInfo.operatingSystemVersionString) isSupported=\(VZVirtualMachine.isSupported)")
guard VZVirtualMachine.isSupported else {
    lifecycle.fail("Virtualization not supported")
    fputs("Virtualization not supported on this host\n", stderr)
    exit(3)
}

config.diskURL = RuntimeConfig.provisionedRootDisk(for: config.diskURL) // first run only; an explicit --disk / HARPOON_DISK is left alone
let acknowledgedPids = ProcessScan.acknowledgedFromEnvironment()
if !acknowledgedPids.isEmpty { log("HARPOON_OWNERSHIP_ACKNOWLEDGED_UNINSPECTABLE_PIDS \(acknowledgedPids.sorted())") }
// Evidence, not a lock (a snapshot; see ProcessScan): another process with the disk open for writing, or a live holder of this namespace's
// endpoints (whatever disk it uses), refuses the start. Read-only holders are ignored. An unreadable relevant process fails closed.
if let refusal = namespaceOwnership.verifyNoForeignOwner(
    diskPath: FileManager.default.fileExists(atPath: config.diskURL.path) ? config.diskURL.path : nil,
    socketPaths: [config.dockerSocketPath, config.mgmtSocketPath, config.balloonControlPath],
    settle: 5) {   // a restart starts while the previous engine's helper is still exiting; wait for that, then refuse what remains
    log("HARPOON_OWNERSHIP_REFUSED step=scan \(refusal.message)")
    fputs(refusal.exitCode == 10 ? "HARPOON_ALREADY_RUNNING\n\(refusal.message)\n" : "HARPOON_OWNERSHIP_UNVERIFIED \(refusal.message)\n", stderr)
    exit(refusal.exitCode)
}
activeOwnership = namespaceOwnership

if let err = config.validate() {
    lifecycle.fail(err)
    fputs("HARPOON_STATE \(LifecycleState.stopped.rawValue) -> \(LifecycleState.failed.rawValue) reason=\(err)\n", stderr)
    fputs("config validation failed: \(err)\n", stderr)
    exit(5)
}
// Admission is host-wide (every namespace shares one registry) and held until this process exits. It fails closed.
let hostMemoryMiB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
let memoryReservation: MemoryAdmission.Reservation
switch MemoryAdmission.reserve(requestedMiB: config.memoryMIB, hostMiB: hostMemoryMiB, namespace: ProcessInfo.processInfo.environment["HARPOON_TEST_TMPDIR"] ?? "production") {
case .admitted(let r):
    memoryReservation = r
    log("HARPOON_MEMORY_ADMITTED requestedMiB=\(config.memoryMIB) hostMiB=\(hostMemoryMiB) reservation=\(r.path)")
case .denied(let why), .unavailable(let why):
    lifecycle.fail(why)
    log("HARPOON_MEMORY_ADMISSION_DENIED \(why)")
    fputs("\(why)\n", stderr)
    exit(11)
}

log("HARPOON_CPU_CONFIG_COUNT \(config.cpuCount)")
log("HARPOON_MEMORY_CONFIG_MIB \(config.memoryMIB)")
log("HARPOON_MEMORY_CONFIG_BYTES \(config.memorySizeBytes)")
log("HARPOON_DISK_IMAGE \(config.diskURL.path)")
log("HARPOON_DISK_LOGICAL_BYTES \(config.diskLogicalBytes)")
log("HARPOON_RESOURCE_CONFIG cpus=\(config.cpuCount) memoryMiB=\(config.memoryMIB) disk=\(config.diskURL.path) diskLogicalBytes=\(config.diskLogicalBytes)")
func resourceOrigin(cliFlag: String, environment: String) -> String {
    if CommandLine.arguments.contains(cliFlag) { return "cli_override" }
    if ProcessInfo.processInfo.environment[environment] != nil { return "env_override" }
    if RuntimeConfig.installedLibDir() != nil { return "bundle" }
    if RuntimeConfig.sourceAssetRoot() != nil { return "source_tree" }
    return "fallback"
}
log("HARPOON_ASSETS_SELECTED kernelOrigin=\(resourceOrigin(cliFlag: "--kernel", environment: "HARPOON_KERNEL")) initramfsOrigin=\(resourceOrigin(cliFlag: "--initramfs", environment: "HARPOON_INITRAMFS"))")

var shuttingDown = false
let manager = VMManager(config: config, lifecycle: lifecycle)
manager.unexpectedStopHandler = { vm, error in
    DispatchQueue.main.async {
        guard !shuttingDown, !manager.unexpectedStopHandled else { return }
        manager.unexpectedStopHandled = true
        let detail = error == nil ? "guest stopped the virtual machine" : VMManager.safeErrorDetails(error)
        recordRuntimeFailure(RuntimeFailure(category: "vm_terminated", message: "The virtual machine stopped unexpectedly.", source: "Virtualization.framework", occurredAt: ISO8601DateFormatter().string(from: Date()), underlyingError: error == nil ? nil : detail))
        lifecycle.fail("unexpected VM termination: \(detail)")
        log("HARPOON_VM_UNEXPECTED_STOP state=\(vm.state.rawValue) dockerReady=false mgmtReady=false detail=\(detail)")
        manager.serialPoll?.cancel()
        manager.stopBridges()
        manager.cleanupEphemeral()
        log("HARPOON_RUNTIME_UNAVAILABLE reason=unexpected-vm-termination restart=disabled")
        exit(9)
    }
}

lifecycle.transition(to: .starting)
let vm: VZVirtualMachine
do {
    vm = try manager.buildVM()
} catch {
    let e = error as NSError
    let reason = "invalid VZ configuration \(e.domain) \(e.code) \(e.localizedDescription)"
    lifecycle.fail(reason)
    fputs("validate failed: \(e)\n", stderr)
    exit(5)
}

lifecycle.transition(to: .booting)
log("starting VM kernel=\(config.kernelURL.lastPathComponent) initramfs=\(config.initramfsURL.lastPathComponent)")

signal(SIGPIPE, SIG_IGN)
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
func initiateShutdown(reason: String, failureCode: Int32 = 0) {
    if shuttingDown { return }
    shuttingDown = true
    manager.markExplicitStop()
    lifecycle.transition(to: .stopping)
    log("SHUTDOWN_INITIATED reason=\(reason) HARPOON_SIGNAL_RECEIVED \(reason)")
    EngineLog.shared.mark("SHUTDOWN_INITIATED")
    manager.serialPoll?.cancel()
    manager.stopBridges()
    if let vm = manager.vm {
        if vm.canStop {
            vm.stop { err in
                if let err = err {
                    lifecycle.fail("VM stop failure \(err)")
                    log("SHUTDOWN_FAILED stop error=\(err)")
                    manager.cleanupEphemeral()
                    exit(failureCode == 0 ? 8 : failureCode)
                }
                guard vm.state == .stopped else {
                    lifecycle.fail("VM stop completed without STOPPED state")
                    log("SHUTDOWN_FAILED state=\(vm.state.rawValue)")
                    manager.cleanupEphemeral()
                    exit(failureCode == 0 ? 8 : failureCode)
                }
                manager.cleanupEphemeral()
                lifecycle.transition(to: .stopped)
                log("SHUTDOWN_OK")
                exit(failureCode)
            }
            DispatchQueue.main.asyncAfter(deadline: .now()+8) {
                lifecycle.fail("VM stop timeout")
                log("SHUTDOWN_TIMEOUT VM termination unconfirmed")
                manager.cleanupEphemeral()
                exit(failureCode == 0 ? 8 : failureCode)
            }
        } else {
            guard vm.state == .stopped else {
                lifecycle.fail("VM cannot stop and termination is unconfirmed")
                manager.cleanupEphemeral()
                exit(failureCode == 0 ? 8 : failureCode)
            }
            manager.cleanupEphemeral()
            lifecycle.transition(to: .stopped)
            exit(failureCode)
        }
    } else {
        manager.cleanupEphemeral()
        lifecycle.transition(to: .stopped)
        exit(failureCode)
    }
}

let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigIntSrc.setEventHandler { initiateShutdown(reason: "SIGINT") }
sigTermSrc.setEventHandler { initiateShutdown(reason: "SIGTERM") }
sigIntSrc.resume(); sigTermSrc.resume()
log("HARPOON_SIGNAL_HANDLERS_INSTALLED DispatchSource SIGINT/SIGTERM POSIX SIG_IGN")

let readyPoll = DispatchSource.makeTimerSource(queue: .main)
readyPoll.schedule(deadline: .now()+1, repeating: 1)
var readyPollCancelled = false
readyPoll.setEventHandler {
    manager.checkSerial()
    if manager.bootReady && !readyPollCancelled {
        readyPollCancelled = true
        lifecycle.transition(to: .dockerReady)
        log("HARPOON_DOCKER_READY observed, starting bridges")
        guard manager.startBridges() else {
            readyPoll.cancel()
            lifecycle.fail("bridge startup failed")
            log("HARPOON_BRIDGE_START_FAILURE")
            initiateShutdown(reason: "BRIDGE_START_FAILURE")
            return
        }
        lifecycle.transition(to: .running)
        log("VM Running, vsock bridge active, socket \(config.dockerSocketPath)")
        log("HARPOON_RUNNING")
        EngineLog.shared.mark("HARPOON_RUNNING")
        let exists = FileManager.default.fileExists(atPath: config.dockerSocketPath)
        log("HARPOON_DOCKER_SOCK_EXISTS \(exists) perms=\( (try? FileManager.default.attributesOfItem(atPath: config.dockerSocketPath)[.posixPermissions] ) ?? 0 )")
    }
    if let r = manager.bootFailedReason, !readyPollCancelled {
        readyPollCancelled = true
        readyPoll.cancel()
        recordRuntimeFailure(RuntimeFailure(category: "docker_unavailable", message: "Docker did not become available inside the virtual machine.", source: "Harpoon guest", occurredAt: ISO8601DateFormatter().string(from: Date()), underlyingError: String(r.prefix(400))))
        lifecycle.fail("guest HARPOON_DOCKER_FAILED \(r)")
        log("GUEST_INIT_FAILURE HARPOON_DOCKER_FAILED \(r)")
        initiateShutdown(reason: "DOCKER_FAILED")
    }
}
readyPoll.resume()
manager.serialPoll = readyPoll

// M7 stop-file fallback (sandbox-safe): harpoon stop creates /tmp/harpoon-stop
let stopFile = HarpoonPaths.stopFilePath
try? FileManager.default.removeItem(atPath: stopFile)
let stopPoll = DispatchSource.makeTimerSource(queue: .main)
stopPoll.schedule(deadline: .now()+1, repeating: 1)
stopPoll.setEventHandler {
    if FileManager.default.fileExists(atPath: stopFile) {
        log("HARPOON_STOP_FILE_DETECTED \(stopFile)")
        try? FileManager.default.removeItem(atPath: stopFile)
        initiateShutdown(reason: "STOP_FILE")
    }
}
stopPoll.resume()

DispatchQueue.main.asyncAfter(deadline: .now()+config.bootTimeout) {
    if !manager.bootReady && manager.bootFailedReason == nil && !readyPollCancelled {
        readyPollCancelled = true
        readyPoll.cancel()
        manager.checkSerial()
        let tail = manager.serial?.tail(800) ?? ""
        let reason = "guest readiness timeout after \(config.bootTimeout)s"
        lifecycle.fail(reason)
        log("GUEST_INIT_FAILURE no HARPOON_DOCKER_READY after \(config.bootTimeout)s consoleBytesSeen=\(manager.serial?.snapshot().bytesSeen ?? -1) tail=\(tail)")
        initiateShutdown(reason: "BOOT_TIMEOUT", failureCode: 6)
    }
}

let vmStartRequestedAt = Date()
vm.start { result in
    if case .failure(let e) = result {
        let ne = e as NSError
        // The framework's own error is kept. Only when a process that started BEFORE this attempt has the disk open for writing is that
        // added: VZErrorDomain 2 alone does not mean "disk in use".
        if ne.domain == "VZErrorDomain", let extra = DiskInUse.evidence(diskPath: config.diskURL.path, predating: vmStartRequestedAt) {
            log("HOST_VZ_START_DISK_IN_USE_EVIDENCE \(extra)")
            fputs("start FAIL \(ne.domain) \(ne.code): \(extra)\n", stderr)
        }
        let reason = "VM start failure \(ne.domain) \(ne.code) \(ne.localizedDescription)"
        recordRuntimeFailure(RuntimeFailure(category: "vm_start_failed", message: "The virtual machine failed to start.", source: "Virtualization.framework", occurredAt: ISO8601DateFormatter().string(from: Date()), underlyingError: boundedNSErrorDetails(ne)))
        lifecycle.fail(reason)
        vmStartDiagnostics(error: ne, vm: vm, manager: manager, config: config)
        fputs("start FAIL \(ne.domain) \(ne.code)\n", stderr)
        log("HOST_VZ_START_FAILURE")
        manager.cleanupEphemeral()
        exit(7)
    }
    log("VM start SUCCESS state=\(vm.state.rawValue)")
}

RunLoop.main.run()
