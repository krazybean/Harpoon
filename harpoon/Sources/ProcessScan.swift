import Foundation
import Darwin

/// One read-only pass over every process's open files, answering two questions: who has a given disk image open (by inode, so another
/// path, a symlink or a hard link to it is the same file), and who holds a UNIX socket bound to a given path (a socket stays bound
/// to its name after the name is unlinked, and a full accept backlog cannot hide it).
///
/// This is EVIDENCE, not a lock. It is a snapshot: a process that opens the file after the pass is not seen, and a file mapped
/// without an open descriptor is not seen. It can only see what the kernel lets this user inspect: a process of another user (for
/// example a root daemon) that cannot be listed is recorded as a non-blocking gap; a process of THIS user (or whose owner cannot be
/// determined) that cannot be listed is a blocking gap, and `complete` is then false so the caller must refuse.
enum ProcessScan {
    struct FileHolder: Equatable { let pid: Int32; let fd: Int32; let writable: Bool; let flock: Bool; let command: String }
    struct SocketOwner: Equatable { let pid: Int32; let fd: Int32; let path: String; let command: String }
    struct Gap: Equatable { let pid: Int32; let reason: String; let blocking: Bool }

    struct Result {
        var disk: [FileHolder] = []
        var sockets: [SocketOwner] = []
        var gaps: [Gap] = []
        var inspected = 0
        var tableError: String? = nil
        /// True only when every process that could matter was inspected. False means "ownership cannot be ruled out".
        var complete: Bool { tableError == nil && !gaps.contains { $0.blocking } }
        var writers: [FileHolder] { disk.filter { $0.writable } }
    }

    struct Identity: Equatable { let dev: UInt32; let ino: UInt64 }

    static func identity(ofPath path: String) -> Identity? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Identity(dev: UInt32(bitPattern: st.st_dev), ino: UInt64(st.st_ino))
    }

    /// `/tmp/x` and `/private/tmp/x` are one name. Resolves the directory (which exists even when the node does not).
    static func canonical(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent().path
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(dir, &buf) != nil else { return path }
        return String(cString: buf) + "/" + url.lastPathComponent
    }


    private static func ownerAndState(_ pid: Int32) -> (uid: UInt32?, zombie: Bool, gone: Bool) {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let rc = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        if rc != 0 { return (nil, false, errno == ESRCH) }
        if size == 0 { return (nil, false, true) }
        return (info.kp_eproc.e_ucred.cr_uid, info.kp_proc.p_stat == 5 /* SZOMB */, false)
    }

    /// `unreadable` is a test seam: those pids are treated as if the kernel refused to list their files.
    static func run(disk: Identity?, socketPaths: [String], ignoring: Set<Int32> = [getpid()], unreadable: Set<Int32> = []) -> Result {
        var result = Result()
        let wanted = Set(socketPaths.map(canonical))
        var pids = [Int32](repeating: 0, count: 4096)
        var count = 0
        for _ in 0..<4 {
            let needed = proc_listallpids(nil, 0)
            if needed <= 0 { result.tableError = "cannot list processes (errno \(errno))"; return result }
            pids = [Int32](repeating: 0, count: Int(needed) + 256)
            let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride))
            if got <= 0 { result.tableError = "cannot read the process table (errno \(errno))"; return result }
            count = Int(got)
            if count < pids.count { break }
        }
        let me = getuid()
        for pid in pids.prefix(count) where pid > 0 && !ignoring.contains(pid) {
            // The owner comes from sysctl, which answers for every process (proc_pidinfo is refused for other users' processes).
            let owner = ownerAndState(pid)
            if owner.gone { continue }
            if owner.zombie { continue }
            let blocking = owner.uid == nil || owner.uid == me
            if unreadable.contains(pid) { result.gaps.append(Gap(pid: pid, reason: "forced unreadable", blocking: true)); continue }
            var fds: [proc_fdinfo] = []
            var capacity = 128
            var failed: Int32 = 0
            var gone = false
            while true {
                var buf = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
                errno = 0
                let n = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &buf, Int32(capacity * MemoryLayout<proc_fdinfo>.stride))
                if n < 0 || (n == 0 && errno != 0) { if errno == ESRCH { gone = true } else { failed = errno }; break }
                let used = Int(n) / MemoryLayout<proc_fdinfo>.stride
                if used < capacity { fds = Array(buf[0..<used]); break }
                capacity *= 2
            }
            if gone { continue }
            if failed != 0 {
                result.gaps.append(Gap(pid: pid, reason: "cannot list open files (errno \(failed))", blocking: blocking))
                continue
            }
            result.inspected += 1
            var command: String? = nil
            func name() -> String {
                if let c = command { return c }
                var nb = [CChar](repeating: 0, count: 64)
                _ = proc_name(pid, &nb, 64)
                command = String(cString: nb); return command!
            }
            for f in fds {
                switch f.proc_fdtype {
                case UInt32(PROX_FDTYPE_VNODE) where disk != nil:
                    var vp = vnode_fdinfowithpath()
                    let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                    guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDVNODEPATHINFO, &vp, size) == size else { continue }
                    let st = vp.pvip.vip_vi.vi_stat
                    if st.vst_dev == disk!.dev && st.vst_ino == disk!.ino {
                        result.disk.append(FileHolder(pid: pid, fd: f.proc_fd, writable: vp.pfi.fi_openflags & UInt32(FWRITE) != 0, flock: vp.pfi.fi_openflags & 0x4000 != 0 /* FHASLOCK */, command: name()))
                    }
                case UInt32(PROX_FDTYPE_SOCKET) where !wanted.isEmpty:
                    var si = socket_fdinfo()
                    let size = Int32(MemoryLayout<socket_fdinfo>.size)
                    guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDSOCKETINFO, &si, size) == size, si.psi.soi_family == AF_UNIX else { continue }
                    let bound: String = withUnsafeBytes(of: &si.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path) { raw in
                        String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
                    }
                    if !bound.isEmpty, wanted.contains(canonical(bound)) {
                        result.sockets.append(SocketOwner(pid: pid, fd: f.proc_fd, path: bound, command: name()))
                    }
                default: break
                }
            }
        }
        return result
    }
}
