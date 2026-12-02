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
    struct Gap: Equatable { let pid: Int32; let command: String; let reason: String; let blocking: Bool }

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


    private static func ownerAndState(_ pid: Int32) -> (uid: UInt32?, zombie: Bool, gone: Bool, command: String) {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let rc = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        if rc != 0 { return (nil, false, errno == ESRCH, "") }
        if size == 0 { return (nil, false, true, "") }
        let name = withUnsafeBytes(of: &info.kp_proc.p_comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return (info.kp_eproc.e_ucred.cr_uid, info.kp_proc.p_stat == 5 /* SZOMB */, false, name)
    }

    /// An operator's explicit, per-run acknowledgement that specific processes which cannot be inspected are unrelated to Harpoon
    /// (HARPOON_OWNERSHIP_ACKNOWLEDGE_UNINSPECTABLE_PIDS=123,456). It is the only way past an incomplete scan, it names pids rather than
    /// switching the check off, and a process that CAN be inspected is never affected by it.
    static let acknowledgeVariable = "HARPOON_OWNERSHIP_ACKNOWLEDGE_UNINSPECTABLE_PIDS"
    static func acknowledged(from text: String?) -> Set<Int32> {
        Set((text ?? "").split(separator: ",").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 > 1 })
    }
    static func acknowledgedFromEnvironment() -> Set<Int32> { acknowledged(from: ProcessInfo.processInfo.environment[acknowledgeVariable]) }

    /// `unreadable` is a test seam: those pids are treated as if the kernel refused to list their files.
    static func run(disk: Identity?, socketPaths: [String], ignoring: Set<Int32> = [getpid()], unreadable: Set<Int32> = [], acknowledged: Set<Int32> = acknowledgedFromEnvironment()) -> Result {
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
            var owner = ownerAndState(pid)
            if owner.gone || owner.zombie { continue }
            func gap(_ reason: String, blocks: Bool = true) {
                let wouldBlock = blocks && (owner.uid == nil || owner.uid == me)
                let ack = wouldBlock && acknowledged.contains(pid)
                result.gaps.append(Gap(pid: pid, command: owner.command, reason: reason + (ack ? " (acknowledged by the operator)" : ""), blocking: wouldBlock && !ack))
            }
            if unreadable.contains(pid) { gap("forced unreadable"); continue }
            func list() -> (fds: [proc_fdinfo], failed: Int32, gone: Bool) {
                var capacity = 128
                while true {
                    var buf = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
                    errno = 0
                    let n = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &buf, Int32(capacity * MemoryLayout<proc_fdinfo>.stride))
                    if n < 0 || (n == 0 && errno != 0) { return ([], errno == ESRCH ? 0 : errno, errno == ESRCH) }
                    let used = Int(n) / MemoryLayout<proc_fdinfo>.stride
                    if used < capacity { return (Array(buf[0..<used]), 0, false) }
                    capacity *= 2
                }
            }
            var listed = list()
            // A process that is exiting can fail between the table read and the inspection: look again before calling it a gap. Only where
            // a failure could BLOCK (this user's, or an unknown owner's): other users' processes always fail with EPERM (hundreds of them on
            // an ordinary Mac), are tolerated, and must not each cost a delay.
            if listed.failed != 0 && (owner.uid == nil || owner.uid == me) {
                usleep(20_000)
                owner = ownerAndState(pid)
                if owner.gone || owner.zombie { continue }
                listed = list()
            }
            if listed.gone { continue }
            if listed.failed != 0 { gap("cannot list open files (errno \(listed.failed))"); continue }
            let fds = listed.fds
            result.inspected += 1
            var command: String? = nil
            func name() -> String {
                if let c = command { return c }
                var nb = [CChar](repeating: 0, count: 64)
                _ = proc_name(pid, &nb, 64)
                command = String(cString: nb); return command!
            }
            // A descriptor that closed meanwhile is normal; one whose details are refused is recorded as a (tolerated) gap, not "not a match".
            var unreadableFd: Int32 = 0
            func noteUnreadable(_ e: Int32) { if e != 0 && e != EBADF && e != ESRCH && e != ENOENT && unreadableFd == 0 { unreadableFd = e } }
            for f in fds {
                switch f.proc_fdtype {
                case UInt32(PROX_FDTYPE_VNODE) where disk != nil:
                    var vp = vnode_fdinfowithpath()
                    let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                    errno = 0
                    guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDVNODEPATHINFO, &vp, size) == size else { noteUnreadable(errno); continue }
                    let st = vp.pvip.vip_vi.vi_stat
                    if st.vst_dev == disk!.dev && st.vst_ino == disk!.ino {
                        result.disk.append(FileHolder(pid: pid, fd: f.proc_fd, writable: vp.pfi.fi_openflags & UInt32(FWRITE) != 0, flock: vp.pfi.fi_openflags & 0x4000 != 0 /* FHASLOCK */, command: name()))
                    }
                case UInt32(PROX_FDTYPE_SOCKET) where !wanted.isEmpty:
                    var si = socket_fdinfo()
                    let size = Int32(MemoryLayout<socket_fdinfo>.size)
                    errno = 0
                    guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDSOCKETINFO, &si, size) == size else { noteUnreadable(errno); continue }
                    guard si.psi.soi_family == AF_UNIX else { continue }
                    let bound: String = withUnsafeBytes(of: &si.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path) { raw in
                        String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
                    }
                    if !bound.isEmpty, wanted.contains(canonical(bound)) {
                        result.sockets.append(SocketOwner(pid: pid, fd: f.proc_fd, path: bound, command: name()))
                    }
                default: break
                }
            }
            // Recorded and named, but NOT blocking: on an ordinary Mac several of this user's own system agents (lsd, routined, dmd, ...)
            // each have one descriptor the kernel will not describe (EPERM) although the process's descriptor LIST is readable. Treating that
            // as incomplete would refuse every start, forever. A process whose descriptor list cannot be read at all is a different case and
            // does block (above): nothing about it is known.
            if unreadableFd != 0 { gap("cannot read a descriptor (errno \(unreadableFd))", blocks: false) }
        }
        return result
    }
}
