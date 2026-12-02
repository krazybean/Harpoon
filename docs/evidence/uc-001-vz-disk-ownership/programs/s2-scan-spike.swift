import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
import Darwin

let base = CommandLine.arguments[1]
func sh(_ s: String) { let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", s]; try! p.run(); p.waitUntilExit() }
sh("rm -rf '\(base)'; mkdir -p '\(base)'; head -c 1048576 /dev/zero > '\(base)/disk.img'; ln '\(base)/disk.img' '\(base)/disk-hard.img'; ln -s '\(base)/disk.img' '\(base)/disk-sym.img'")
let id = ProcessScan.identity(ofPath: "\(base)/disk.img")!
print("target identity dev=\(id.dev) ino=\(id.ino)")

final class Child {
    let p = Process(); let inp = Pipe(); let out = Pipe(); var first = ""
    init(_ code: String, _ args: [String]) {
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); p.arguments = ["-I", "-c", code] + args
        p.standardInput = inp; p.standardOutput = out; try! p.run()
        first = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var pid: Int32 { p.processIdentifier }
    func stop() { try? inp.fileHandleForWriting.close(); p.waitUntilExit() }
}
let holderPy = "import os,sys\nm={'rw':os.O_RDWR,'ro':os.O_RDONLY,'wo':os.O_WRONLY}[sys.argv[2]]\nfd=os.open(sys.argv[1],m)\nif len(sys.argv)>3: os.unlink(sys.argv[3])\nprint('ready',flush=True)\nsys.stdin.read()"
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   \(what)" : "  FAIL \(what)"); if !ok { failures += 1 } }

func scan(_ extra: Set<Int32> = []) -> ProcessScan.Result { ProcessScan.run(disk: id, socketPaths: [], unreadable: extra) }

print("-- S2.1 holders by mode and path")
for (label, path, mode, writable) in [("rw original", "\(base)/disk.img", "rw", true), ("ro original", "\(base)/disk.img", "ro", false),
                                       ("wo original", "\(base)/disk.img", "wo", true), ("rw via hard link", "\(base)/disk-hard.img", "rw", true),
                                       ("rw via symlink", "\(base)/disk-sym.img", "rw", true), ("ro via hard link", "\(base)/disk-hard.img", "ro", false)] {
    let c = Child(holderPy, [path, mode]); let r = scan()
    let h = r.disk.first { $0.pid == c.pid }
    check(h != nil && h!.writable == writable, "\(label): found=\(h != nil) writable=\(h?.writable ?? false) (want \(writable))  cmd=\(h?.command ?? "-")")
    c.stop()
}
// alternate spelling of the directory (/tmp vs /private/tmp) is irrelevant because identity is by inode; prove through a /tmp alias path
if base.hasPrefix("/private/tmp/") {
    let alias = String(base.dropFirst("/private".count))
    let c = Child(holderPy, ["\(alias)/disk.img", "rw"]); let r = scan()
    check(r.disk.contains { $0.pid == c.pid && $0.writable }, "rw via /tmp alias path"); c.stop()
}
do { // the holder's own path name is gone (unlinked hard link), the inode is still open
    sh("ln '\(base)/disk.img' '\(base)/disk-extra.img'")
    let c = Child(holderPy, ["\(base)/disk-extra.img", "rw", "\(base)/disk-extra.img"]); let r = scan()
    check(r.disk.contains { $0.pid == c.pid && $0.writable }, "rw holder whose own pathname was unlinked (other links remain)"); c.stop()
}
do { let c = Child(holderPy, ["\(base)/disk.img", "rw"]); let r = ProcessScan.run(disk: id, socketPaths: [], ignoring: [getpid(), c.pid])
    check(!r.disk.contains { $0.pid == c.pid }, "ignoring set is honored"); c.stop() }

print("-- S2.2 incomplete scan")
do {
    let c = Child(holderPy, ["\(base)/disk.img", "rw"])
    let r = scan([c.pid])
    check(!r.complete && r.gaps.contains { $0.pid == c.pid && $0.blocking }, "forced-unreadable same-user process => complete=false, blocking gap")
    check(!r.disk.contains { $0.pid == c.pid }, "the holder is NOT reported when unreadable (so callers must refuse on !complete)")
    c.stop()
}
do { // zombie of this user must not make the scan incomplete
    let z = Child("import os,sys,time\nfor _ in range(1):\n    pid=os.fork()\n    if pid==0: os._exit(0)\n    print(pid,flush=True)\n    sys.stdin.read()", [])
    let zpid = Int32(z.first) ?? -1
    usleep(300_000)
    let r = scan()
    check(!r.gaps.contains { $0.pid == zpid }, "zombie child \(zpid) is skipped, not reported as a gap"); z.stop()
}
print("-- S2.3 whole-system classification (no fixtures)")
do {
    let t0 = Date(); let r = scan(); let dt = Date().timeIntervalSince(t0)
    let blocking = r.gaps.filter { $0.blocking }, other = r.gaps.filter { !$0.blocking }
    print("  inspected=\(r.inspected) gaps=\(r.gaps.count) blocking=\(blocking.count) nonBlocking(other users)=\(other.count) tableError=\(r.tableError ?? "none") complete=\(r.complete) time=\(String(format: "%.3f", dt))s")
    var reasons: [String: Int] = [:]; for g in r.gaps { reasons["\(g.blocking ? "BLOCKING" : "other-user") \(g.reason)", default: 0] += 1 }
    for (k, v) in reasons.sorted(by: { $0.key < $1.key }) { print("   \(v) x \(k)") }
    for g in blocking.prefix(5) { var nb = [CChar](repeating: 0, count: 64); _ = proc_name(g.pid, &nb, 64); print("   blocking sample pid \(g.pid) \(String(cString: nb)): \(g.reason)") }
    check(true, "classification printed")
}
print("-- S2.4 socket ownership")
do {
    sh("rm -rf /tmp/u1s2; mkdir -p /tmp/u1s2"); let sock = "/tmp/u1s2/ns.sock"
    let srv = Child("import os,sys,socket\ns=socket.socket(socket.AF_UNIX);s.bind(sys.argv[1]);s.listen(0)\nprint('ready',flush=True)\nsys.stdin.read()", [sock])
    func owners() -> ProcessScan.Result { ProcessScan.run(disk: nil, socketPaths: [sock]) }
    check(owners().sockets.contains { $0.pid == srv.pid }, "listener found while its node exists")
    // saturate the backlog: listener never accepts
    let flood = Child("import socket,sys\nfs=[]\nfor i in range(20):\n    c=socket.socket(socket.AF_UNIX);c.setblocking(False)\n    try: c.connect(sys.argv[1])\n    except Exception as e: pass\n    fs.append(c)\nprint('ready',flush=True)\nsys.stdin.read()", [sock])
    var probe = socket(AF_UNIX, SOCK_STREAM, 0); var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
    _ = sock.withCString { s in withUnsafeMutablePointer(to: &a.sun_path) { d in strncpy(UnsafeMutableRawPointer(d).assumingMemoryBound(to: CChar.self), s, 103) } }
    let fl = fcntl(probe, F_GETFL); _ = fcntl(probe, F_SETFL, fl | O_NONBLOCK)
    let cr = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    print("  probe connect() with full backlog returned \(cr) errno=\(errno) (\(String(cString: strerror(errno))))")
    close(probe); probe = -1
    check(owners().sockets.contains { $0.pid == srv.pid }, "listener still found when its backlog is saturated")
    check(!owners().sockets.contains { $0.pid == flood.pid }, "client sockets are not counted as owners")
    unlink(sock)
    check(!FileManager.default.fileExists(atPath: sock) && owners().sockets.contains { $0.pid == srv.pid }, "listener found AFTER its pathname was unlinked (the UC-001 state)")
    let alias = "/private/tmp/u1s2/ns.sock"
    check(ProcessScan.run(disk: nil, socketPaths: [alias]).sockets.contains { $0.pid == srv.pid }, "found through the /tmp alias spelling")
    check(ProcessScan.run(disk: nil, socketPaths: ["/tmp/u1s2/other.sock"]).sockets.isEmpty, "a different path has no owner")
    flood.stop(); srv.stop()
    check(owners().sockets.isEmpty, "no owner after the listener exits")
}
print(failures == 0 ? "S2 RESULT: all checks passed" : "S2 RESULT: \(failures) check(s) FAILED")
exit(failures == 0 ? 0 : 1)
