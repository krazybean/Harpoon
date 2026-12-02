import Foundation
import Darwin

// Runtime ownership and admission safety (UC-001). See docs/runtime-ownership.md for the guarantees, the limits and the evidence.
//
// What this file does and does not guarantee:
//  - Exclusive ownership of a PERSISTENT DISK between VM starts is provided by Virtualization.framework, which takes a non-blocking
//    exclusive flock on the image while a VM runs (verified on macOS 27.0.1, docs/evidence/uc-001-vz-disk-ownership). Harpoon therefore
//    never holds a flock on the image across VM start: that would make every start fail. This file adds EVIDENCE (a process scan) and
//    a lock for the short window in which Harpoon itself changes an existing disk.
//  - Exclusive ownership of a RUNTIME NAMESPACE (the lock, the sockets) is held by a flock on a lock file that lives in persistent
//    storage, and is re-checked against process evidence before any socket is removed.
//  - None of it can see a process of another user, a file mapped without a descriptor, or a process that starts after a scan.

// MARK: - Private persistent directory

enum PrivateDirectory {
    static func errText(_ e: Int32) -> String { String(cString: strerror(e)) }

    /// Creates `path` and any missing parents (mode 0700). Never follows a symlink at the final component.
    static func mkdirs(_ path: String) -> String? {
        var st = stat()
        if lstat(path, &st) == 0 { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty, parent != "/", parent != path, let e = mkdirs(parent) { return e }
        if mkdir(path, 0o700) != 0 && errno != EEXIST { return "cannot create \(path): \(errText(errno))" }
        return nil
    }

    /// nil when `path` is a directory this user owns that nobody else can write to; otherwise why not. A symlink is not accepted.
    static func ensure(_ path: String) -> String? {
        if let e = mkdirs(path) { return e }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { return "\(path) is not a plain directory (a symlink or another kind of file is not accepted): \(errText(errno))" }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o022 == 0 else {
            return "\(path) is not a private directory owned by this user"
        }
        return nil
    }
}

// MARK: - Lock files

/// An exclusive, non-blocking flock on a regular file this user owns. The lock belongs to the INODE: removing or replacing the
/// pathname does not release it, which is why `pathStillNamesLock` exists: a holder can tell that its name was taken away.
final class FileLock {
    enum Outcome { case acquired(FileLock), held, absent, unavailable(String) }
    let path: String
    let identity: ProcessScan.Identity
    private var fd: Int32

    private init(path: String, fd: Int32, identity: ProcessScan.Identity) { self.path = path; self.fd = fd; self.identity = identity }

    static func acquire(_ path: String, create: Bool) -> Outcome {
        var flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW
        if create { flags |= O_CREAT }
        let fd = open(path, flags, 0o600)
        if fd < 0 {
            if errno == ENOENT && !create { return .absent }
            return .unavailable("cannot open lock \(path): \(PrivateDirectory.errText(errno))")
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
            close(fd); return .unavailable("\(path) is not a regular file owned by this user")
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let e = errno; close(fd)
            return e == EWOULDBLOCK ? .held : .unavailable("cannot lock \(path): \(PrivateDirectory.errText(e))")
        }
        return .acquired(FileLock(path: path, fd: fd, identity: ProcessScan.Identity(dev: UInt32(bitPattern: st.st_dev), ino: UInt64(st.st_ino))))
    }

    var pathStillNamesLock: Bool { ProcessScan.identity(ofPath: path) == identity }
    func release() { if fd >= 0 { close(fd); fd = -1 } }
    deinit { release() }
}

// MARK: - Engine ownership

/// The namespace an engine runs in: held for the life of the process (the kernel drops it on any exit).
final class EngineOwnership {
    enum Refusal: Error, Equatable {
        case held(String)          // another engine, or another writer of the disk, is there: exit 10
        case unverifiable(String)  // ownership cannot be established either way: exit 12 (fail closed)
        var exitCode: Int32 { if case .held = self { return 10 }; return 12 }
        var message: String { switch self { case .held(let m), .unverifiable(let m): return m } }
    }

    let runLock: FileLock
    let legacyLock: FileLock?
    private init(runLock: FileLock, legacyLock: FileLock?) { self.runLock = runLock; self.legacyLock = legacyLock }

