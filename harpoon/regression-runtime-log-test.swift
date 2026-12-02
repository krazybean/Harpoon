import Foundation

// Behavioural tests for bounded runtime logging (UC-003): RuntimeLog.swift compiled with this file and nothing else. Disposable files only,
// each under its own temporary directory; no runtime, no VM, no production path. Modes (used by regression-runtime-log.sh):
//   (no argument)                 run the tests
//   writer <dir> <max> <keep>     write log lines forever through EngineLog (killed by the test, to prove abnormal termination is safe)
//   mkfixture <file> <bytes>      a sparse log of that size: a head, a hole, a tail (never allocates the size)
//   probe-bounded <file>          what the diagnostics now read, then exit (the script measures the peak RSS)
//   probe-legacy <file>           what they read before: the whole file into a String
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments

func fixtureText(_ marker: String, count: Int) -> String {
    (0..<count).map { "[2026-12-01T00:00:00Z] \(marker) line \($0)\n" }.joined()
}

if args.count >= 3, args[1] == "mkfixture" {
    let path = args[2], size = Int(args[3]) ?? 0
    let head = Array(fixtureText("HARPOON_RUNNING boot", count: 200).utf8)
    let tail = Array(fixtureText("HARPOON_PORT_SYNC_RESULT recent", count: 200).utf8)
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    precondition(fd >= 0, "cannot create fixture")
    _ = head.withUnsafeBytes { write(fd, $0.baseAddress!, head.count) }
    if size > head.count + tail.count {
        _ = ftruncate(fd, off_t(size - tail.count))                       // the hole: no bytes are written or held
        lseek(fd, off_t(size - tail.count), SEEK_SET)
        _ = tail.withUnsafeBytes { write(fd, $0.baseAddress!, tail.count) }
    }
    close(fd)
    exit(0)
}
if args.count >= 3, args[1] == "probe-bounded" {
    let p = args[2]
    let w = BoundedLog.window(path: p) ?? ""
    let t = BoundedLog.tail(path: p, maxBytes: 256 * 1024) ?? ""
    print("bounded window=\(w.utf8.count) tail=\(t.utf8.count) running=\(w.contains("HARPOON_RUNNING"))")
    exit(0)
}
if args.count >= 3, args[1] == "probe-legacy" {
    let log = (try? String(contentsOfFile: args[2], encoding: .utf8)) ?? ""
    print("legacy bytes=\(log.utf8.count) running=\(log.contains("HARPOON_RUNNING"))")
    exit(0)
}
if args.count >= 5, args[1] == "writer" {
    let dir = args[2], path = dir + "/harpoon.log"
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    dup2(fd, 2); close(fd)
    EngineLog.shared.activate(logPath: path, policy: LogPolicy(maxBytes: Int(args[3])!, keep: Int(args[4])!))
    var i = 0
    while true { EngineLog.shared.write("writer line \(i) " + String(repeating: "x", count: 40)); i += 1 }
}

