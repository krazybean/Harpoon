import Foundation

// Bounded runtime logging (UC-003). Foundation and Darwin only, so the whole of it is unit-tested without a runtime.
//
// What went wrong: the engine's stderr IS harpoon.log (the launcher hands the engine one open file), rotation happened only when the
// launcher started, and every diagnostic read the whole file into a String. A 684 MB log (17 days, 623 MB of it a three-day burst of
// per-request lines) made one `harpoon status --json` peak at 1.38 GB.
//
// The design, and why:
//   * The ENGINE rotates its own log, while it runs. It is the only continuous writer. Renaming an active log does not move a writer that
//     already holds it open, so the engine opens a fresh file and dup2()s it over its own stderr: every writer in the process (log(), plain
//     fputs(stderr), a future one) follows at once. Rotation is renames only, never a copy, so it needs no temporary disk.
//   * Readers never read the whole file. They read a bounded window (BoundedLog), or they read a SessionMarkers file: a few fixed words the
//     engine records once per session (HARPOON_RUNNING and so on), so a fact the engine states once at boot survives the log rotating away.
//   * Markers belong to a session: the file names the engine's pid and start time, and a reader ignores it unless that engine is alive. An
//     old failure line in an old file can therefore never be taken for the current session.

struct LogPolicy: Equatable {
    /// One file is rotated once it reaches this size. 16 MiB is about 7 days of the measured idle rate (2.2 MB/day) in a single file, and
    /// keeps `tail`/`harpoon logs` instant. Retained in all: (keep + 1) files, 64 MiB by default.
    static let defaultMaxBytes = 16 * 1024 * 1024
    static let defaultKeep = 3
    static let minMaxBytes = 64 * 1024
    static let maxMaxBytes = 1024 * 1024 * 1024
    static let maxKeep = 9

    var maxBytes = LogPolicy.defaultMaxBytes
    var keep = LogPolicy.defaultKeep

    /// HARPOON_LOG_MAX_BYTES and HARPOON_LOG_KEEP. A value that is not a number in range is ignored (the default stands), never trusted.
    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> LogPolicy {
        var p = LogPolicy()
        if let raw = env["HARPOON_LOG_MAX_BYTES"], let v = Int(raw), v >= minMaxBytes, v <= maxMaxBytes { p.maxBytes = v }
        if let raw = env["HARPOON_LOG_KEEP"], let v = Int(raw), v >= 1, v <= maxKeep { p.keep = v }
        return p
    }

    /// How many bytes may be written between looks at the file's real size. It bounds the overshoot past `maxBytes`.
    var checkInterval: Int { max(4096, min(maxBytes / 16, 256 * 1024)) }
    /// The most the log files can hold in steady state, before the (checkInterval-sized) overshoot of the active file.
    var retainedBytes: Int { maxBytes * (keep + 1) }
}

enum LogRotation {
    static func historyPath(_ path: String, _ n: Int) -> String { "\(path).\(n)" }

    /// path -> path.1 -> ... -> path.keep; the oldest is dropped. Renames within one directory: atomic per step, and no byte is copied, so
    /// rotating needs no free disk. 0 on success, else an errno from the first step that failed (nothing after it was attempted).
    static func rotate(path: String, keep: Int) -> Int32 {
        let keep = max(1, keep)
        if unlink(historyPath(path, keep)) != 0 && errno != ENOENT { return errno }
        var i = keep - 1
        while i >= 1 {
            if rename(historyPath(path, i), historyPath(path, i + 1)) != 0 && errno != ENOENT { return errno }
            i -= 1
        }
        if rename(path, historyPath(path, 1)) != 0 && errno != ENOENT { return errno }
        return 0
    }
}

/// Reads of a log that cost the same however large it has grown.
enum BoundedLog {
    static func size(of path: String) -> Int? {
        var st = stat()
        return stat(path, &st) == 0 ? Int(st.st_size) : nil
    }