    /// Steps 1-3 of the lock order: the private lock directory, the namespace lock, the legacy lock.
    /// The legacy lock (the pre-UC-001 /tmp/harpoon.lock) is taken at STARTUP, and created if absent, so that older tools and older engines
    /// still see a running engine; it is refused if an older engine holds it, and an existing file is never truncated, replaced or removed
    /// (so a live owner's lock is untouched). It carries NO safety of its own and nothing depends on it: macOS housekeeping may delete it
    /// at any time, and it is never recreated while the engine runs (there is no code that could: nothing revisits it after this call).
    /// Pass nil for a test namespace so that isolated runs never touch the production name.
    static func acquireNamespace(lockDir: String, runLockName: String = "harpoon.lock", legacyLockPath: String?) -> Result<EngineOwnership, Refusal> {
        if let e = PrivateDirectory.ensure(lockDir) { return .failure(.unverifiable(e)) }
        let runPath = lockDir + "/" + runLockName
        switch FileLock.acquire(runPath, create: true) {
        case .held: return .failure(.held("another engine holds the namespace lock \(runPath)"))
        case .unavailable(let why): return .failure(.unverifiable(why))
        case .absent: return .failure(.unverifiable("lock \(runPath) vanished while it was being opened"))
        case .acquired(let run):
            var legacy: FileLock? = nil
            if let lp = legacyLockPath {
                switch FileLock.acquire(lp, create: true) {
                case .held: return .failure(.held("the legacy lock \(lp) is held by an older Harpoon engine; stop it first (see docs/runtime-ownership.md)"))
                case .unavailable(let why): return .failure(.unverifiable(why))
                case .absent: break
                case .acquired(let l): legacy = l
                }
            }
            return .success(EngineOwnership(runLock: run, legacyLock: legacy))
        }
    }

    /// Step 4 of the lock order. A non-atomic snapshot (see ProcessScan): it refuses when ANY other process has the disk open for
    /// writing (whether or not it holds a flock), when any live process holds a UNIX socket bound to one of the namespace's
    /// endpoints (whether or not the filesystem node still exists, and whatever disk that process uses), and when the scan could not
    /// inspect a process that might matter. Read-only holders are ignored.
    func verifyNoForeignOwner(diskPath: String?, socketPaths: [String], unreadable: Set<Int32> = [], acknowledged: Set<Int32> = ProcessScan.acknowledgedFromEnvironment(), settle: TimeInterval = 0) -> Refusal? {
        EngineOwnership.foreignOwnerRefusal(diskPath: diskPath, socketPaths: socketPaths, unreadable: unreadable, acknowledged: acknowledged, settle: settle)
    }

    /// The same evidence without holding anything: the launcher uses it as an early, advisory refusal (the engine decides for itself).
    /// `settle` re-checks for that long (every 250 ms) before refusing: a restart begins while the previous engine's virtualization helper
    /// is still exiting (it releases the disk a fraction of a second after the engine), and that must not read as a competing engine.
    /// A real competitor is still there when the time is up and is refused; the cost is the wait.
    static func foreignOwnerRefusal(diskPath: String?, socketPaths: [String], unreadable: Set<Int32> = [], acknowledged: Set<Int32> = ProcessScan.acknowledgedFromEnvironment(), settle: TimeInterval = 0) -> Refusal? {
        let deadline = Date().addingTimeInterval(settle)
        while true {
            let r = foreignOwnerRefusalOnce(diskPath: diskPath, socketPaths: socketPaths, unreadable: unreadable, acknowledged: acknowledged)
            if r == nil || Date() >= deadline { return r }
            usleep(250_000)
        }
    }

    private static func foreignOwnerRefusalOnce(diskPath: String?, socketPaths: [String], unreadable: Set<Int32>, acknowledged: Set<Int32>) -> Refusal? {
        let diskId = diskPath.flatMap { ProcessScan.identity(ofPath: $0) }
        let r = ProcessScan.run(disk: diskId, socketPaths: socketPaths, unreadable: unreadable, acknowledged: acknowledged)
        if !r.complete {
            let blocked = r.gaps.filter { $0.blocking }.prefix(5).map { "\($0.pid) (\($0.command.isEmpty ? "unknown" : $0.command))" }.joined(separator: ", ")
            let why = r.tableError ?? "cannot inspect process(es) \(blocked). If you have confirmed they are unrelated to Harpoon, run once with \(ProcessScan.acknowledgeVariable)=<pid>[,<pid>]"
            return .unverifiable("cannot establish that no other process owns this disk or its endpoints: \(why)")
        }
        if let w = r.writers.first {
            return .held("the disk image \(diskPath ?? "") is open for writing by pid \(w.pid) (\(w.command))" + (w.flock ? ", which holds a lock on it" : ""))
        }
        if let s = r.sockets.first {
            return .held("endpoint \(s.path) is held by pid \(s.pid) (\(s.command)), whatever disk it uses")
        }
        return nil
    }
}

/// Set by the engine once it owns its namespace; the bridges need it before they may remove a stale socket.
var activeOwnership: EngineOwnership? = nil

// MARK: - Socket removal

enum SocketRemoval {
    enum Decision: Equatable { case absent, removed, refused(String) }
    private enum Probe { case live, noListener, ambiguous(String) }

