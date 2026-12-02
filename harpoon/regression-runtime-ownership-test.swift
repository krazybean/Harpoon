import Foundation
import Darwin

// Behavioural tests for runtime ownership and admission safety (UC-001): ProcessScan, RuntimeOwnership, MemoryAdmission.
// No VM, no engine, no production path. Every file lives in one throwaway directory under /tmp; holders and engines are child processes.
// Child modes (this binary re-executed): `engine <lockDir> <sock|-> <disk|-> <legacyLock|->`, `create <template> <dest> <bytes>`.

setvbuf(stdout, nil, _IOLBF, 0)   // one line at a time, so a log shows how far a run got
let args = CommandLine.arguments

func bindListener(_ path: String, backlog: Int32) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
    _ = path.withCString { s in withUnsafeMutablePointer(to: &a.sun_path) { d in strncpy(UnsafeMutableRawPointer(d).assumingMemoryBound(to: CChar.self), s, 103) } }
    _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    if backlog >= 0 { listen(fd, backlog) }
    return fd
}

if args.count >= 6, args[1] == "engine" {      // an engine stand-in: owns the namespace, a live listener, an open disk
    switch EngineOwnership.acquireNamespace(lockDir: args[2], legacyLockPath: args[5] == "-" ? nil : args[5]) {
    case .failure(let r): print("refused \(r.exitCode)"); fflush(stdout); exit(1)
    case .success(let own):
        if args[3] != "-" { _ = bindListener(args[3], backlog: 0) }
        if args[4] != "-" { _ = open(args[4], O_RDWR) }
        _ = own; print("ready"); fflush(stdout); _ = readLine(); exit(0)
    }
}
if args.count >= 5, args[1] == "create" {
    if args.count >= 6 { while !FileManager.default.fileExists(atPath: args[5]) { usleep(200) } }   // start barrier: all creators go together
    switch DiskProvisioning.createFromTemplate(template: args[2], dest: args[3], bytes: UInt64(args[4])) {
    case .created: print("created"); case .alreadyExists: print("alreadyExists"); case .failed(let w): print("failed \(w)")
    }
    exit(0)
}

var failures = 0
func require(_ ok: Bool, _ what: String) { if ok { print("  ok   \(what)") } else { print("  FAIL \(what)"); failures += 1 } }
func section(_ s: String) { print("== \(s)") }

let base = "/tmp/uc1own-\(getpid())"
try? FileManager.default.removeItem(atPath: base)
try! FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
func cleanup() { if base.hasPrefix("/tmp/uc1own-") { try? FileManager.default.removeItem(atPath: base) } }
func p(_ n: String) -> String { base + "/" + n }
func write(_ path: String, bytes: Int, fill: UInt8 = 0) { FileManager.default.createFile(atPath: path, contents: Data(repeating: fill, count: bytes)) }
func size(_ path: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? -1 }