    private static func read(path: String, offset: Int, count: Int) -> [UInt8]? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { return nil }
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: max(0, count))
        var got = 0
        let cap = buf.count
        while got < cap {
            let n = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + got, cap - got, off_t(offset + got)) }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            got += n
        }
        return Array(buf[0..<got])
    }

    /// The last `maxBytes` of the file, starting at a line boundary (a cut-off first line is dropped). nil if it cannot be read.
    static func tail(path: String, maxBytes: Int) -> String? {
        guard let total = size(of: path) else { return nil }
        let start = max(0, total - maxBytes)
        guard var bytes = read(path: path, offset: start, count: total - start) else { return nil }
        if start > 0, let nl = bytes.firstIndex(of: 0x0A) { bytes.removeSubrange(0...nl) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The first `maxBytes` of the file, ending at a line boundary.
    static func head(path: String, maxBytes: Int) -> String? {
        guard let total = size(of: path), var bytes = read(path: path, offset: 0, count: min(total, maxBytes)) else { return nil }
        if total > maxBytes, let nl = bytes.lastIndex(of: 0x0A) { bytes.removeSubrange((nl + 1)...) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Both ends: what the boot wrote and what was written last. The whole file when it is small. Never more than head + tail bytes.
    static func window(path: String, head headBytes: Int = 256 * 1024, tail tailBytes: Int = 256 * 1024) -> String? {
        guard let total = size(of: path) else { return nil }
        if total <= headBytes + tailBytes { return tail(path: path, maxBytes: total) }
        guard let h = head(path: path, maxBytes: headBytes), let t = tail(path: path, maxBytes: tailBytes) else { return nil }
        return h + "\n" + t
    }

    /// Copies a file to a descriptor in fixed chunks, so printing a log costs the same memory however large it is.
    static func stream(path: String, to out: Int32) -> Bool {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { return false }
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 { if errno == EINTR { continue }; return false }
            if n == 0 { return true }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBytes { write(out, $0.baseAddress! + off, n - off) }
                if w < 0 { if errno == EINTR { continue }; return false }
                off += w
            }
        }
    }
}

/// A few facts the engine states once per session. Fixed names only, so the file can never grow.
struct SessionMarkers: Equatable {
    static let known = ["HARPOON_RUNNING", "SHUTDOWN_INITIATED", "HARPOON_MGMT_READY"]
    var pid: Int32
    var startedEpoch: Double
    var seen: [String: String] = [:]   // marker -> ISO time

    func has(_ name: String) -> Bool { seen[name] != nil }

    /// Whether these markers describe the engine that is alive NOW. A file left by an engine that has exited, whose pid was reused by another
    /// program, or whose start time differs from the process now holding that pid, is history and says nothing about the current session.
    func isCurrent(processAlive: Bool, processIsHarpoon: Bool, processStart: Date?) -> Bool {
        guard processAlive, processIsHarpoon else { return false }
        if let started = processStart, abs(started.timeIntervalSince1970 - startedEpoch) > 5 { return false }
        return true
    }

    func serialized() -> String {
        var out = "session \(pid) \(startedEpoch)\n"
        for name in SessionMarkers.known { if let t = seen[name] { out += "\(name) \(t)\n" } }
        return out
    }

    static func parse(_ text: String) -> SessionMarkers? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard let first = lines.first else { return nil }
        let head = first.split(separator: " ")
        guard head.count == 3, head[0] == "session", let pid = Int32(head[1]), let epoch = Double(head[2]) else { return nil }
        var m = SessionMarkers(pid: pid, startedEpoch: epoch)
        for line in lines.dropFirst() {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2, known.contains(String(parts[0])) { m.seen[String(parts[0])] = String(parts[1]) }
        }
        return m
    }
}

enum SessionMarkerFile {
    /// Atomic replace (temp file, then rename), so a reader sees the old file or the new one, never half of one.
    static func write(_ markers: SessionMarkers, to path: String) -> Bool {
        let tmp = path + ".tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd < 0 { return false }
        let bytes = Array(markers.serialized().utf8)
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
            if n < 0 { if errno == EINTR { continue }; close(fd); unlink(tmp); return false }
            off += n
        }
        close(fd)
        if rename(tmp, path) != 0 { unlink(tmp); return false }
        return true
    }

    /// At most 16 KiB are read, whatever the file has become.
    static func read(path: String) -> SessionMarkers? {
        guard let text = BoundedLog.head(path: path, maxBytes: 16 * 1024) else { return nil }
        return SessionMarkers.parse(text)
    }
}

/// The engine's log. Before `activate` it is a plain write to stderr (an engine that has not yet won ownership must not touch the owner's
/// log or markers). After it, it counts what it writes, and rotates the file it writes to once that file reaches the policy's size.
final class EngineLog {
    static let shared = EngineLog()

    private let lock = NSLock()
    private var fd: Int32 = 2
    private var path: String?
    private var policy = LogPolicy()
    private var sinceCheck = 0
    private var retryAfter = Date.distantPast
    private var lastFailureNote = Date.distantPast
    private var markersPath: String?
    private var markers: SessionMarkers?
    private(set) var rotations = 0
    private(set) var rotationFailures = 0
    /// How long after a failed rotation the next attempt waits. A variable only so a test need not wait a minute.
    var retryInterval: TimeInterval = 60
    /// Routine per-request and per-connection lines, off unless HARPOON_LOG_TRACE=1. Failures, lifecycle and actionable lines are never traced.
    var trace = ProcessInfo.processInfo.environment["HARPOON_LOG_TRACE"] == "1"