    /// A connection probe can only VETO a removal: a refused connection is the one outcome consistent with a stale node, every other
    /// outcome (accepted, would-block, timeout, anything else) leaves the endpoint alone.
    private static func probe(_ path: String) -> Probe {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return .ambiguous("socket(): \(PrivateDirectory.errText(errno))") }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < cap else { return .ambiguous("path too long") }
        _ = path.withCString { src in withUnsafeMutablePointer(to: &addr.sun_path) { dst in strncpy(UnsafeMutableRawPointer(dst).assumingMemoryBound(to: CChar.self), src, cap - 1) } }
        let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if r == 0 { return .live }
        return errno == ECONNREFUSED ? .noListener : .ambiguous(PrivateDirectory.errText(errno))
    }

    private static func identity(_ st: stat) -> ProcessScan.Identity { ProcessScan.Identity(dev: UInt32(bitPattern: st.st_dev), ino: UInt64(st.st_ino)) }

    /// Removes `path` only when ALL hold: the engine holds its namespace lock and that lock still has its name; the node is a socket
    /// (not a file, directory or symlink); a complete scan finds no live process bound to the path; a connection is refused; and the
    /// node still has the identity it had when it was first inspected. Otherwise nothing is removed. `beforeUnlink` is a test seam.
    static func removeStale(path: String, ownership: EngineOwnership?, unreadable: Set<Int32> = [], beforeUnlink: (() -> Void)? = nil) -> Decision {
        guard let own = ownership else { return .refused("no namespace ownership is held") }
        guard own.runLock.pathStillNamesLock else {
            return .refused("the namespace lock \(own.runLock.path) no longer has its name; another engine may own this namespace")
        }
        var st = stat()
        if lstat(path, &st) != 0 { return errno == ENOENT ? .absent : .refused("cannot inspect \(path): \(PrivateDirectory.errText(errno))") }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { return .refused("\(path) is not a socket; it is left untouched") }
        let first = identity(st)
        let scan = ProcessScan.run(disk: nil, socketPaths: [path], unreadable: unreadable)
        guard scan.complete else { return .refused("the process scan was incomplete, so ownership of \(path) cannot be ruled out") }
        if let o = scan.sockets.first { return .refused("\(path) is bound by pid \(o.pid) (\(o.command))") }
        switch probe(path) {
        case .live: return .refused("\(path) accepts connections")
        case .ambiguous(let why): return .refused("\(path) did not answer clearly (\(why)); a failed probe is not evidence that it is stale")
        case .noListener: break
        }
        beforeUnlink?()
        var again = stat()
        guard lstat(path, &again) == 0, (again.st_mode & S_IFMT) == S_IFSOCK, identity(again) == first else {
            return .refused("\(path) changed while it was being checked; it is left untouched")
        }
        let rescan = ProcessScan.run(disk: nil, socketPaths: [path], unreadable: unreadable)
        guard rescan.complete, rescan.sockets.isEmpty else { return .refused("ownership of \(path) could not be re-confirmed immediately before removal") }
        if unlink(path) != 0 { return errno == ENOENT ? .absent : .refused("cannot remove \(path): \(PrivateDirectory.errText(errno))") }
        return .removed
    }
}

// MARK: - Disk identity and diagnostics

enum DiskIdentity {
    /// True for the same path, an alias of it (symlink, /tmp vs /private/tmp) or a hard link to the same file.
    static func sameDisk(_ a: String, _ b: String) -> Bool {
        if ProcessScan.canonical(a) == ProcessScan.canonical(b) { return true }
        if let ia = ProcessScan.identity(ofPath: a), let ib = ProcessScan.identity(ofPath: b) { return ia == ib }
        return false
    }
}

