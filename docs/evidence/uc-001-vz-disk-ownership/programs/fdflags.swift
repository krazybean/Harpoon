import Foundation
import Darwin
// usage: fl <pid> [minBytes]  -- prints large regular-file fds with their open-flag word and whether FHASLOCK (0x4000) is set
let pid = Int32(CommandLine.arguments[1])!
let minBytes = Int64(CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "1048576")!
var buf = [proc_fdinfo](repeating: proc_fdinfo(), count: 4096)
let n = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &buf, Int32(buf.count * MemoryLayout<proc_fdinfo>.stride))
if n <= 0 { print("cannot list fds errno=\(errno)"); exit(1) }
var nb = [CChar](repeating: 0, count: 64); _ = proc_name(pid, &nb, 64)
print("pid \(pid) (\(String(cString: nb))): \(Int(n) / MemoryLayout<proc_fdinfo>.stride) fds")
for f in buf.prefix(Int(n) / MemoryLayout<proc_fdinfo>.stride) where f.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
    var vp = vnode_fdinfowithpath(); let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
    guard proc_pidfdinfo(pid, f.proc_fd, PROC_PIDFDVNODEPATHINFO, &vp, size) == size else { continue }
    let st = vp.pvip.vip_vi.vi_stat
    guard (st.vst_mode & UInt16(S_IFMT)) == UInt16(S_IFREG), Int64(st.vst_size) >= minBytes else { continue }
    let flags = vp.pfi.fi_openflags
    let ext = (withUnsafeBytes(of: vp.pvip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) } as NSString).pathExtension
    print(String(format: "  fd %d  size=%lld  ext=.%@  openflags=0x%x  FHASLOCK=%@  rw=%@", f.proc_fd, Int64(st.vst_size), ext, flags, flags & 0x4000 != 0 ? "YES" : "no", flags & 2 != 0 ? "w" : "r"))
}

// verification: comment only
