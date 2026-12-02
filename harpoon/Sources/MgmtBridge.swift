import Foundation
import Virtualization

extension BridgeSet {
// MARK: - Management channel (Stage 3A) vsock 2377, unix 0600, no TCP, no SSH
func startMgmtBridge() -> Bool {
    guard vsockDevice != nil else { log("HARPOON_MGMT_BRIDGE_SKIP no vsock"); return true }
    switch SocketRemoval.removeStale(path: config.mgmtSocketPath, ownership: activeOwnership) {
    case .absent: break
    case .removed: log("HARPOON_STALE_CLEANUP removed stale \(config.mgmtSocketPath) (ownership proven)")
    case .refused(let why):
        log("HARPOON_SOCKET_STALE_REFUSED path=\(config.mgmtSocketPath) reason=\(why)")
        return false
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { log("HARPOON_MGMT_FAILED socket \(String(cString:strerror(errno)))"); return false }
    mgmtListenerFd = fd
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    memset(&addr.sun_path, 0, MemoryLayout.size(ofValue: addr.sun_path))
    _ = config.mgmtSocketPath.withCString { src in withUnsafeMutablePointer(to: &addr.sun_path) { dst in strncpy(UnsafeMutableRawPointer(dst).assumingMemoryBound(to: CChar.self), src, MemoryLayout.size(ofValue: dst.pointee)-1) } }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let br = withUnsafePointer(to: addr) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in Darwin.bind(fd, sp, len) } }
    guard br == 0 else {
        if errno == EADDRINUSE { log("HARPOON_ALREADY_RUNNING mgmt bind \(config.mgmtSocketPath) \(String(cString:strerror(errno)))") } else { log("HARPOON_MGMT_FAILED bind \(String(cString:strerror(errno)))") }
        close(fd); mgmtListenerFd = -1; return false
    }
    guard chmod(config.mgmtSocketPath, 0o600) == 0 else {
        log("HARPOON_MGMT_FAILED chmod 0600 \(String(cString:strerror(errno)))")
        try? FileManager.default.removeItem(atPath: config.mgmtSocketPath)
        close(fd); mgmtListenerFd = -1; return false
    }
    var socketStat = stat()
    guard stat(config.mgmtSocketPath, &socketStat) == 0 && (socketStat.st_mode & 0o777) == 0o600 else {
        log("HARPOON_MGMT_FAILED socket mode is not 0600")
        try? FileManager.default.removeItem(atPath: config.mgmtSocketPath)
        close(fd); mgmtListenerFd = -1; return false
    }
    guard listen(fd, 16) == 0 else { log("HARPOON_MGMT_FAILED listen \(String(cString:strerror(errno)))"); close(fd); mgmtListenerFd = -1; return false }
    ownsMgmtSocket = true
    log("HARPOON_MGMT_LISTENING \(config.mgmtSocketPath) 0600 -> vsock:\(config.mgmtVsockPort)")
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    var nextId = 0
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    mgmtListenerSource = source
    source.setEventHandler { [weak self] in
        guard let self = self else { return }
        while true {
            var ca = sockaddr_un()
            var cl: socklen_t = socklen_t(MemoryLayout<sockaddr_un>.size)
            let cfd = withUnsafeMutablePointer(to: &ca) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in accept(fd, sp, &cl) } }
            if cfd < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                self.log("HARPOON_MGMT_ACCEPT_FAILED \(String(cString:strerror(errno)))")
                // out of descriptors: a level-triggered listener would fire again at once and spin; pause it briefly instead
                if acceptShouldBackOff(errno) { source.suspend(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { source.resume() } }
                break
            }
            let bid = nextId; nextId += 1
            self.logTrace("HARPOON_MGMT_ACCEPT \(bid) fd=\(cfd)")
            guard self.mgmtSlots.acquire() else {
                self.log("HARPOON_MGMT_BUSY \(bid) \(self.mgmtSlots.live) connections already open (limit \(self.mgmtSlots.limits.maxPairs)); closing")
                close(cfd); continue
            }
            guard let dev = self.vsockDevice else { self.log("HARPOON_MGMT_CLOSE \(bid) vsock not ready"); close(cfd); self.mgmtSlots.release(); continue }
            guard vsockHealth.allow() else { self.log("HARPOON_MGMT_CLOSE \(bid) guest vsock unavailable (recent connects failed); not connecting"); close(cfd); self.mgmtSlots.release(); continue }
            // Resolved exactly once: by the guest's answer or by the timeout, so a connect that never answers cannot hold the client open.
            let pending = PendingConnect()
            DispatchQueue.main.asyncAfter(deadline: .now() + self.mgmtSlots.limits.connectTimeoutSeconds) {
                if pending.claim() { vsockHealth.failed(); self.log("HARPOON_MGMT_CLOSE \(bid) vsock connect timed out"); close(cfd); self.mgmtSlots.release() }
            }
            dev.connect(toPort: self.config.mgmtVsockPort) { result in
                guard pending.claim() else { if case .success(let late) = result { vsockHealth.succeeded(); late.close() }; return }
                switch result {
                case .failure(let e):
                    vsockHealth.failed()
                    self.log("HARPOON_MGMT_VSOCK_CONNECT_FAILURE \(bid) port \(self.config.mgmtVsockPort) error \(e)")
                    self.log("HARPOON_MGMT_CLOSE \(bid) vsock connect failed")
                    close(cfd); self.mgmtSlots.release()
                case .success(let conn):
                    vsockHealth.succeeded()
                    self.logTrace("HARPOON_MGMT_VSOCK_CONNECTED \(bid) vsockFd=\(conn.fileDescriptor) clientFd=\(cfd)")
                    // vsock <-> unix pipe; BridgePair owns both descriptors until both sources are cancelled
                    BridgePair(id: bid, tag: "HARPOON_MGMT", clientFd: cfd, peerFd: conn.fileDescriptor, slots: self.mgmtSlots, log: self.log, closePeer: { conn.close() }).start()
                }
            }
        }
    }
    source.setCancelHandler { close(fd) }
    source.resume()
    return true
}