enum DiskInUse {
    static func startTime(of pid: Int32) -> Date? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc(); var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000)
    }

    /// Words for a VM start failure, only when a COMPLETE scan finds a writer whose process STARTED BEFORE this start was requested
    /// (so it cannot be the helper this start created): never a guess. Virtualization.framework reports an attached disk as the same
    /// generic error (VZErrorDomain 2, "storage device attachment is invalid") as many other faults, so its own message is kept and
    /// this is appended, not substituted. A competitor that started within the same instant is not claimed.
    static func evidence(diskPath: String, predating: Date) -> String? {
        guard let id = ProcessScan.identity(ofPath: diskPath) else { return nil }
        let r = ProcessScan.run(disk: id, socketPaths: [])
        guard r.complete, let w = r.writers.first(where: { h in startTime(of: h.pid).map { $0 < predating } ?? false }) else { return nil }
        return "the disk image is open for writing by pid \(w.pid) (\(w.command)), which started before this attempt" + (w.flock ? " and holds a lock on it" : "") + "; a virtual machine may already be using it"
    }
}

// MARK: - Mutating an existing disk

enum DiskMutation {
    enum Failure: Error, Equatable {
        case notOwned(String), unverifiable(String), replaced(String), invalid(String)
        var message: String { switch self { case .notOwned(let m), .unverifiable(let m), .replaced(let m), .invalid(let m): return m } }
    }

    /// Runs `body` on ONE descriptor of the disk, held under an exclusive non-blocking flock for exactly the duration of `body`, and
    /// released before this returns (so a VM can start afterwards). The body gets the descriptor and may not reopen the path.
    /// Refuses when: another process holds the lock (a running VM does), another process has the disk open for writing, the process
    /// scan is incomplete, the file is not a regular file, or the pathname no longer names the file that was opened. `expecting` is
    /// the identity the caller planned against.
    static func withExclusive<T>(path: String, expecting: ProcessScan.Identity? = nil, unreadable: Set<Int32> = [], acknowledged: Set<Int32> = ProcessScan.acknowledgedFromEnvironment(), settle: TimeInterval = 0, body: (Int32, ProcessScan.Identity) -> T) -> Result<T, Failure> {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buf) != nil else { return .failure(.invalid("cannot resolve \(path): \(PrivateDirectory.errText(errno))")) }
        let resolved = String(cString: buf)
        let fd = open(resolved, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return .failure(.invalid("cannot open \(resolved) for writing: \(PrivateDirectory.errText(errno))")) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return .failure(.invalid("\(resolved) is not a regular file")) }
        let id = ProcessScan.Identity(dev: UInt32(bitPattern: st.st_dev), ino: UInt64(st.st_ino))
        if let want = expecting, want != id { return .failure(.replaced("the disk file changed identity since it was planned; it was not modified")) }
        // `settle` lets a VM that was just stopped finish letting go (its helper holds the lock a moment after the engine exits); a
        // replaced file is never retried, and anything still refusing when the time is up is refused.
        let deadline = Date().addingTimeInterval(settle)
        while true {
            var refusal: Failure? = nil
            let locked = flock(fd, LOCK_EX | LOCK_NB) == 0
            let lockErrno = errno
            if locked {
                guard ProcessScan.identity(ofPath: resolved) == id else { return .failure(.replaced("\(resolved) was replaced while it was being opened; it was not modified")) }
                let scan = ProcessScan.run(disk: id, socketPaths: [], unreadable: unreadable, acknowledged: acknowledged)
                if !scan.complete { refusal = .unverifiable("the process scan was incomplete, so other writers of \(resolved) cannot be ruled out; it was not modified") }
                else if let w = scan.writers.first { refusal = .notOwned("\(resolved) is open for writing by pid \(w.pid) (\(w.command)); it was not modified") }
                if refusal != nil { flock(fd, LOCK_UN) }
            } else {
                refusal = lockErrno == EWOULDBLOCK ? .notOwned("\(resolved) is in use (a running virtual machine or another command holds it); it was not modified")
                                                   : .unverifiable("cannot lock \(resolved): \(PrivateDirectory.errText(lockErrno))")
            }
            guard let why = refusal else { break }
            if Date() >= deadline { return .failure(why) }
            usleep(250_000)
        }
        let value = body(fd, id)
        guard ProcessScan.identity(ofPath: resolved) == id else {
            return .failure(.replaced("\(resolved) was replaced during the change: the original file was changed and the file now at that path was not"))
        }
        return .success(value)
    }

    /// Grow-only, through the owned descriptor. Returns the new logical size.
    static func growExisting(path: String, to requested: UInt64, expecting: ProcessScan.Identity? = nil, unreadable: Set<Int32> = [], settle: TimeInterval = 0) -> Result<UInt64, Failure> {
        let r = withExclusive(path: path, expecting: expecting, unreadable: unreadable, settle: settle) { fd, _ -> Result<UInt64, Failure> in
            var st = stat()
            guard fstat(fd, &st) == 0 else { return .failure(.invalid("cannot read the disk size")) }
            guard requested > UInt64(st.st_size) else { return .failure(.invalid("grow-only: \(requested) bytes is not larger than the current \(st.st_size)")) }
            guard ftruncate(fd, off_t(requested)) == 0 else { return .failure(.invalid("truncate failed: \(PrivateDirectory.errText(errno))")) }
            guard fstat(fd, &st) == 0, UInt64(st.st_size) == requested else { return .failure(.invalid("verify failed after growing")) }
            return .success(requested)
        }
        switch r { case .failure(let f): return .failure(f); case .success(let inner): return inner }
    }
}

