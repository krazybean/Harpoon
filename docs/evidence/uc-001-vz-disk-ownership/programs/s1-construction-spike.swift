import Foundation
import Virtualization
import Darwin
setvbuf(stdout, nil, _IOLBF, 0)

var failures = 0
func note(_ s: String) { print("  \(s)") }
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   \(what)" : "  FAIL \(what)"); if !ok { failures += 1 } }

let dir = "/tmp/u1s1"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
let img = "\(dir)/disposable.img", kernel = "\(dir)/kernel-dummy"
FileManager.default.createFile(atPath: img, contents: nil); truncate(img, 64 << 20)
FileManager.default.createFile(atPath: kernel, contents: Data(count: 1 << 20))
let url = URL(fileURLWithPath: img)
let id = ProcessScan.identity(ofPath: img)!

func tryLock(_ label: String) -> Int32 {   // can ANOTHER open file description take the exclusive lock right now?
    let fd = open(img, O_RDWR); defer { close(fd) }
    let r = flock(fd, LOCK_EX | LOCK_NB); let e = errno
    if r == 0 { flock(fd, LOCK_UN) }
    note("\(label): independent flock(LOCK_EX|NB) -> \(r == 0 ? "acquired" : "refused errno \(e)")")
    return r == 0 ? 0 : e
}
func attach(_ label: String, readOnly: Bool = false) -> VZDiskImageStorageDeviceAttachment? {
    do { let a = try VZDiskImageStorageDeviceAttachment(url: url, readOnly: readOnly); note("\(label): attachment constructed"); return a }
    catch { note("\(label): attachment REFUSED: \((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)"); return nil }
}
func holders(_ label: String) {
    let r = ProcessScan.run(disk: id, socketPaths: [])
    note("\(label): holders=\(r.disk.map { "\($0.command)#\($0.pid)\($0.writable ? "(rw)" : "(ro)")" }) scanComplete=\(r.complete)")
}
func vmConfig(_ a: VZStorageDeviceAttachment) -> VZVirtualMachineConfiguration {
    let c = VZVirtualMachineConfiguration()
    c.cpuCount = 2; c.memorySize = 512 << 20
    c.bootLoader = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: kernel))
    c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: a)]
    return c
}

print("S1: VZ supported=\(VZVirtualMachine.isSupported)")

print("-- S1.0 baseline: does VZ itself take a lock on the image?")
_ = tryLock("before any attachment")
var a0: VZDiskImageStorageDeviceAttachment? = attach("baseline RW")
_ = tryLock("while a RW attachment object exists")
holders("with attachment object")
let cfg0 = vmConfig(a0!)
do { try cfg0.validate(); note("configuration.validate() OK (no lock held by us)") } catch { note("validate error: \(error)") }
_ = tryLock("after validate()")
let vm0 = VZVirtualMachine(configuration: cfg0)
note("VZVirtualMachine constructed, state=\(vm0.state.rawValue) (NOT started)")
_ = tryLock("while a constructed (not started) VM exists")
holders("with constructed VM")
a0 = nil

print("-- S1.1 another PROCESS holds the exclusive flock")
do {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = ["-I", "-c", "import fcntl,os,sys\nfd=os.open(sys.argv[1],os.O_RDWR)\nfcntl.flock(fd,fcntl.LOCK_EX)\nprint('ready',flush=True)\nsys.stdin.read()", img]
    let o = Pipe(), i = Pipe(); p.standardOutput = o; p.standardInput = i; try! p.run(); _ = o.fileHandleForReading.availableData
    _ = tryLock("python holds LOCK_EX")
    let a = attach("RW attachment while another process holds LOCK_EX"); check(a != nil, "attachment constructs while another process holds the exclusive flock")
    if let a = a {
        let c = vmConfig(a)
        do { try c.validate(); check(true, "configuration validates") } catch { check(false, "configuration validate failed: \(error)") }
        let vm = VZVirtualMachine(configuration: c); note("VM object constructed, state=\(vm.state.rawValue)")
        holders("after VM construction")
    }
    try? i.fileHandleForWriting.close(); p.waitUntilExit()
}

print("-- S1.2 THIS process holds the exclusive flock (the engine's situation)")
do {
    let lockFd = open(img, O_RDWR | O_CLOEXEC); precondition(flock(lockFd, LOCK_EX | LOCK_NB) == 0)
    _ = tryLock("engine-style LOCK_EX held")
    let a = attach("RW attachment with own LOCK_EX held"); check(a != nil, "attachment constructs while this process holds the exclusive flock")
    if let a = a {
        let c = vmConfig(a)
        do { try c.validate(); check(true, "configuration validates") } catch { check(false, "configuration validate failed: \(error)") }
        let vm = VZVirtualMachine(configuration: c); note("VM object constructed, state=\(vm.state.rawValue)")
        _ = tryLock("after VM construction")
        holders("after VM construction (engine lock held)")
        let a2 = attach("second RW attachment, same image, same process"); note("second attachment => \(a2 == nil ? "refused" : "constructed")")
    }
    close(lockFd)
}
print(failures == 0 ? "S1 (construction level) RESULT: no conflict observed" : "S1 RESULT: \(failures) FAILURE(S)")