var failures = 0
func require(_ ok: Bool, _ what: String) { if ok { print("  ok   \(what)") } else { print("  FAIL \(what)"); failures += 1 } }
func section(_ s: String) { print("== \(s)") }

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("hp-log-test.\(getpid())").path
try? fm.createDirectory(atPath: base, withIntermediateDirectories: true)
var dirCount = 0
func freshDir() -> String { dirCount += 1; let d = "\(base)/d\(dirCount)"; try? fm.createDirectory(atPath: d, withIntermediateDirectories: true); return d }
func files(in dir: String) -> [String] { ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted() }
func fileSize(_ p: String) -> Int { BoundedLog.size(of: p) ?? 0 }
func allBytes(in dir: String) -> Int { files(in: dir).reduce(0) { $0 + fileSize(dir + "/" + $1) } }
func lines(_ p: String) -> [String] { ((try? String(contentsOfFile: p, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
func openLog(_ dir: String) -> (path: String, fd: Int32) {
    let path = dir + "/harpoon.log"
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    return (path, fd)
}
/// A fresh EngineLog per test (the shared one is for the engine); the descriptor stands in for stderr.
func engineLog(_ dir: String, max: Int, keep: Int, retry: TimeInterval = 60) -> (EngineLog, String, Int32) {
    let (path, fd) = openLog(dir)
    let log = EngineLog()
    log.retryInterval = retry
    precondition(log.activate(logPath: path, policy: LogPolicy(maxBytes: max, keep: keep), descriptor: fd), "activate")
    return (log, path, fd)
}

section("the policy: defaults, bounds, and values that are not trusted")
do {
    let d = LogPolicy()
    require(d.maxBytes == 16 * 1024 * 1024 && d.keep == 3 && d.retainedBytes == 64 * 1024 * 1024, "defaults: 16 MiB per file, 3 kept, 64 MiB in all")
    require(LogPolicy.fromEnvironment(["HARPOON_LOG_MAX_BYTES": "1048576", "HARPOON_LOG_KEEP": "5"]) == LogPolicy(maxBytes: 1048576, keep: 5), "environment values in range are used")
    for bad in ["0", "-5", "abc", "100", "99999999999", ""] { require(LogPolicy.fromEnvironment(["HARPOON_LOG_MAX_BYTES": bad]).maxBytes == LogPolicy.defaultMaxBytes, "MAX_BYTES '\(bad)' is ignored") }
    for bad in ["0", "10", "x", "-1"] { require(LogPolicy.fromEnvironment(["HARPOON_LOG_KEEP": bad]).keep == LogPolicy.defaultKeep, "KEEP '\(bad)' is ignored") }
    require(LogPolicy(maxBytes: 64 * 1024, keep: 3).checkInterval == 4096 && LogPolicy().checkInterval == 256 * 1024, "the size is looked at often enough to bound the overshoot")
}

section("rotation: a chain of renames, bounded, newest first")
do {
    let dir = freshDir(), log = dir + "/harpoon.log"
    for gen in 1...6 {
        try? "gen\(gen)\n".write(toFile: log, atomically: false, encoding: .utf8)
        require(LogRotation.rotate(path: log, keep: 3) == 0, "rotation \(gen) succeeds")
    }
    require(files(in: dir) == ["harpoon.log.1", "harpoon.log.2", "harpoon.log.3"], "only `keep` historical files remain: \(files(in: dir))")
    require(lines(dir + "/harpoon.log.1") == ["gen6"] && lines(dir + "/harpoon.log.2") == ["gen5"] && lines(dir + "/harpoon.log.3") == ["gen4"], "the newest is .1 and the oldest is dropped")
    require(LogRotation.rotate(path: dir + "/absent.log", keep: 3) == 0, "rotating nothing is not an error")
    let lone = freshDir() + "/harpoon.log"; try? "x\n".write(toFile: lone, atomically: false, encoding: .utf8)
    require(LogRotation.rotate(path: lone, keep: 1) == 0 && fm.fileExists(atPath: lone + ".1") && !fm.fileExists(atPath: lone), "keep=1 keeps exactly one")
}

section("bounded reads cost the same however large the file is")
do {
    let dir = freshDir(), p = dir + "/harpoon.log"
    try? "line one\nline two\nline three\n".write(toFile: p, atomically: false, encoding: .utf8)
    require(BoundedLog.window(path: p) == "line one\nline two\nline three\n", "a small log is returned whole")
    require(BoundedLog.tail(path: p, maxBytes: 12) == "line three\n", "tail starts at a line boundary (the cut-off line is dropped)")
    require(BoundedLog.head(path: p, maxBytes: 12) == "line one\n", "head ends at a line boundary")
    require(BoundedLog.tail(path: dir + "/none", maxBytes: 10) == nil && BoundedLog.window(path: dir + "/none") == nil, "an absent log is nil, not a crash")
    let big = dir + "/big.log"
    let size = 700 * 1024 * 1024   // sparse: written bytes are only the head and tail
    let child = Process(); child.executableURL = URL(fileURLWithPath: args[0]); child.arguments = ["mkfixture", big, String(size)]; try? child.run(); child.waitUntilExit()
    require(fileSize(big) == size, "fixture is \(size) bytes logically")
    var st = stat(); stat(big, &st)
    require(Int(st.st_blocks) * 512 < 4 * 1024 * 1024, "...and sparse on disk (\(Int(st.st_blocks) * 512) bytes allocated)")
    let w = BoundedLog.window(path: big)!
    require(w.utf8.count <= 512 * 1024 + 1 && w.contains("HARPOON_RUNNING boot line 0") && w.contains("recent line 199"), "window of a \(size / 1_048_576) MiB log: both ends, \(w.utf8.count) bytes")
    require((BoundedLog.tail(path: big, maxBytes: 100_000) ?? "").utf8.count <= 100_000, "tail never exceeds its bound")
    let sink = freshDir() + "/out"; let ofd = open(sink, O_WRONLY | O_CREAT, 0o600)
    require(BoundedLog.stream(path: p, to: ofd) && lines(sink) == ["line one", "line two", "line three"], "stream copies a file in fixed chunks")
    close(ofd)
}

section("session markers: fixed names, atomic, and a dead engine's are history")
do {
    let dir = freshDir(), p = dir + "/runtime.markers"
    var m = SessionMarkers(pid: 4242, startedEpoch: 1_700_000_000.5)
    m.seen["HARPOON_RUNNING"] = "2026-12-01T00:00:00Z"
    require(SessionMarkerFile.write(m, to: p) && SessionMarkerFile.read(path: p) == m, "write then read round-trips")
    require(!files(in: dir).contains("runtime.markers.tmp"), "no temporary file is left behind")
    require(SessionMarkers.parse("session 1 2\nSOMETHING_ELSE x\nHARPOON_RUNNING t\n")?.seen.keys.sorted() == ["HARPOON_RUNNING"], "only the fixed names are accepted")
    for junk in ["", "garbage", "session x y", "session 1", "HARPOON_RUNNING t\n"] { require(SessionMarkers.parse(junk) == nil, "junk '\(junk.prefix(12))' is rejected") }
    try? String(repeating: "A", count: 10 * 1024 * 1024).write(toFile: dir + "/huge.markers", atomically: false, encoding: .utf8)
    require(SessionMarkerFile.read(path: dir + "/huge.markers") == nil, "a 10 MiB file in its place is read for 16 KiB and rejected")
    let now = Date(), session = SessionMarkers(pid: 1, startedEpoch: now.timeIntervalSince1970)
    require(session.isCurrent(processAlive: true, processIsHarpoon: true, processStart: now), "an engine that is alive and is the one that wrote them: current")
    require(session.isCurrent(processAlive: true, processIsHarpoon: true, processStart: nil), "...and when its start time cannot be read")
    require(!session.isCurrent(processAlive: false, processIsHarpoon: false, processStart: nil), "a dead engine's markers are history (an old HARPOON_RUNNING, an old SHUTDOWN_INITIATED)")
    require(!session.isCurrent(processAlive: true, processIsHarpoon: false, processStart: now), "a reused pid that is not Harpoon is not it")
    require(!session.isCurrent(processAlive: true, processIsHarpoon: true, processStart: now.addingTimeInterval(3600)), "a Harpoon that started at another time (pid reuse) is not it")
    let log = EngineLog()
    log.beginSession(markersPath: dir + "/session", pid: 77, startedEpoch: 5)
    log.mark("HARPOON_RUNNING"); log.mark("HARPOON_RUNNING"); log.mark("NOT_A_MARKER"); log.mark("HARPOON_MGMT_READY")
    let read = SessionMarkerFile.read(path: dir + "/session")!
    require(read.pid == 77 && read.has("HARPOON_RUNNING") && read.has("HARPOON_MGMT_READY") && !read.has("SHUTDOWN_INITIATED") && read.seen.count == 2, "the engine records each fixed marker once; unknown names are refused")
}

section("EngineLog activates only on the file that really is its log")
do {
    let dir = freshDir()
    let (path, fd) = openLog(dir)
    let other = dir + "/other.log"; try? "x".write(toFile: other, atomically: false, encoding: .utf8)
    let l1 = EngineLog()
    require(!l1.activate(logPath: other, policy: LogPolicy(), descriptor: fd) && !l1.isRotating, "a descriptor that is not that file is left alone (a terminal, the person's own redirect)")
    var pipefd: [Int32] = [0, 0]; pipe(&pipefd)
    require(!EngineLog().activate(logPath: path, policy: LogPolicy(), descriptor: pipefd[1]), "a pipe is not a log file")
    close(pipefd[0]); close(pipefd[1])
    require(!EngineLog().activate(logPath: dir + "/none", policy: LogPolicy(), descriptor: fd), "a log path that does not exist is refused")
    _ = "launcher line\n".withCString { write(fd, $0, 14) }   // what the launcher or an earlier writer had already put in the file
    let l2 = EngineLog()
    require(l2.activate(logPath: path, policy: LogPolicy(), descriptor: fd) && l2.isRotating, "the launcher's own file activates")
    l2.write("first"); l2.write("second")
    require(lines(path).count == 3 && lines(path)[0] == "launcher line", "and is written in append mode: after what was there, not over it")
    close(fd)
}

section("rotation while running: size bound, retention, no lost or torn line")
do {
    let dir = freshDir()
    let (log, path, fd) = engineLog(dir, max: 64 * 1024, keep: 3)
    let total = 6000
    for i in 0..<total { log.write("seq \(i) " + String(repeating: "y", count: 60)) }
    require(log.rotations >= 5, "the log rotated during operation, not only at startup (\(log.rotations) times)")
    let names = files(in: dir)
    require(names.allSatisfy { ["harpoon.log", "harpoon.log.1", "harpoon.log.2", "harpoon.log.3"].contains($0) }, "no file beyond the retention limit and no leftovers: \(names)")
    let bound = 4 * 64 * 1024 + LogPolicy(maxBytes: 64 * 1024, keep: 3).checkInterval + 4096
    require(allBytes(in: dir) <= bound, "retained \(allBytes(in: dir)) bytes <= bound \(bound)")
    require(names.allSatisfy { fileSize(dir + "/" + $0) <= 64 * 1024 + 4096 + 4096 }, "every file stays near the per-file limit")
    var seqs: [Int] = [], brokenLines = 0
    for n in ["harpoon.log.3", "harpoon.log.2", "harpoon.log.1", "harpoon.log"] where names.contains(n) {
        for l in lines(dir + "/" + n) where l.contains("] seq ") {
            let parts = l.split(separator: " ")
            if !(parts.count == 4 && Int(parts[2]) != nil && parts[3].count == 60) { brokenLines += 1 }
            if let s = Int(parts[2]) { seqs.append(s) }
        }
    }
    require(brokenLines == 0, "every retained line is intact")
    require(seqs == seqs.sorted() && seqs.last == total - 1, "what is kept is the newest, in order, ending at the last line written")
    require(lines(path).first?.contains("HARPOON_LOG_ROTATED") == true, "a new file says it is a rotation, so a reader knows the history is in .1")
    close(fd)
}

section("concurrent writers during rotation lose nothing and tear nothing")
do {
    let dir = freshDir()
    let (log, _, fd) = engineLog(dir, max: 64 * 1024, keep: 100)   // retention large enough to keep every line, so loss can only be a defect
    let threads = 8, each = 4000
    let group = DispatchGroup()
    for t in 0..<threads {
        group.enter()
        Thread.detachNewThread { for i in 0..<each { log.write("t\(t) n\(i) " + String(repeating: "z", count: 50)) }; group.leave() }
    }
    group.wait()
    require(log.rotations >= 10, "many rotations happened under concurrent writes (\(log.rotations))")
    var torn = 0
    for n in files(in: dir) {
        for l in lines(dir + "/" + n) where l.contains("] t") {
            let parts = l.split(separator: " ")
            if !(parts.count == 4 && parts[3].count == 50 && parts[3].allSatisfy({ $0 == "z" })) { torn += 1 }
        }
    }
    var unique = Set<String>()
    for n in files(in: dir) { for l in lines(dir + "/" + n) where l.contains("] t") { let p = l.split(separator: " "); if p.count == 4 { unique.insert("\(p[1]) \(p[2])") } } }
    require(torn == 0, "no torn or interleaved line")
    require(unique.count == threads * each, "every one of \(threads * each) lines is present exactly once (\(unique.count))")
    close(fd)
}

section("a rotation that cannot happen never takes the engine down, and is retried")
do {
    let dir = freshDir()
    let (log, path, fd) = engineLog(dir, max: 64 * 1024, keep: 2, retry: 0.05)
    for i in 0..<400 { log.write("before \(i) " + String(repeating: "a", count: 200)) }   // ~100 KiB: past the limit
    let rotatedBefore = log.rotations
    chmod(dir, 0o500)   // the directory can no longer be changed: creating or renaming fails
    for round in 0..<6 {   // several retry windows: a failure is retried each time, but reported once
        for i in 0..<400 { log.write("during \(round).\(i) " + String(repeating: "b", count: 200)) }
        Thread.sleep(forTimeInterval: 0.07)
    }
    require(log.rotationFailures >= 3, "the failure is retried after its backoff (\(log.rotationFailures) attempts)")
    require(log.rotationFailures > 0, "failures are counted (\(log.rotationFailures)) and nothing crashed")
    require(log.rotations == rotatedBefore, "no rotation was claimed that did not happen")
    chmod(dir, 0o700)
    require(lines(path).contains { $0.contains("HARPOON_LOG_ROTATE_FAILED") }, "the failure is reported once in the log")
    require(lines(path).filter { $0.contains("HARPOON_LOG_ROTATE_FAILED") }.count == 1, "...and not once per attempt")
    Thread.sleep(forTimeInterval: 0.1)
    for i in 0..<400 { log.write("after \(i) " + String(repeating: "c", count: 200)) }
    require(log.rotations > rotatedBefore, "once the directory works again, rotation resumes")
    require(!files(in: dir).contains("harpoon.log.next"), "no half-made file is left")
    close(fd)
}

section("trace lines are off by default and the failures that matter are never traced")
do {
    let dir = freshDir()
    let (log, path, fd) = engineLog(dir, max: 1 << 20, keep: 1)
    log.trace = false
    log.traceWrite("HARPOON_HTTP_REQUEST 1 GET /containers/json")
    log.write("BRIDGE_CLOSE 2 vsock connect failed")
    require(lines(path).count == 1 && lines(path)[0].contains("BRIDGE_CLOSE"), "a request line is dropped at normal verbosity; a failure is kept")
    log.trace = true
    log.traceWrite("HARPOON_HTTP_REQUEST 3 GET /_ping")
    require(lines(path).count == 2, "with HARPOON_LOG_TRACE=1 they are written")
    close(fd)
}

section("abnormal termination: a writer killed at random points leaves a usable log")
do {
    var bad = 0, maxBytes = 0
    for round in 0..<12 {
        let dir = freshDir()
        let child = Process(); child.executableURL = URL(fileURLWithPath: args[0]); child.arguments = ["writer", dir, "65536", "3"]
        child.standardError = FileHandle.nullDevice
        try? child.run()
        Thread.sleep(forTimeInterval: 0.15 + Double(round) * 0.03)
        kill(child.processIdentifier, SIGKILL); child.waitUntilExit()
        let names = files(in: dir)
        if !names.allSatisfy({ ["harpoon.log", "harpoon.log.1", "harpoon.log.2", "harpoon.log.3", "harpoon.log.next"].contains($0) }) { bad += 1 }
        maxBytes = max(maxBytes, allBytes(in: dir))
        // every complete line of every file is intact; only the final line of the file being written may be cut
        for n in names where n != "harpoon.log.next" {
            let text = (try? String(contentsOfFile: dir + "/" + n, encoding: .utf8)) ?? ""
            let ls = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
            for l in ls where !(l.contains("writer line") || l.contains("HARPOON_LOG_ROTATED")) { bad += 1 }
        }
        // the next start (the launcher) makes the history the next generation without trouble, whatever state the kill left
        if LogRotation.rotate(path: dir + "/harpoon.log", keep: 3) != 0 { bad += 1 }
    }
    require(bad == 0, "12 kills at different moments: only retained files, complete lines, and the next start's rotation works")
    require(maxBytes <= 5 * 65536 + 300_000, "and the disk stayed bounded (\(maxBytes) bytes at most)")
}

section("normal shutdown leaves nothing behind")
do {
    let dir = freshDir()
    let (log, _, fd) = engineLog(dir, max: 64 * 1024, keep: 2)
    for i in 0..<2000 { log.write("n \(i) " + String(repeating: "q", count: 80)) }
    log.beginSession(markersPath: dir + "/runtime.markers", pid: getpid())
    log.mark("HARPOON_RUNNING"); log.mark("SHUTDOWN_INITIATED")
    close(fd)
    let names = files(in: dir)
    require(!names.contains { $0.hasSuffix(".tmp") || $0.hasSuffix(".next") }, "no temporary files: \(names)")
    require(SessionMarkerFile.read(path: dir + "/runtime.markers")?.has("SHUTDOWN_INITIATED") == true, "the markers say what the session did")
}

try? fm.removeItem(atPath: base)
if failures > 0 { print("\(failures) FAILED"); exit(1) }
print("runtime log tests: ALL PASSED")