// MARK: - Creating a new disk

enum DiskProvisioning {
    enum Outcome: Equatable { case created, alreadyExists, failed(String) }

    /// Creates `dest` from `template` at most once, without ever overwriting or following anything at `dest`: the copy is built under
    /// a private temporary name in the same directory (clone where possible), grown and synced there, and only then published with an
    /// exclusive rename. Competing creators each build their own copy; exactly one publishes and the others discard theirs.
    static func createFromTemplate(template: String, dest: String, bytes: UInt64?) -> Outcome {
        let dir = (dest as NSString).deletingLastPathComponent, base = (dest as NSString).lastPathComponent
        if let e = PrivateDirectory.mkdirs(dir) { return .failed(e) }
        var probe = stat()
        if lstat(dest, &probe) == 0 { return .alreadyExists }
        removeStaleTemps(dir: dir, base: base)
        var rbuf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(template, &rbuf) != nil else { return .failed("template \(template) cannot be resolved: \(PrivateDirectory.errText(errno))") }
        let template = String(cString: rbuf)   // a symlinked template is cloned as the file it names, never as a link
        var tst = stat()
        guard stat(template, &tst) == 0, (tst.st_mode & S_IFMT) == S_IFREG else { return .failed("template \(template) is not a regular file") }
        let tmp = "\(dir)/.\(base).provisioning-\(getpid())-\(UUID().uuidString)"
        func discard(_ why: String) -> Outcome { unlink(tmp); return .failed(why) }
        if clonefile(template, tmp, UInt32(CLONE_NOFOLLOW)) != 0 {
            let e = errno
            guard e == ENOTSUP || e == EXDEV else { return .failed("cannot copy the template: \(PrivateDirectory.errText(e))") }
            // Not an APFS volume: a data copy (holes may be filled in; the size check below still applies).
            if copyfile(template, tmp, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)) != 0 { return discard("cannot copy the template: \(PrivateDirectory.errText(errno))") }
        }
        let fd = open(tmp, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return discard("cannot open the new disk: \(PrivateDirectory.errText(errno))") }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size == tst.st_size else { close(fd); return discard("the copy does not match the template size") }
        if let want = bytes, want > UInt64(st.st_size), ftruncate(fd, off_t(want)) != 0 { close(fd); return discard("cannot size the new disk: \(PrivateDirectory.errText(errno))") }
        if fcntl(fd, F_FULLFSYNC) != 0 && fsync(fd) != 0 { close(fd); return discard("cannot sync the new disk: \(PrivateDirectory.errText(errno))") }
        close(fd)
        if renamex_np(tmp, dest, UInt32(RENAME_EXCL)) != 0 {
            let e = errno; unlink(tmp)
            return e == EEXIST ? .alreadyExists : .failed("cannot publish the new disk: \(PrivateDirectory.errText(e))")
        }
        return .created
    }

    /// Leftovers of a creator that died: only our own temporary names, only when the pid in the name is gone.
    static func removeStaleTemps(dir: String, base: String) {
        let prefix = ".\(base).provisioning-"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where name.hasPrefix(prefix) {
            guard let pid = Int32(name.dropFirst(prefix.count).prefix(while: { $0 != "-" })) else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH {
                let path = dir + "/" + name
                var st = stat()
                if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG { unlink(path) }
            }
        }
    }
}