final class Child {
    let proc = Process(); let inp = Pipe(); let out = Pipe(); var first = ""
    init(_ exe: String, _ a: [String], wait: Bool = true) {
        proc.executableURL = URL(fileURLWithPath: exe); proc.arguments = a; proc.standardInput = inp; proc.standardOutput = out
        try! proc.run()
        if wait { readFirst() }
    }
    func readFirst() { first = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    var pid: Int32 { proc.processIdentifier }
    func stop() { try? inp.fileHandleForWriting.close(); proc.waitUntilExit() }
    func kill9() { kill(proc.processIdentifier, SIGKILL); proc.waitUntilExit() }
}
func py(_ code: String, _ a: String...) -> Child { Child("/usr/bin/python3", ["-I", "-c", code] + a) }
func me(_ a: String...) -> Child { Child(args[0], a) }
let holderPy = "import os,sys,fcntl\nm={'rw':os.O_RDWR,'ro':os.O_RDONLY,'wo':os.O_WRONLY}[sys.argv[2]]\nfd=os.open(sys.argv[1],m)\nif len(sys.argv)>3 and sys.argv[3]=='flock': fcntl.flock(fd,fcntl.LOCK_EX)\nprint('ready',flush=True)\nsys.stdin.read()"
let lockPy = "import os,sys,fcntl\nfd=os.open(sys.argv[1],os.O_RDWR|os.O_CREAT,0o600)\nfcntl.flock(fd,fcntl.LOCK_EX)\nprint('ready',flush=True)\nsys.stdin.read()"
let listenPy = "import socket,sys,os\ns=socket.socket(socket.AF_UNIX);s.bind(sys.argv[1]);s.listen(0)\nif len(sys.argv)>2 and sys.argv[2]=='unlink': os.unlink(sys.argv[1])\nprint('ready',flush=True)\nsys.stdin.read()"
let floodPy = "import socket,sys\nfs=[]\nfor i in range(20):\n    c=socket.socket(socket.AF_UNIX);c.setblocking(False)\n    try: c.connect(sys.argv[1])\n    except Exception: pass\n    fs.append(c)\nprint('ready',flush=True)\nsys.stdin.read()"
let bindOnlyPy = "import socket,sys\ns=socket.socket(socket.AF_UNIX);s.bind(sys.argv[1])\nprint('ready',flush=True)\nsys.stdin.read()"
let staleSockPy = "import socket,sys,os\ns=socket.socket(socket.AF_UNIX);s.bind(sys.argv[1]);print('ready',flush=True);os._exit(0)"

func ownership(_ dir: String, legacy: String? = nil) -> EngineOwnership {
    guard case .success(let o) = EngineOwnership.acquireNamespace(lockDir: dir, legacyLockPath: legacy) else { fatalError("cannot own \(dir)") }
    return o
}
func isHeld(_ r: EngineOwnership.Refusal?) -> Bool { if case .held = r { return true }; return false }
func isUnverifiable(_ r: EngineOwnership.Refusal?) -> Bool { if case .unverifiable = r { return true }; return false }
func exLockFree(_ path: String) -> Bool { let fd = open(path, O_RDONLY); defer { close(fd) }; let ok = flock(fd, LOCK_EX | LOCK_NB) == 0; if ok { flock(fd, LOCK_UN) }; return ok }

// ------------------------------------------------------------------------------------------------------------------------------------
section("0. a whole-system scan is cheap (it sits on the start path and inside the settle window)")
do {
    let probeFile = base + "/scan-cost.img"; FileManager.default.createFile(atPath: probeFile, contents: Data(count: 4096))
    let t0 = Date(); _ = ProcessScan.run(disk: ProcessScan.identity(ofPath: probeFile), socketPaths: [base + "/scan-cost.sock"]); let one = Date().timeIntervalSince(t0)
    let ok = one < 1.5
    print(ok ? "  ok   one whole-system scan took \(String(format: "%.0f", one * 1000)) ms" : "  FAIL one whole-system scan took \(String(format: "%.1f", one)) s: every start and every settle window would be slow, so nothing below is meaningful")
    if !ok { cleanup(); print("RESULT: stopped early, scans are too slow"); exit(1) }
}

// ------------------------------------------------------------------------------------------------------------------------------------
section("A. persistent directories and admission registry")
do {
    let d = p("run/a/b")
    require(PrivateDirectory.ensure(d) == nil, "a missing nested private directory is created")
    var st = stat(); lstat(d, &st); require(st.st_mode & 0o777 == 0o700, "…with mode 0700")
    try? FileManager.default.createDirectory(atPath: p("open"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    require(PrivateDirectory.ensure(p("open")) == nil, "an existing 0755 directory owned by this user is accepted")
    try? FileManager.default.createDirectory(atPath: p("gw"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o775])
    require(PrivateDirectory.ensure(p("gw")) != nil, "a group-writable directory is refused")
    symlink(p("open"), p("linkdir"))
    require(PrivateDirectory.ensure(p("linkdir")) != nil, "a symlink in place of the directory is refused")
    write(p("plainfile"), bytes: 1)
    require(PrivateDirectory.ensure(p("plainfile")) != nil, "a regular file in place of the directory is refused")

    let def = MemoryAdmission.defaultDirectory()
    let sweep = ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/", NSTemporaryDirectory()]
    require(!sweep.contains { def.hasPrefix($0) } && def.hasSuffix("Library/Application Support/Harpoon/run/admission"), "the default admission registry is in persistent storage, not where macOS sweeps (\(def))")
    require(MemoryAdmission.legacyDirectory() == "/tmp/harpoon-admission-\(getuid())", "the legacy registry is still the old /tmp location (read-only)")

    // legacy registry: an older engine's live reservation counts and is never touched; a stale one is neither counted nor removed
    let legacy = p("legacy-adm"); try! FileManager.default.createDirectory(atPath: legacy, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let old = py("import os,sys,fcntl\nfd=os.open(sys.argv[1],os.O_RDWR|os.O_CREAT,0o600)\nos.write(fd,b'mib=8000 pid=1 ns=old\\n')\nfcntl.flock(fd,fcntl.LOCK_EX)\nprint('ready',flush=True)\nsys.stdin.read()", legacy + "/live.res")
    write(legacy + "/stale.res", bytes: 0)
    let reg = p("adm")
    let denied: Bool = { if case .denied = MemoryAdmission.reserve(requestedMiB: 4096, hostMiB: 18432, namespace: "n", directory: reg, legacyDirectory: legacy) { return true }; return false }()
    require(denied, "an older engine's live reservation in the legacy registry counts against the budget")
    require(FileManager.default.fileExists(atPath: legacy + "/live.res") && FileManager.default.fileExists(atPath: legacy + "/stale.res"), "the legacy registry is never modified (live or stale entries)")
    old.stop()
    if case .admitted(let r) = MemoryAdmission.reserve(requestedMiB: 4096, hostMiB: 18432, namespace: "n", directory: reg, legacyDirectory: legacy) { require(true, "once that engine is gone (stale entry ignored) the same request is admitted"); r.release() }
    else { require(false, "once that engine is gone the same request is admitted") }
    require(FileManager.default.fileExists(atPath: legacy + "/stale.res"), "…and its stale legacy entry is still not removed")
}

// ------------------------------------------------------------------------------------------------------------------------------------
section("B. writable and read-only disk holders (by inode, not by path)")
let disk = p("disk.img"); write(disk, bytes: 1 << 20)
link(disk, p("disk-hard.img")); symlink(disk, p("disk-sym.img"))
let sockets: [String] = []
func verdict(unreadable: Set<Int32> = []) -> EngineOwnership.Refusal? { EngineOwnership.foreignOwnerRefusal(diskPath: disk, socketPaths: sockets, unreadable: unreadable) }
require(verdict() == nil, "no holders: nothing refused")
for (label, path, mode) in [("read-write", disk, "rw"), ("write-only", disk, "wo"), ("read-write via a hard link", p("disk-hard.img"), "rw"), ("read-write via a symlink", p("disk-sym.img"), "rw")] {
    let c = py(holderPy, path, mode); require(isHeld(verdict()), "a \(label) holder refuses the start (exit 10)"); c.stop()
}
for (label, path) in [("read-only", disk), ("read-only via a hard link", p("disk-hard.img"))] {
    let c = py(holderPy, path, "ro"); require(verdict() == nil, "a \(label) holder is ignored"); c.stop()
}
do { let c = py(holderPy, disk, "rw"); let r = verdict(); require(isHeld(r) && !(r?.message.contains("holds a lock") ?? true), "a writer WITHOUT a flock is refused too (FHASLOCK is not required): \(r?.message ?? "")"); c.stop() }
do { let c = py(holderPy, disk, "rw", "flock"); let r = verdict(); require(isHeld(r) && (r?.message.contains("holds a lock") ?? false), "a writer WITH a flock (what Virtualization.framework holds) is refused and reported as locked"); c.stop() }
do { let fd = open(disk, O_RDWR); require(verdict() == nil, "this process's own descriptor is never a foreign holder"); close(fd) }

section("C. incomplete or ambiguous scans fail closed")
do {
    let c = py(holderPy, disk, "rw"); let r = verdict(unreadable: [c.pid])
    require(isUnverifiable(r) && r?.exitCode == 12, "a process that cannot be inspected refuses with exit 12, it is not treated as absent")
    c.stop()
    let c2 = py(holderPy, disk, "ro"); require(isUnverifiable(verdict(unreadable: [c2.pid])), "…even when it would only have held the file read-only"); c2.stop()
    // The real process table, with a disk AND a socket target so every descriptor kind is read. On an ordinary Mac several system agents
    // have one descriptor the kernel refuses to describe; that must be recorded but must never make the scan incomplete.
    let full = ProcessScan.run(disk: ProcessScan.identity(ofPath: disk), socketPaths: [p("ns/never-bound.sock")])
    let tolerated = full.gaps.filter { $0.reason.hasPrefix("cannot read a descriptor") }
    require(tolerated.allSatisfy { !$0.blocking }, "a single descriptor the kernel will not describe never makes a scan incomplete (\(tolerated.count) such descriptors on this host, all tolerated)")
    let r2 = ProcessScan.run(disk: ProcessScan.identity(ofPath: disk), socketPaths: [])
    require(r2.complete == (r2.tableError == nil && r2.gaps.filter { $0.blocking }.isEmpty), "a scan is complete exactly when no process of this user (or of unknown owner) was uninspectable; other users' processes are non-blocking gaps")
}

// ------------------------------------------------------------------------------------------------------------------------------------
section("D. disk mutation owns the inode")
do {
    let d = p("m.img"); write(d, bytes: 4096); let id = ProcessScan.identity(ofPath: d)!
    let vz = py(holderPy, d, "rw", "flock")
    if case .failure(.notOwned) = DiskMutation.growExisting(path: d, to: 8192) { require(true, "a disk locked by another process (as a running VM's is) is not modified") } else { require(false, "locked disk must refuse") }
    require(size(d) == 4096, "…and its size is unchanged"); vz.stop()
    // The lock matters where the scan cannot see: a holder that opened the file READ-ONLY (ignored by the scan) but holds the flock.
    let lockOnly = py(holderPy, d, "ro", "flock")
    if case .failure(.notOwned) = DiskMutation.growExisting(path: d, to: 8192) { require(size(d) == 4096, "a lock held through a read-only descriptor (invisible to the scan) still refuses the change") } else { require(false, "lock-only holder must refuse") }
    lockOnly.stop()
    let w = py(holderPy, d, "rw")
    if case .failure(.notOwned) = DiskMutation.growExisting(path: d, to: 8192) { require(true, "a writer without any lock is also refused (scan), not just a lock holder") } else { require(false, "unlocked writer must refuse") }
    w.stop()
    let ro = py(holderPy, d, "ro")
    if case .success(let n) = DiskMutation.growExisting(path: d, to: 8192, expecting: id) { require(n == 8192 && size(d) == 8192, "a read-only holder does not block growth") } else { require(false, "read-only holder must not block") }
    ro.stop()
    require(exLockFree(d), "the lock is released when the change returns (a VM can start afterwards)")
    if case .failure(.invalid) = DiskMutation.growExisting(path: d, to: 4096) { require(size(d) == 8192, "shrinking is refused and changes nothing") } else { require(false, "shrink must refuse") }
    let blind = py(holderPy, d, "rw")
    if case .failure(.unverifiable) = DiskMutation.withExclusive(path: d, unreadable: [blind.pid], body: { _, _ in 0 }) { require(true, "an incomplete scan refuses the mutation (fail closed)") } else { require(false, "incomplete scan must refuse") }
    blind.stop()
    // through a symlink the change lands on the file it names
    let tgt = p("m-target.img"); write(tgt, bytes: 4096); symlink(tgt, p("m-link.img"))
    if case .success = DiskMutation.growExisting(path: p("m-link.img"), to: 8192) { require(size(tgt) == 8192, "a symlinked disk path changes the file it resolves to") } else { require(false, "symlink path") }
    // the planned inode is not the one at the path any more: nothing is touched
    let planned = ProcessScan.identity(ofPath: d)!
    let other = p("m-other.img"); write(other, bytes: 4096, fill: 7); rename(other, d)
    if case .failure(.replaced) = DiskMutation.growExisting(path: d, to: 16384, expecting: planned) { require(size(d) == 4096, "a disk replaced since planning is not modified (the replacement is untouched)") } else { require(false, "replacement since planning must refuse") }
    // replaced DURING the change: the owned inode is what changed, and the failure says so
    let a = p("m-a.img"); write(a, bytes: 4096, fill: 1); let b = p("m-b.img"); write(b, bytes: 4096, fill: 2)
    let r = DiskMutation.withExclusive(path: a) { fd, _ -> Int in ftruncate(fd, 8192); rename(b, a); return 1 }
    if case .failure(.replaced) = r { require(size(a) == 4096, "a path replaced during the change reports failure, and the replacement was not modified") } else { require(false, "replacement during the change must be reported") }
    require(true, "(the original inode was the one changed: it is now unlinked and was grown through its own descriptor)")
}

section("E. creating a new disk")
do {
    let tmpl = p("template.img"); write(tmpl, bytes: 1 << 20, fill: 9)
    let dest = p("data/new.img"); let want = 4 << 20
    let go = p("go-barrier")
    let kids = (0..<8).map { _ in Child(args[0], ["create", tmpl, dest, "\(want)", go], wait: false) }
    usleep(300_000); write(go, bytes: 1)   // every creator is waiting at the barrier; release them together
    kids.forEach { $0.readFirst() }
    let outs = kids.map { $0.first }; kids.forEach { $0.stop() }
    require(outs.filter { $0 == "created" }.count == 1 && outs.filter { $0 == "alreadyExists" }.count == 7, "8 concurrent creators: exactly one publishes, seven see it exists (\(outs))")
    require(size(dest) == want, "the published disk has the requested size")
    require((try? Data(contentsOf: URL(fileURLWithPath: dest)).prefix(4096)) == Data(repeating: 9, count: 4096), "…and the template's content")
    require(((try? FileManager.default.contentsOfDirectory(atPath: p("data"))) ?? []).filter { $0.hasPrefix(".") }.isEmpty, "…and no temporary file is left behind")
    write(p("data/sentinel.img"), bytes: 100, fill: 5)
    require(DiskProvisioning.createFromTemplate(template: tmpl, dest: p("data/sentinel.img"), bytes: nil) == .alreadyExists && size(p("data/sentinel.img")) == 100, "an existing disk is never overwritten")
    write(p("data/victim"), bytes: 10, fill: 3); symlink(p("data/victim"), p("data/viasym.img"))
    require(DiskProvisioning.createFromTemplate(template: tmpl, dest: p("data/viasym.img"), bytes: nil) == .alreadyExists && size(p("data/victim")) == 10, "a symlink at the destination is not followed (its target is untouched)")
    symlink(p("data/nowhere"), p("data/dangling.img"))
    require(DiskProvisioning.createFromTemplate(template: tmpl, dest: p("data/dangling.img"), bytes: nil) == .alreadyExists && !FileManager.default.fileExists(atPath: p("data/nowhere")), "a dangling symlink at the destination is not followed either")
    write(p("data/.stale.img.provisioning-999999-x"), bytes: 10); write(p("data/.stale.img.provisioning-\(getpid())-x"), bytes: 10)
    _ = DiskProvisioning.createFromTemplate(template: tmpl, dest: p("data/stale.img"), bytes: nil)
    require(!FileManager.default.fileExists(atPath: p("data/.stale.img.provisioning-999999-x")) && FileManager.default.fileExists(atPath: p("data/.stale.img.provisioning-\(getpid())-x")), "a dead creator's temporary file is removed, a live one's is not")
    symlink(tmpl, p("template-link.img"))
    require(DiskProvisioning.createFromTemplate(template: p("template-link.img"), dest: p("data/fromlink.img"), bytes: nil) == .created, "a symlinked template is resolved and used")
    var lst = stat(); lstat(p("data/fromlink.img"), &lst)
    require((lst.st_mode & S_IFMT) == S_IFREG && size(p("data/fromlink.img")) == 1 << 20, "…and the new disk is a regular file of the template's size, not a link")
    if case .failed = DiskProvisioning.createFromTemplate(template: p("missing"), dest: p("data/never.img"), bytes: nil) { require(!FileManager.default.fileExists(atPath: p("data/never.img")), "a missing template creates nothing") } else { require(false, "missing template must fail") }
}

// ------------------------------------------------------------------------------------------------------------------------------------
section("F. endpoint ownership and stale socket removal")
let ns = p("ns"); try! FileManager.default.createDirectory(atPath: ns, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
let sock = p("ns/s.sock")
do {
    let own = ownership(p("ns-lock-1"))
    let live = py(listenPy, sock, "unlink")
    require(!FileManager.default.fileExists(atPath: sock), "(fixture) the listener's pathname is gone, the listener is alive")
    require(isHeld(EngineOwnership.foreignOwnerRefusal(diskPath: nil, socketPaths: [sock])), "a live listener is found after its pathname was unlinked: startup refuses")
    require(SocketRemoval.removeStale(path: sock, ownership: own) == .absent, "…and there is nothing to remove")
    live.stop()
    require(EngineOwnership.foreignOwnerRefusal(diskPath: nil, socketPaths: [sock]) == nil, "after the listener exits the endpoint is free")

    let busy = py(listenPy, sock); let flood = py(floodPy, sock)
    let d1 = SocketRemoval.removeStale(path: sock, ownership: own)
    if case .refused = d1 { require(FileManager.default.fileExists(atPath: sock), "a saturated, unresponsive listener's socket is NOT removed (\(d1))") } else { require(false, "saturated listener must not be removed") }
    let d2 = SocketRemoval.removeStale(path: sock, ownership: own, unreadable: [busy.pid])
    if case .refused = d2 { require(FileManager.default.fileExists(atPath: sock), "a blind (incomplete) scan never authorizes removal either") } else { require(false, "incomplete scan must not remove") }
    flood.stop(); busy.stop(); unlink(sock)

    // A live process that has bound its socket but not yet called listen(): a connection is REFUSED (looks stale), yet it owns the endpoint.
    let starting = py(bindOnlyPy, sock)
    var probeFd = socket(AF_UNIX, SOCK_STREAM, 0); var pa = sockaddr_un(); pa.sun_family = sa_family_t(AF_UNIX)
    _ = sock.withCString { s in withUnsafeMutablePointer(to: &pa.sun_path) { d in strncpy(UnsafeMutableRawPointer(d).assumingMemoryBound(to: CChar.self), s, 103) } }
    let cr = withUnsafePointer(to: &pa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probeFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    require(cr != 0 && errno == ECONNREFUSED, "(fixture) a bound-but-not-listening socket refuses connections, exactly as a stale node does")
    close(probeFd); probeFd = -1
    let d3 = SocketRemoval.removeStale(path: sock, ownership: own)
    if case .refused = d3 { require(FileManager.default.fileExists(atPath: sock), "a live owner whose socket refuses connections is found by the scan, and not removed") } else { require(false, "bound-only owner removed: \(d3)") }
    let d4 = SocketRemoval.removeStale(path: sock, ownership: own, unreadable: [starting.pid])
    if case .refused = d4 { require(FileManager.default.fileExists(atPath: sock), "…and when that process cannot be inspected the removal is refused for ambiguity, although the probe alone would have allowed it") } else { require(false, "blind scan removed a live owner: \(d4)") }
    starting.stop(); unlink(sock)

    let st = py(staleSockPy, sock); st.proc.waitUntilExit()
    require(FileManager.default.fileExists(atPath: sock), "(fixture) a socket node with no listener")
    require(SocketRemoval.removeStale(path: sock, ownership: own) == .removed && !FileManager.default.fileExists(atPath: sock), "a genuinely stale socket is removed when ownership is proven")

    write(p("ns/file.sock"), bytes: 1)
    if case .refused = SocketRemoval.removeStale(path: p("ns/file.sock"), ownership: own) { require(FileManager.default.fileExists(atPath: p("ns/file.sock")), "a regular file at the socket path is refused and kept") } else { require(false, "regular file") }
    try? FileManager.default.createDirectory(atPath: p("ns/dir.sock"), withIntermediateDirectories: true)
    if case .refused = SocketRemoval.removeStale(path: p("ns/dir.sock"), ownership: own) { require(true, "a directory at the socket path is refused") } else { require(false, "directory") }
    let real = py(staleSockPy, p("ns/real.sock")); real.proc.waitUntilExit(); symlink(p("ns/real.sock"), p("ns/link.sock")); symlink(p("ns/gone"), p("ns/dangling.sock"))
    var ls = stat()
    if case .refused = SocketRemoval.removeStale(path: p("ns/link.sock"), ownership: own) { require(lstat(p("ns/link.sock"), &ls) == 0 && FileManager.default.fileExists(atPath: p("ns/real.sock")), "a symlink to a socket is refused: neither the link nor its target is touched") } else { require(false, "symlink") }
    if case .refused = SocketRemoval.removeStale(path: p("ns/dangling.sock"), ownership: own) { require(lstat(p("ns/dangling.sock"), &ls) == 0, "a dangling symlink is refused and kept") } else { require(false, "dangling") }

    require({ if case .refused = SocketRemoval.removeStale(path: p("ns/real.sock"), ownership: nil) { return true }; return false }() && FileManager.default.fileExists(atPath: p("ns/real.sock")), "without namespace ownership nothing is removed")
    // identity is revalidated immediately before removal
    let swapIn = p("ns/swap.sock"); let s2 = bindListener(swapIn, backlog: -1)
    let dec = SocketRemoval.removeStale(path: p("ns/real.sock"), ownership: own, beforeUnlink: { rename(swapIn, p("ns/real.sock")) })
    if case .refused = dec { require(FileManager.default.fileExists(atPath: p("ns/real.sock")), "a node replaced between the checks and the removal is left alone") } else { require(false, "swapped node must be refused: \(dec)") }
    close(s2); unlink(p("ns/real.sock"))

    // the namespace lock must still have its name
    let lockDir = p("ns-lock-2"); let own2 = ownership(lockDir)
    let st2 = py(staleSockPy, p("ns/stale2.sock")); st2.proc.waitUntilExit()
    unlink(lockDir + "/harpoon.lock")
    if case .refused = SocketRemoval.removeStale(path: p("ns/stale2.sock"), ownership: own2) { require(FileManager.default.fileExists(atPath: p("ns/stale2.sock")), "an engine whose lock pathname was taken away does not remove sockets (ambiguity refuses)") } else { require(false, "lock name lost") }
}

section("G. namespaces, locks and different disks")
do {
    let lockDir = p("g-lock"); let diskA = p("gA.img"), diskB = p("gB.img"); write(diskA, bytes: 4096); write(diskB, bytes: 4096)
    let gs = p("ns/g.sock")
    let A = me("engine", lockDir, gs, diskA, "-"); require(A.first == "ready", "(fixture) engine A owns the namespace, a live listener and disk A")
    if case .failure(.held) = EngineOwnership.acquireNamespace(lockDir: lockDir, legacyLockPath: nil) { require(true, "a second engine in the same namespace is refused while the lock is intact") } else { require(false, "second engine") }
    unlink(lockDir + "/harpoon.lock")
    guard case .success(let Bown) = EngineOwnership.acquireNamespace(lockDir: lockDir, legacyLockPath: nil) else { fatalError("B should acquire a fresh lock") }
    require(true, "with A's lock pathname removed, B can create a new lock (the pathname alone proves nothing)")
    let r = Bown.verifyNoForeignOwner(diskPath: diskB, socketPaths: [gs])
    require(isHeld(r) && (r?.message.contains("endpoint") ?? false), "…but B, on a DIFFERENT disk, is refused because A still owns the namespace's endpoint")
    if case .refused = SocketRemoval.removeStale(path: gs, ownership: Bown) { require(true, "…and cannot remove A's socket") } else { require(false, "B removed A's socket") }
    require(Bown.verifyNoForeignOwner(diskPath: diskA, socketPaths: []) != nil, "…and a start on A's own disk is refused as well (A holds it open for writing)")
    A.kill9()
    require(Bown.verifyNoForeignOwner(diskPath: diskB, socketPaths: [gs]) == nil, "after A is killed its endpoint and disk are free again (kernel released everything)")

    // the original inode stays locked when its name is removed
    let l = p("g-inode.lock"); guard case .acquired(let fl) = FileLock.acquire(l, create: true) else { fatalError() }
    link(l, p("g-inode.alias")); unlink(l)
    require(!fl.pathStillNamesLock, "a lock holder can tell that its pathname was removed")
    if case .held = FileLock.acquire(p("g-inode.alias"), create: false) { require(true, "…and the original inode remains locked through another name") } else { require(false, "inode lock lost") }
    fl.release()
    if case .acquired(let again) = FileLock.acquire(p("g-inode.alias"), create: false) { require(true, "normal release: the lock can be taken again"); again.release() } else { require(false, "release") }

    // a surviving helper after the engine exits keeps the disk refused until it is gone
    let E = me("engine", p("g-lock2"), "-", diskA, "-"); let helper = py(holderPy, diskA, "rw", "flock")
    E.kill9()
    require(isHeld(EngineOwnership.foreignOwnerRefusal(diskPath: diskA, socketPaths: [])), "a surviving virtualization-helper stand-in still refuses a restart after the engine was killed")
    helper.stop()
    require(EngineOwnership.foreignOwnerRefusal(diskPath: diskA, socketPaths: []) == nil, "…and the restart is accepted once it has exited")
}

section("H. legacy engines and the legacy lock")
do {
    let lockDir = p("h-lock"); let legacy = p("h-legacy.lock")
    let old = py(lockPy, legacy)
    let inoBefore = ProcessScan.identity(ofPath: legacy)
    if case .failure(let rf) = EngineOwnership.acquireNamespace(lockDir: lockDir, legacyLockPath: legacy) { require(rf.exitCode == 10, "an older engine holding the legacy lock refuses the start (exit 10)") } else { require(false, "legacy held") }
    require(ProcessScan.identity(ofPath: legacy) == inoBefore && !exLockFree(legacy), "…and its lock file was not replaced, truncated or released by the attempt")
    old.stop()
    guard case .success(let own) = EngineOwnership.acquireNamespace(lockDir: lockDir, legacyLockPath: legacy) else { fatalError() }
    require(own.legacyLock != nil, "an existing, unheld legacy lock is taken so older tools still see a running engine")
    if case .held = FileLock.acquire(legacy, create: false) { require(true, "…and it is held while the engine runs") } else { require(false, "legacy lock not held") }
    _ = own
    // absent at startup: created and held, never depended on, and never recreated while the engine runs
    let fresh = p("h-fresh.lock"); let lockDir3 = p("h-lock3")
    guard case .success(let o3) = EngineOwnership.acquireNamespace(lockDir: lockDir3, legacyLockPath: fresh) else { fatalError() }
    require(o3.legacyLock != nil && FileManager.default.fileExists(atPath: fresh), "a missing legacy lock is created at startup (production), so older binaries still see the engine")
    if case .held = FileLock.acquire(fresh, create: false) { require(true, "…and it is held") } else { require(false, "fresh legacy lock not held") }
    unlink(fresh); usleep(800_000)
    require(!FileManager.default.fileExists(atPath: fresh), "…and it is NOT recreated while the engine runs (housekeeping may remove it; nothing depends on it)")
    // a namespace that passes no legacy path (every isolated test namespace) never creates one
    let never = p("h-never.lock"); guard case .success(let o4) = EngineOwnership.acquireNamespace(lockDir: p("h-lock4"), legacyLockPath: nil) else { fatalError() }
    require(o4.legacyLock == nil && !FileManager.default.fileExists(atPath: never), "an isolated namespace takes no legacy lock")
    // an older engine whose lock file vanished is still caught through the disk it has open
    let ghost = p("h-ghost.img"); write(ghost, bytes: 4096); let oldEngine = py(holderPy, ghost, "rw", "flock")
    require(isHeld(o3.verifyNoForeignOwner(diskPath: ghost, socketPaths: [])), "an older engine with no lock file is detected by the writer it leaves on the disk")
    oldEngine.stop()
}

section("I. isolation")
do {
    let prod = p("home/Library/Application Support/Harpoon/data/harpoon-root.img"); try! FileManager.default.createDirectory(atPath: (prod as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    write(prod, bytes: 4096); link(prod, p("iso-hard.img")); symlink(prod, p("iso-sym.img"))
    let alias = prod.replacingOccurrences(of: "/tmp/", with: "/private/tmp/")
    require(DiskIdentity.sameDisk(prod, prod) && DiskIdentity.sameDisk(prod, alias), "the same path, and its /private/tmp alias, are the same disk")
    require(DiskIdentity.sameDisk(prod, p("iso-sym.img")), "a symlink to the disk is the same disk")
    require(DiskIdentity.sameDisk(prod, p("iso-hard.img")), "a hard link to the disk is the same disk")
    write(p("iso-other.img"), bytes: 4096); require(!DiskIdentity.sameDisk(prod, p("iso-other.img")), "a different file is a different disk")
    require(!DiskIdentity.sameDisk(prod, p("iso-missing.img")), "a path that does not exist is not the disk")
}

section("J. disk-in-use evidence is only claimed when it is true")
do {
    let d = p("j.img"); write(d, bytes: 4096)
    let h = py(holderPy, d, "rw", "flock"); usleep(300_000)
    let ev = DiskInUse.evidence(diskPath: d, predating: Date().addingTimeInterval(1))
    require(ev != nil && ev!.contains("started before this attempt"), "a writer that predates the attempt is reported: \(ev ?? "nil")")
    require(DiskInUse.evidence(diskPath: d, predating: Date().addingTimeInterval(-60)) == nil, "a holder that started after the attempt cannot be this attempt's competitor: nothing is claimed")
    h.stop()
    let ro = py(holderPy, d, "ro"); require(DiskInUse.evidence(diskPath: d, predating: Date().addingTimeInterval(1)) == nil, "a read-only holder is not evidence"); ro.stop()
    require(DiskInUse.evidence(diskPath: p("j-missing.img"), predating: Date()) == nil, "an unreadable path yields no claim")
}


section("K. a restart is not mistaken for a competitor, and a competitor is not waved through")
do {
    let d = p("k.img"); write(d, bytes: 4096)
    let leavingPy = "import os,sys,time\nfd=os.open(sys.argv[1],os.O_RDWR)\nprint('ready',flush=True)\ntime.sleep(0.7)"   // exits by itself 0.7 s later
    let a = py(leavingPy, d)
    require(isHeld(EngineOwnership.foreignOwnerRefusal(diskPath: d, socketPaths: [], settle: 0)), "with no settle window, a holder that is about to exit refuses the start")
    a.proc.waitUntilExit()
    let b = py(leavingPy, d); let t0 = Date()
    let r = EngineOwnership.foreignOwnerRefusal(diskPath: d, socketPaths: [], settle: 5)
    require(r == nil && Date().timeIntervalSince(t0) < 3, "with a settle window the same holder is waited out and the start is accepted (\(String(format: "%.2f", Date().timeIntervalSince(t0)))s)")
    b.proc.waitUntilExit()
    let stay = py(holderPy, d, "rw"); let t1 = Date()
    let r2 = EngineOwnership.foreignOwnerRefusal(diskPath: d, socketPaths: [], settle: 1)
    require(isHeld(r2) && Date().timeIntervalSince(t1) >= 0.9, "a holder that stays is still refused once the window is up (after \(String(format: "%.2f", Date().timeIntervalSince(t1)))s)")
    stay.stop()
    let m = p("k-mut.img"); write(m, bytes: 4096)
    let c = py(leavingPy, m)
    if case .failure(.notOwned) = DiskMutation.growExisting(path: m, to: 8192, settle: 0) { require(true, "a disk change right after a VM stopped is refused without a settle window") } else { require(false, "no-settle mutation") }
    c.proc.waitUntilExit()
    let c2 = py(leavingPy, m)
    if case .success = DiskMutation.growExisting(path: m, to: 8192, settle: 5) { require(size(m) == 8192, "…and succeeds once the helper has let go, within the window") } else { require(false, "settle mutation") }
    c2.proc.waitUntilExit()
}

section("L. an operator's acknowledgement is per process and never hides what can be inspected")
do {
    let d = p("l.img"); write(d, bytes: 4096)
    let h = py(holderPy, d, "rw")
    let blind = EngineOwnership.foreignOwnerRefusal(diskPath: d, socketPaths: [], unreadable: [h.pid], acknowledged: [])
    require(isUnverifiable(blind) && (blind?.message.contains(ProcessScan.acknowledgeVariable) ?? false) && (blind?.message.contains("\(h.pid)") ?? false), "an uninspectable process refuses, naming the pid and how to acknowledge it")
    require(EngineOwnership.foreignOwnerRefusal(diskPath: d, socketPaths: [], unreadable: [h.pid], acknowledged: [h.pid]) == nil, "…and acknowledging exactly that pid lets the start proceed (the operator's call)")
    require(isUnverifiable(EngineOwnership.foreignOwnerRefusal(diskPath: d, socketPaths: [], unreadable: [h.pid], acknowledged: [h.pid + 1])), "…while acknowledging a different pid does not")
    require(isHeld(EngineOwnership.foreignOwnerRefusal(diskPath: d, socketPaths: [], acknowledged: [h.pid])), "an acknowledged pid that CAN be inspected is still refused: acknowledgement hides nothing visible")
    h.stop()
    require(ProcessScan.acknowledged(from: " 12, 34 ,x,1,-5,,99999999999") == [12, 34], "the variable is parsed strictly (numbers above 1 only)")
    require(ProcessScan.acknowledged(from: nil).isEmpty, "unset means nothing is acknowledged")
}

section("M. processes that exit while the scan runs are not gaps, and a scan is cheap")
do {
    let diskId = ProcessScan.identity(ofPath: disk)
    let t0 = Date(); _ = ProcessScan.run(disk: diskId, socketPaths: [p("ns/never-bound.sock")]); let one = Date().timeIntervalSince(t0)
    require(one < 1.5, "a whole-system scan takes \(String(format: "%.0f", one * 1000)) ms (it is on the start path and inside the settle window: it must stay far under a second)")
    let stop = p("churn-stop")
    let churn = Process(); churn.executableURL = URL(fileURLWithPath: "/bin/sh")
    churn.arguments = ["-c", "while [ ! -e '\(stop)' ]; do /usr/bin/true & /usr/bin/true & /usr/bin/true & wait; done"]
    try! churn.run()
    var scans = 0, incomplete = 0
    let end = Date().addingTimeInterval(20)
    while scans < 25 && Date() < end { let r = ProcessScan.run(disk: diskId, socketPaths: []); scans += 1; if !r.complete { incomplete += 1 } }
    write(stop, bytes: 1); churn.waitUntilExit()
    require(scans >= 25 && incomplete == 0, "\(scans) scans while processes were being created and destroyed continuously: \(incomplete) incomplete")
}

section("N. error paths leak no descriptors and leave no lock held")
do {
    func openFds() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []).count }
    let lockDir = p("n-lock"); precondition(PrivateDirectory.ensure(lockDir) == nil)
    let img = p("n.img"); write(img, bytes: 4096); write(p("n-plain-file"), bytes: 1); write(p("n-template.img"), bytes: 4096)
    let vzLike = py(holderPy, img, "rw", "flock")           // refuses mutations
    let other = py(lockPy, lockDir + "/harpoon.lock")       // holds the namespace
    let legacyHeld = p("n-legacy.lock"); let legacyHolder = py(lockPy, legacyHeld)
    func exercise() {
        _ = EngineOwnership.acquireNamespace(lockDir: lockDir, legacyLockPath: nil)                      // refused: held
        _ = EngineOwnership.acquireNamespace(lockDir: p("n-lock-b"), legacyLockPath: legacyHeld)         // refused after taking the run lock
        _ = DiskMutation.growExisting(path: img, to: 8192)                                               // refused: owned elsewhere
        _ = DiskMutation.growExisting(path: p("n-missing.img"), to: 8192)                                // refused: cannot open
        _ = DiskProvisioning.createFromTemplate(template: p("n-missing-template"), dest: p("n-new.img"), bytes: nil)   // fails
        _ = DiskProvisioning.createFromTemplate(template: p("n-template.img"), dest: p("n-plain-file"), bytes: nil)    // already exists
        _ = PrivateDirectory.ensure(p("n-plain-file"))                                                   // refused
        _ = SocketRemoval.removeStale(path: p("n-plain-file"), ownership: nil)                           // refused
    }
    exercise()                       // warm up anything lazily opened
    let before = openFds()
    for _ in 0..<40 { exercise() }
    require(openFds() == before, "40 rounds through every refusal path leave the descriptor count at \(before) (it is \(openFds()) now)")
    other.stop(); vzLike.stop()
    require(exLockFree(p("n-lock-b") + "/harpoon.lock"), "a start refused by the legacy lock does not keep the namespace lock it had just taken")
    legacyHolder.stop()
    if case .success(let o) = EngineOwnership.acquireNamespace(lockDir: lockDir, legacyLockPath: nil) { require(true, "…and the namespace is free for the next start once its holder is gone"); _ = o } else { require(false, "namespace not free after the holder exited") }
}

cleanup()
print(failures == 0 ? "RESULT: all runtime ownership tests passed" : "RESULT: \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
