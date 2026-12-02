import Foundation
import Virtualization
import Darwin

func handleDoctor() -> Int32 {
    var passed=0, warned=0, failed=0
    func check(_ ok: Bool, _ msg: String, warn: Bool=false) {
        if ok { cliPrint("PASS  \(msg)"); passed+=1 }
        else if warn { cliPrint("WARN  \(msg)"); warned+=1 }
        else { cliPrint("FAIL  \(msg)"); failed+=1 }
    }
    cliPrint("Harpoon Doctor")
    cliPrint("")
    // HOST
    let ver = ProcessInfo.processInfo.operatingSystemVersionString
    check(true, "macOS \(ver)")
    #if arch(arm64)
    check(true, "architecture arm64")
    #elseif arch(x86_64)
    check(true, "architecture x86_64 (Intel guest)")
    #else
    check(false, "architecture unsupported", warn:true)
    #endif
    check(VZVirtualMachine.isSupported, "Virtualization.framework available")
    // HARPOON
    let bin = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
    check(FileManager.default.isExecutableFile(atPath: bin), "binary \(bin)")
    let appDir = HarpoonPaths.appSupportDir.path
    check(FileManager.default.isWritableFile(atPath: appDir) || FileManager.default.fileExists(atPath: appDir), "runtime directory writable \(appDir)")
    let runtime = RuntimeConfig.fromEnvironment()
    let kernel = runtime.kernelURL.path
    check(FileManager.default.fileExists(atPath: kernel), "kernel \(kernel)")
    let initramfs = runtime.initramfsURL.path
    check(FileManager.default.fileExists(atPath: initramfs), "initramfs \(initramfs)")
    let disk = runtime.diskURL.path
    let diskExists = FileManager.default.fileExists(atPath: disk)
    let diskPending = RuntimeConfig.wouldProvisionRootDisk(runtime.diskURL)
    check(diskExists, "disk \(disk)" + (diskPending ? " (not created yet; the first start creates it)" : ""), warn: diskPending)
    if diskExists, let attrs = try? FileManager.default.attributesOfItem(atPath: disk), let sz = attrs[.size] as? UInt64 {
        cliPrint("INFO  disk logical bytes \(sz)")
    }
    // The doctor is run on request, so it pays for the process scan (tens of milliseconds) that status polling must not.
    let snap = statusSnapshot(verify: true)
    let lockHeld = isLockHeld()
    // RUNTIME STATE (UC-002). An abnormal runtime must never read as a clean result, so what is wrong comes first, as FAIL/WARN lines.
    // (A line here must not contain the doctor's own counting words: the desktop parses them.)
    cliPrint("")
    cliPrint("Runtime state: \(snap.state)" + (snap.reasons.isEmpty ? "" : " [\(snap.reasons.joined(separator: ", "))]"))
    let ownerPids = Array(Set(snap.verification.socketOwnerPids + snap.verification.diskWriterPids)).sorted()
    if snap.live && snap.state == "degraded" {
        let who = snap.pid.map { " (PID \($0))" } ?? ""
        let age = snap.processAgeSeconds.map { " for \(describeAge($0))" } ?? ""
        check(false, "RUNTIME UNREACHABLE: the engine process\(who) is alive\(age) but is not answering. Its applications may still be serving through forwarded ports; nothing here shows that they stopped.")
        for name in snap.missingEndpoints { check(false, "endpoint missing: \(describeMissingEndpoints([name]))") }
        if snap.sockExists && !snap.dockerReady { check(false, "Docker socket exists but the daemon does not answer") }
        cliPrint("INFO  Nothing was started, stopped or repaired. 'harpoon start' refuses while this engine is alive. To restore the endpoints, back up what you rely on, stop the engine in a controlled way ('harpoon stop'), then start it again. See docs/runtime-state.md.")
    }
    if snap.reasons.contains("engine-found-without-metadata") {
        check(false, "the runtime files say nothing is running, but processes \(ownerPids.map(String.init).joined(separator: ", ")) own the disk or the endpoints: recorded metadata and observed processes disagree")
    }
    if snap.reasons.contains("ownership-mismatch") {
        check(false, "the recorded PID \(snap.pid.map(String.init) ?? "?") is not the process that owns the endpoints (\(snap.verification.socketOwnerPids.map(String.init).joined(separator: ", "))): runtime metadata and observed processes disagree")
    }
    if snap.live && (snap.reasons.contains("pid-file-stale") || snap.reasons.contains("pid-file-missing")) {
        check(false, "an engine is alive but the PID file does not identify it (\(snap.reasons.contains("pid-file-missing") ? "no PID file" : "stale PID file"))", warn: true)
    }
    if snap.live && snap.reasons.contains("lock-not-held") && snap.state != "degraded" {
        check(false, "the namespace lock \(HarpoonPaths.lockPath) is missing or not held although the engine is alive: ownership checks cannot rely on it", warn: true)
    } else if snap.live && snap.state == "degraded" && snap.reasons.contains("lock-not-held") {
        check(false, "the namespace lock \(HarpoonPaths.lockPath) is missing or not held although the engine is alive", warn: true)
    }
    if snap.state == "running" && snap.missingEndpoints.contains("control") {
        check(false, "control socket \(HarpoonPaths.controlSocketPath) is missing while the engine is serving (memory balloon control is unavailable)", warn: true)
    }
    if snap.reasons.contains("ownership-unverifiable") {
        let pids = snap.verification.unreadablePids.map(String.init).joined(separator: ", ")
        check(false, "ownership could not be fully verified: process(es) \(pids.isEmpty ? "unknown" : pids) could not be inspected, so \"\(snap.state)\" rests on the runtime files and the processes that could be seen", warn: true)
    }
    if snap.state == "stopping" { cliPrint("INFO  the engine is stopping: a stop was requested and it has not exited yet") }
    if snap.state == "starting", let age = snap.processAgeSeconds { cliPrint("INFO  the engine started \(describeAge(age)) ago and is not ready yet; after \(describeAge(RuntimeClassifier.startupGrace())) it is reported as degraded") }
    check(!lockHeld || snap.state=="running" || snap.state=="starting" || snap.state=="stopping" || snap.state=="degraded", "lock state (held=\(lockHeld) state=\(snap.state))", warn: lockHeld && snap.state=="stopped")
    // PID
    if let pid = snap.pid {
        check(snap.alive, "PID \(pid) alive", warn:!snap.alive)
        if snap.alive { check(snap.isHarpoon, "PID is harpoon") }
    } else {
        cliPrint("INFO  no PID file (stopped)")
    }
    // socket
    let sockExists = FileManager.default.fileExists(atPath: HarpoonPaths.dockerSocketPath)
    if snap.state=="running" {
        check(sockExists, "socket \(HarpoonPaths.dockerSocketPath)")
        var st = stat()
        let permsOk = stat(HarpoonPaths.dockerSocketPath, &st)==0 && (st.st_mode & 0o777)==0o600
        check(permsOk, "socket 0600")
    } else if !(snap.live && snap.state == "degraded") {
        cliPrint("INFO  socket exists=\(sockExists) (expected when running)")
    }
    // DOCKER — decomposed per 3B
    if let docker = findDocker() {
        check(true, "Docker CLI ................. PASS \(docker)")
        let (code, out, _) = runDocker(["--version"])
        if code==0 { cliPrint("INFO  \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
        let (compInstalled, compVer) = dockerComposeVersion()
        if compInstalled {
            check(true, "Docker Compose plugin ...... PASS \(compVer)")
        } else {
            check(false, "Docker Compose plugin ...... FAIL — unavailable via \(docker) (checked: docker compose version) — \(compVer.isEmpty ? "no output" : compVer)", warn:true)
        }
        let context = inspectDockerContext(harpoonContextName)
        if let ep = context.endpoint {
            check(ep==harpoonSocketEndpoint, "Harpoon context ............ PASS \(ep)")
            if ep != harpoonSocketEndpoint { cliPrint("INFO  expected \(harpoonSocketEndpoint) — run: harpoon docker setup") }
        } else {
            let detail = context.error?.isEmpty == false ? context.error! : "not found"
            let missing = detail.lowercased().contains("not found") || detail.lowercased().contains("no such context")
            check(false, "Harpoon context ............ FAIL — \(missing ? "not installed" : "unavailable") via \(docker): \(detail) — endpoint \(harpoonSocketEndpoint)", warn:true)
        }
        if let cur = currentDockerContext() { cliPrint("INFO  active context \(cur) (default unchanged after setup)") }
        let env = ProcessInfo.processInfo.environment
        cliPrint("INFO  Docker config ............. \(dockerConfigPath())")
        cliPrint("INFO  Docker environment ......... DOCKER_HOST=\(env["DOCKER_HOST"] ?? "<unset>") DOCKER_CONTEXT=\(env["DOCKER_CONTEXT"] ?? "<unset>")")
        if snap.state=="running" && sockExists {
            let (c, vOut, vErr) = runDocker(harpoonDockerTarget() + ["version"])
            if c==0 {
                let verLine = vOut.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespaces) ?? ""
                check(true, "Docker Engine .............. PASS \(verLine)")
            } else {
                let detail = vErr.trimmingCharacters(in: .whitespacesAndNewlines)
                check(false, "Docker Engine .............. FAIL — unreachable via harpoon context using \(docker)\(detail.isEmpty ? "" : ": \(detail)")")
            }
        } else if snap.state=="running" {
            check(false, "Harpoon socket ............. FAIL — socket not found (expected \(HarpoonPaths.dockerSocketPath))")
        } else {
            // VM stopped: CLI/context can still PASS, socket/Engine report stopped accurately, don't mark context invalid
            if snap.live {
                // Never say "stopped" about an engine that is alive: that is the claim this whole change exists to stop making.
                cliPrint("INFO  Harpoon socket ............. not available (state: \(snap.state)) exists=\(sockExists) — the engine is alive; see the runtime state above")
                cliPrint("INFO  Docker Engine .............. not reachable (state: \(snap.state)); the VM was not found stopped")
            } else {
                cliPrint("INFO  Harpoon socket ............. not running (expected when VM stopped) exists=\(sockExists) — CLI/context checks above still valid")
                cliPrint("INFO  Docker Engine .............. not running (VM stopped) — start with harpoon start")
            }
        }
        let creds = credsStoreStatus()
        if creds.status == "WARN" {
            check(false, "Docker credential helper ... WARN — config references docker-credential-desktop but helper not installed (credsStore: \(creds.store ?? "")) — Harpoon does not require Docker Desktop", warn:true)
            if let w = creds.warning { cliPrint("WARN  \(w)") }
        } else if let s = creds.store {
            check(true, "Docker credential helper ... PASS (credsStore: \(s))")
        } else {
            check(true, "Docker credential helper ... PASS")
        }
    } else {
        check(false, "Docker CLI ................. FAIL — Docker CLI not installed/found (checked runnable PATH entries, /opt/homebrew/bin/docker, /usr/local/bin/docker, /usr/bin/docker, bundled docker beside harpoon) — Install Docker CLI; Docker Desktop NOT required", warn:false)
        check(false, "Docker Compose plugin ...... FAIL — Docker CLI not found", warn:true)
        check(false, "Harpoon context ............ FAIL — Docker CLI not found", warn:true)
        cliPrint("INFO  Harpoon socket ............. skipped — Docker CLI not found")
        cliPrint("INFO  Docker Engine .............. skipped — Docker CLI not found")
        let creds = credsStoreStatus()
        if creds.status == "WARN" {
            check(false, "Docker credential helper ... WARN — \(creds.warning ?? "")", warn:true)
        }
    }
    // RUNTIME
    if snap.state=="stale" { check(false, "stale PID metadata", warn:true) }
    if snap.state=="degraded" && !snap.live { check(false, "degraded state (a socket exists with no engine behind it)", warn:true) }
    // Stage 3A mgmt channel
    let mgmtExists = FileManager.default.fileExists(atPath: HarpoonPaths.mgmtSocketPath)
    if snap.state=="running" {
        check(mgmtExists, "mgmt socket \(HarpoonPaths.mgmtSocketPath)")
        if mgmtExists {
            var st = stat()
            let permsOk = stat(HarpoonPaths.mgmtSocketPath, &st)==0 && (st.st_mode & 0o777)==0o600
            check(permsOk, "mgmt socket 0600")
            let mgmtReachable = isMgmtServiceReachable()
            check(mgmtReachable, "mgmt service reachable (vsock 2377)")
            if mgmtReachable {
                // Guest DNS: ask each configured resolver about "localhost" (a reply of any kind proves it is alive; no public name is
                // involved). Read-only: `cat /etc/resolv.conf` and `nslookup localhost <resolver>` in the guest.
                let resolv = mgmtExecCapture(argv: ["cat", "/etc/resolv.conf"])
                if resolv.code == 0 {
                    let servers = Array(guestNameservers(resolv.stdout).prefix(3))
                    var probes: [String: ResolverProbe] = [:]
                    for ns in servers {
                        let r = mgmtExecCapture(argv: ["nslookup", "localhost", ns])
                        probes[ns] = classifyResolverProbe(exit: r.code, stdout: r.stdout, stderr: r.stderr)
                    }
                    let verdict = assessGuestDNS(nameservers: servers, probes: probes, hostServers: hostDNSServers())
                    check(verdict.ok, "Guest DNS ................. \(verdict.message)", warn: true)
                    for note in verdict.notes { cliPrint("INFO  Guest DNS ................. \(note)") }
                } else {
                    check(false, "Guest DNS ................. FAIL — cannot read the guest's /etc/resolv.conf: \(resolv.stderr)", warn: true)
                }
            }
        }
        if let log = try? String(contentsOfFile: HarpoonPaths.logFile.path, encoding: .utf8) {
            check(log.contains("HARPOON_MGMT_READY"), "HARPOON_MGMT_READY in log")
        } else {
            check(false, "HARPOON_MGMT_READY in log")
        }
    } else {
        cliPrint("INFO  mgmt exists=\(mgmtExists) (expected when running)")
    }
    // STORAGE (Stage 3C) — immutable template vs mutable user disk, sparse, grow-only
    let backing = diskBackingPathForStatus()
    let backingExists = FileManager.default.fileExists(atPath: backing)
    if backingExists {
        let (logical, physical) = RuntimeConfig.backingFileInfo(at: backing)
        check(true, "Persistent disk ............ PASS \(backing)")
        cliPrint("INFO  Logical capacity ........... \(RuntimeConfig.formatBytes(logical)) (\(logical) bytes)")
        cliPrint("INFO  Host allocation ............ \(RuntimeConfig.formatBytes(physical)) (\(physical) bytes) sparse")
        if logical < RuntimeConfig.minProvisionBytes {
            check(false, "Persistent disk logical < 2G (\(RuntimeConfig.formatBytes(logical))) — should be >=2G (template size, existing disks <32G remain valid)", warn:true)
        }
        // Config vs actual mismatch (Stage 3C B)
        if let cfgDiskStr = loadUserConfig().0?.diskSize, let cfgBytes = RuntimeConfig.parseDiskSize(cfgDiskStr) {
            if cfgBytes != logical {
                cliPrint("INFO  Configured disk-size ...... \(cfgDiskStr) (\(RuntimeConfig.formatBytes(cfgBytes))) vs actual \(RuntimeConfig.formatBytes(logical)) — not auto-resized; run harpoon disk resize \(cfgDiskStr) (VM stopped, grow-only)")
                if cfgBytes > logical {
                    check(false, "Configured disk-size \(cfgDiskStr) > actual \(RuntimeConfig.formatBytes(logical)) — pending explicit resize", warn:true)
                }
            }
        }
        if let info = guestFilesystemInfoViaMgmt(), let cap = info.capacity {
            cliPrint("INFO  Filesystem capacity ........ \(RuntimeConfig.formatBytes(cap))")
            if let free = info.free { cliPrint("INFO  Filesystem free ............ \(RuntimeConfig.formatBytes(free))") }
            if !DiskPolicy.filesystemMatchesBacking(capacity: cap, logical: logical) {
                check(false, "Persistent disk backing \(RuntimeConfig.formatBytes(logical)) exceeds filesystem usable capacity \(RuntimeConfig.formatBytes(cap)) by more than ext4 overhead — inspect resize state", warn:true)
            } else {
                check(true, "Filesystem capacity consistent with backing (ext4 overhead allowed)")
            }
            if let free = info.free, free < 512 * 1024 * 1024 {
                check(false, "Filesystem low free space \(RuntimeConfig.formatBytes(free))", warn:true)
            }
        } else if snap.state=="running" {
            check(false, "Filesystem capacity ........ FAIL — mgmt not reachable for live stats", warn:true)
        } else {
            cliPrint("INFO  Filesystem capacity ........ unavailable (\(snap.live ? "runtime unreachable" : "VM stopped")) — backing above is authoritative")
        }
        // low guest space / interrupted expansion: say what to run, never act
        for line in diskAdvisoryLines(collectDiskFacts()) { cliPrint("WARN  \(line)"); warned += 1 }
        // host free space
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: backing), let freeHost = attrs[.systemFreeSize] as? UInt64, freeHost < 2 * 1024 * 1024 * 1024 {
            check(false, "Host filesystem low free \(RuntimeConfig.formatBytes(freeHost)) — sparse growth may fail", warn:true)
        }
    } else {
        let desired = RuntimeConfig.desiredProvisionBytes()
        check(false, "Persistent disk ............ not yet provisioned — will be \(RuntimeConfig.formatBytes(desired)) at \(backing) on first start", warn:true)
    }
    // config
    let (cfg, err) = loadUserConfig()
    if let e = err { check(false, "config invalid: \(e)") } else if cfg != nil { cliPrint("INFO  user config present") }
    cliPrint("")
    if snap.live && snap.state == "degraded" { cliPrint("Runtime problem found: the engine is alive but cannot be reached. The FAIL lines at the top say what is missing.") }
    cliPrint("\(passed) passed, \(warned) warnings, \(failed) failures")
    return failed>0 ? 1 : 0
}