// M4: HTTP-aware first-request translation for host bind mounts
struct TranslateResult { let foundRequest: Bool; let translated: Bool }
func translateFirstRequestIfNeeded(clientFd: Int32, vsockFd: Int32, bid: Int) -> TranslateResult {
    // Root cause fix: clientFd may be O_NONBLOCK (listener is non-blocking), so a plain read returns
    // EAGAIN immediately before Docker has written. Capture and temporarily clear O_NONBLOCK, then
    // apply bounded SO_RCVTIMEO; restore on every exit via defer/helper.
    let originalFlags = fcntl(clientFd, F_GETFL, 0)
    var temporaryFlags = originalFlags
    if originalFlags >= 0 {
        temporaryFlags = originalFlags & ~O_NONBLOCK
        _ = fcntl(clientFd, F_SETFL, temporaryFlags)
    }
    logTrace("HARPOON_TRANSLATION_CLIENT_FLAGS original=\(originalFlags) temporary=\(temporaryFlags)")
    // set 2s recv timeout for initial HTTP read to avoid blocking forever on non-HTTP or idle
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    // small helper to restore flags/timeout on every path
    func restore() {
        if originalFlags >= 0 { _ = fcntl(clientFd, F_SETFL, originalFlags) }
        var tvZero = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &tvZero, socklen_t(MemoryLayout<timeval>.size))
    }
    defer { restore() }
    var buffer = Data()
    var foundRequest = false
    var translated = false
    let start = Date()
    while Date().timeIntervalSince(start) < 2.5 {
        var tmp = [UInt8](repeating: 0, count: 8192)
        let n = tmp.withUnsafeMutableBytes { ptr in read(clientFd, ptr.baseAddress!, ptr.count) }
        if n > 0 {
            buffer.append(contentsOf: tmp[0..<n])
            // check if we have complete headers
            if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                // parse headers
                guard let headerStr = String(data: buffer.subdata(in: 0..<headerEnd.upperBound), encoding: .utf8) else {
                    // binary, not HTTP — forward as-is and fallback
                    break
                }
                let lines = headerStr.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else { break }
                logTrace("HARPOON_TRANSLATION_REQUEST \(requestLine)")
                let isCreate = requestLine.contains("containers/create") && requestLine.hasPrefix("POST")
                var contentLength: Int? = nil
                var isChunked = false
                for l in lines {
                    let lower = l.lowercased()
                    if lower.hasPrefix("content-length:") {
                        let v = l.components(separatedBy: ":").last?.trimmingCharacters(in: .whitespaces) ?? ""
                        contentLength = Int(v)
                    }
                    if lower.contains("transfer-encoding: chunked") { isChunked = true }
                }
                let headerLen = headerEnd.upperBound
                let bodyStart = headerLen
                let availableBody = buffer.count - bodyStart
                var bodyComplete = false
                var bodyData: Data? = nil
                if isChunked {
                    // for chunked, we don't attempt translation — just forward as-is when we have some body? fallback to transparent
                    // wait a bit more for body then break to forward
                    if availableBody > 0 || Date().timeIntervalSince(start) > 1.0 {
                        bodyComplete = true
                        bodyData = buffer.subdata(in: bodyStart..<buffer.count)
                    }
                } else if let cl = contentLength {
                    if availableBody >= cl {
                        bodyComplete = true
                        bodyData = buffer.subdata(in: bodyStart..<(bodyStart+cl))
                        // there may be extra data beyond body (pipelined next request) — keep it as leftover
                    } else {
                        // need more body
                        continue
                    }
                } else {
                    // no body (GET etc)
                    bodyComplete = true
                    bodyData = Data()
                }
                if bodyComplete {
                    foundRequest = true
                    var outData: Data
                    var newHeaderStr = headerStr
                    var willTranslate = false
                    if isCreate, let body = bodyData, body.count > 0, !isChunked {
                        if let translatedBody = translator.translateCreateBody(body) {
                            // update Content-Length
                            translated = true
                            willTranslate = true
                            let newLen = translatedBody.count
                            // replace Content-Length header
                            var newLines: [String] = []
                            var replaced = false
                            for l in lines {
                                if l.lowercased().hasPrefix("content-length:") {
                                    newLines.append("Content-Length: \(newLen)")
                                    replaced = true
                                } else {
                                    newLines.append(l)
                                }
                            }
                            if !replaced && newLen > 0 {
                                // insert before blank line
                                newLines.insert("Content-Length: \(newLen)", at: newLines.count - 1)
                            }
                            newHeaderStr = newLines.joined(separator: "\r\n")
                            outData = Data(newHeaderStr.utf8) + translatedBody
                            // if there was extra data beyond body (pipelined), append it
                            let extraStart = bodyStart + (contentLength ?? 0)
                            if buffer.count > extraStart {
                                outData.append(buffer.subdata(in: extraStart..<buffer.count))
                            }
                        } else {
                            // no translation needed, forward original
                            outData = buffer
                        }
                    } else {
                        outData = buffer
                    }
                    if willTranslate {
                        logTrace("HARPOON_TRANSLATION_APPLIED \(bid)")
                    } else {
                        logTrace("HARPOON_TRANSLATION_NO_CHANGE \(bid)")
                    }
                    // write transformed or original request to vsock
                    var off = 0
                    let total = outData.count
                    while off < total {
                        let w = outData.withUnsafeBytes { ptr in write(vsockFd, ptr.baseAddress!.advanced(by: off), total - off) }
                        if w > 0 { off += Int(w); continue }
                        if w < 0 && errno == EINTR { continue }
                        if w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { usleep(1000); continue }
                        self.log("BRIDGE_TRANSLATION_WRITE_FAIL \(bid) \(String(cString:strerror(errno)))")
                        break
                    }
                    return TranslateResult(foundRequest: true, translated: translated)
                }
            }
            // if buffer grows large without completing headers, fallback
            if buffer.count > 128*1024 {
                break
            }
        } else if n == 0 {
            // client EOF before request complete
            log("HARPOON_TRANSLATION_FALLBACK client EOF before request")
            break
        } else {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                // timeout or no data yet
                if buffer.isEmpty {
                    // no data within 2s, fallback
                    log("HARPOON_TRANSLATION_FALLBACK no HTTP request buffered")
                    break
                }
                // check if we have headers but need more body, continue loop
                // if timeout and we have partial, forward as-is
                if Date().timeIntervalSince(start) > 2.0 {
                    break
                }
                usleep(10000)
                continue
            }
            if errno == EINTR { continue }
            // other error
            break
        }
    }
    // fallback: if we buffered some data but didn't complete HTTP, forward it as-is
    if !buffer.isEmpty {
        var off = 0
        while off < buffer.count {
            let w = buffer.withUnsafeBytes { ptr in write(vsockFd, ptr.baseAddress!.advanced(by: off), buffer.count - off) }
            if w > 0 { off += Int(w); continue }
            if w < 0 && errno == EINTR { continue }
            if w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { usleep(1000); continue }
            break
        }
        foundRequest = false
    }
    if !foundRequest {
        let reason = buffer.isEmpty ? "no HTTP request buffered" : "incomplete HTTP request fallback"
        log("HARPOON_TRANSLATION_FALLBACK \(reason)")
    }
    return TranslateResult(foundRequest: foundRequest, translated: translated)
}

}
