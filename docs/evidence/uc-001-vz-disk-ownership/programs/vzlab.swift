import Foundation
import Virtualization
import Darwin
setvbuf(stdout, nil, _IOLBF, 0)
let a = CommandLine.arguments

// ---- mode: holders <path> : who has this inode open, with open flags (FHASLOCK 0x4000 == a flock() is held through that descriptor)
if a.count >= 3, a[1] == "holders" {
    var st = stat(); guard stat(a[2], &st) == 0 else { print("cannot stat"); exit(1) }
    var pids = [Int32](repeating: 0, count: 8192)
    let n = Int(proc_listallpids(&pids, Int32(pids.count * 4)))
    for pid in pids.prefix(n) where pid > 0 {
        var buf = [proc_fdinfo](repeating: proc_fdinfo(), count: 2048)
        let r = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &buf, Int32(buf.count * MemoryLayout<proc_fdinfo>.stride))
        if r <= 0 { continue }
        for f in buf.prefix(Int(r) / MemoryLayout<proc_fdinfo>.stride) where f.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var vp = vnode_fdinfowithpath(); let sz = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDVNODEPATHINFO, &vp, sz) == sz else { continue }
            let s = vp.pvip.vip_vi.vi_stat
            if s.vst_dev == UInt32(bitPattern: st.st_dev) && s.vst_ino == UInt64(st.st_ino) {
                var nb = [CChar](repeating: 0, count: 64); _ = proc_name(pid, &nb, 64)
                let fl = vp.pfi.fi_openflags
                print("HOLDER pid=\(pid) cmd=\(String(cString: nb)) fd=\(f.proc_fd) openflags=0x\(String(fl, radix: 16)) writable=\(fl & 2 != 0) flock=\(fl & 0x4000 != 0)")
            }
        }
    }
    exit(0)
}

// ---- mode: vm <image> <name> <maxSeconds> : start a minimal guest and hold it until "stop" on stdin / EOF / SIGTERM
guard a.count >= 5, a[1] == "vm", let kernel = ProcessInfo.processInfo.environment["UC_KERNEL"] else { print("usage: vzlab vm <image> <name> <maxSec>  (env UC_KERNEL)"); exit(2) }
let image = a[2], name = a[3], maxSec = Double(a[4])!
func say(_ s: String) { print("[\(name)] \(s)") }
DispatchQueue.global().asyncAfter(deadline: .now() + maxSec) { say("SELF_TIMEOUT after \(maxSec)s"); _exit(3) }

let cfg = VZVirtualMachineConfiguration()
cfg.cpuCount = VZVirtualMachineConfiguration.minimumAllowedCPUCount
cfg.memorySize = max(VZVirtualMachineConfiguration.minimumAllowedMemorySize, 128 << 20)
let bl = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: kernel)); bl.commandLine = "panic=0 loglevel=0"; cfg.bootLoader = bl
do {
    let att = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: image), readOnly: false)
    cfg.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: att)]
    try cfg.validate()
} catch { say("CONFIG_ERR \((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)"); exit(4) }
say("CONFIG_OK cpus=\(cfg.cpuCount) memMiB=\(cfg.memorySize >> 20) devices=blk-only(no net/serial/vsock/balloon)")
let vm = VZVirtualMachine(configuration: cfg)
final class D: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ v: VZVirtualMachine) { say("GUEST_DID_STOP") }
    func virtualMachine(_ v: VZVirtualMachine, didStopWithError e: Error) { say("DID_STOP_WITH_ERROR \(e.localizedDescription)") }
}
let delegate = D(); vm.delegate = delegate
var last = -1
let poll = DispatchSource.makeTimerSource(queue: .main); poll.schedule(deadline: .now(), repeating: 0.25)
poll.setEventHandler { if vm.state.rawValue != last { last = vm.state.rawValue; say("STATE \(vm.state.rawValue)") } }; poll.resume()

func stopAndExit() {
    guard vm.canStop else { say("CANNOT_STOP state=\(vm.state.rawValue)"); exit(vm.state == .stopped ? 0 : 5) }
    vm.stop { err in say(err == nil ? "STOPPED" : "STOP_ERR \(err!.localizedDescription)"); exit(err == nil ? 0 : 6) }
}
signal(SIGTERM, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main); term.setEventHandler { say("SIGTERM"); stopAndExit() }; term.resume()
DispatchQueue.global().async { while let l = readLine() { if l == "stop" { break } }; DispatchQueue.main.async { stopAndExit() } }

if let k = ProcessInfo.processInfo.environment["UC_SELF_LOCK"] {   // engine-style: this very process holds the lock when it asks VZ to start
    let fd = open(image, O_RDWR | O_CLOEXEC); let r = flock(fd, (k == "EX" ? LOCK_EX : LOCK_SH) | LOCK_NB)
    say("SELF_LOCK \(k) \(r == 0 ? "acquired" : "FAILED errno \(errno)") on fd \(fd)")
}
say("START_REQUESTED")
let t0 = Date()
vm.start { r in
    switch r {
    case .success: say("START_OK after \(String(format: "%.2f", Date().timeIntervalSince(t0)))s state=\(vm.state.rawValue)")
    case .failure(let e): let ns = e as NSError; say("START_ERR domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription) reason=\(ns.localizedFailureReason ?? "-") underlying=\((ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain) \($0.code) \($0.localizedDescription)" } ?? "-")")
    }
}
dispatchMain()