    private static let stamp: ISO8601DateFormatter = ISO8601DateFormatter()

    /// Starts rotating `logPath`, but only if `descriptor` really is that file (the launcher's redirect). When stderr is a terminal or the
    /// person's own redirect there is nothing of Harpoon's to rotate, and nothing is. Reopens the file for append, so a launcher's
    /// truncation or a shared offset can never leave a hole. Returns whether rotation is on.
    @discardableResult
    func activate(logPath: String, policy: LogPolicy, descriptor: Int32 = 2) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var a = stat(), b = stat()
        guard fstat(descriptor, &a) == 0, (a.st_mode & S_IFMT) == S_IFREG, stat(logPath, &b) == 0, a.st_dev == b.st_dev, a.st_ino == b.st_ino else { return false }
        let nfd = open(logPath, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        guard nfd >= 0 else { return false }
        var c = stat()
        guard fstat(nfd, &c) == 0, c.st_dev == a.st_dev, c.st_ino == a.st_ino, dup2(nfd, descriptor) >= 0 else { close(nfd); return false }
        close(nfd)
        fd = descriptor; path = logPath; self.policy = policy; sinceCheck = policy.checkInterval   // look at the real size on the first write
        return true
    }

    var isRotating: Bool { lock.lock(); defer { lock.unlock() }; return path != nil }

    func write(_ message: String) {
        let line = Array("[\(EngineLog.stamp.string(from: Date()))] \(message)\n".utf8)
        lock.lock(); defer { lock.unlock() }
        if path != nil { rotateIfNeeded(adding: line.count) }
        writeAll(line)
    }

    func traceWrite(_ message: String) { if trace { write(message) } }

    private func writeAll(_ bytes: [UInt8]) {
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
            if n < 0 { if errno == EINTR { continue }; return }   // a full disk or a closed log must never take the engine down
            off += n
        }
    }

    private func rotateIfNeeded(adding n: Int) {
        sinceCheck += n
        guard sinceCheck >= policy.checkInterval else { return }
        sinceCheck = 0
        var st = stat()
        guard fstat(fd, &st) == 0, Int(st.st_size) >= policy.maxBytes, Date() >= retryAfter else { return }
        rotateNow(previousBytes: Int(st.st_size))
    }

    /// Caller holds the lock. A failure leaves the log where it is (it keeps growing, which is bad but not fatal), is retried in a minute,
    /// and is reported at most every ten minutes. The new file is created BEFORE anything is renamed, so there is never a moment with
    /// nowhere to write, and a failure to create it changes nothing.
    private func rotateNow(previousBytes: Int) {
        guard let path = path else { return }
        let next = path + ".next"
        unlink(next)   // a leftover from an interrupted rotation
        let nfd = open(next, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        var failure: Int32 = nfd < 0 ? errno : 0
        if failure == 0 { failure = LogRotation.rotate(path: path, keep: policy.keep) }
        if failure == 0 && rename(next, path) != 0 { failure = errno }
        if failure != 0 {
            if nfd >= 0 { close(nfd); unlink(next) }
            rotationFailures += 1
            retryAfter = Date().addingTimeInterval(retryInterval)
            if Date().timeIntervalSince(lastFailureNote) > 600 {
                lastFailureNote = Date()
                writeAll(Array("[\(EngineLog.stamp.string(from: Date()))] HARPOON_LOG_ROTATE_FAILED errno=\(failure) \(String(cString: strerror(failure))) size=\(previousBytes); retrying (every \(Int(retryInterval))s)\n".utf8))
            }
            return
        }
        if dup2(nfd, fd) < 0 { close(nfd); return }
        close(nfd)
        rotations += 1
        writeAll(Array("[\(EngineLog.stamp.string(from: Date()))] HARPOON_LOG_ROTATED generation=\(rotations) previousBytes=\(previousBytes) keep=\(policy.keep) maxBytes=\(policy.maxBytes)\n".utf8))
    }

    // MARK: session markers (the engine owns them: call only after ownership of the namespace is held)

    func beginSession(markersPath: String, pid: Int32 = getpid(), startedEpoch: Double = Date().timeIntervalSince1970) {
        lock.lock(); defer { lock.unlock() }
        self.markersPath = markersPath
        let m = SessionMarkers(pid: pid, startedEpoch: startedEpoch)
        markers = m
        _ = SessionMarkerFile.write(m, to: markersPath)
    }

    func mark(_ name: String) {
        guard SessionMarkers.known.contains(name) else { return }
        lock.lock(); defer { lock.unlock() }
        guard var m = markers, let p = markersPath, !m.has(name) else { return }
        m.seen[name] = EngineLog.stamp.string(from: Date())
        markers = m
        _ = SessionMarkerFile.write(m, to: p)
    }
}
