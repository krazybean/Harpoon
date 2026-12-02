import Foundation
import Virtualization

extension BridgeSet {
// MARK: - Unix bridge

@discardableResult
func startUnixBridge() -> Bool {
    // A leftover node is removed only with proven ownership of the namespace and endpoint (SocketRemoval); a failed connection is never enough.
    switch SocketRemoval.removeStale(path: config.dockerSocketPath, ownership: activeOwnership) {
    case .absent: break
    case .removed: log("HARPOON_STALE_CLEANUP removed stale \(config.dockerSocketPath) (ownership proven)")
    case .refused(let why):
        log("HARPOON_SOCKET_STALE_REFUSED path=\(config.dockerSocketPath) reason=\(why)")
        return false
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        let error = String(cString: strerror(errno))
        recordRuntimeFailure(RuntimeFailure(category: "bridge_unavailable", message: "The Docker bridge could not be created.", source: "Harpoon host bridge", occurredAt: ISO8601DateFormatter().string(from: Date()), underlyingError: error))
        log("HARPOON_BRIDGE_FAILURE category=bridge_unavailable stage=socket error=\(error)"); return false
    }
    listenerFd = fd
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    memset(&addr.sun_path, 0, MemoryLayout.size(ofValue: addr.sun_path))
    _ = config.dockerSocketPath.withCString { src in withUnsafeMutablePointer(to: &addr.sun_path) { dst in strncpy(UnsafeMutableRawPointer(dst).assumingMemoryBound(to: CChar.self), src, MemoryLayout.size(ofValue: dst.pointee)-1) } }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let br = withUnsafePointer(to: addr) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in Darwin.bind(fd, sp, len) } }
    guard br == 0 else {
        if errno == EADDRINUSE {
            log("HARPOON_ALREADY_RUNNING bind failed \(config.dockerSocketPath) \(String(cString:strerror(errno)))")
        } else {
            let error = String(cString: strerror(errno))
            recordRuntimeFailure(RuntimeFailure(category: "bridge_unavailable", message: "The Docker bridge could not bind its Unix socket.", source: "Harpoon host bridge", occurredAt: ISO8601DateFormatter().string(from: Date()), underlyingError: error))
            log("HARPOON_BRIDGE_FAILURE category=bridge_unavailable stage=bind error=\(error)")
        }
        close(fd); listenerFd = -1; return false
    }
    guard chmod(config.dockerSocketPath, 0o600) == 0 else {
        let error = String(cString: strerror(errno))
        log("HARPOON_DOCKER_FAILED chmod 0600 \(error)")
        try? FileManager.default.removeItem(atPath: config.dockerSocketPath)
        close(fd); listenerFd = -1; return false
    }
    var socketStat = stat()
    guard stat(config.dockerSocketPath, &socketStat) == 0 && (socketStat.st_mode & 0o777) == 0o600 else {
        log("HARPOON_DOCKER_FAILED socket mode is not 0600")
        try? FileManager.default.removeItem(atPath: config.dockerSocketPath)
        close(fd); listenerFd = -1; return false
    }
    guard listen(fd, 16) == 0 else {
        let error = String(cString: strerror(errno))
        recordRuntimeFailure(RuntimeFailure(category: "bridge_unavailable", message: "The Docker bridge could not start listening.", source: "Harpoon host bridge", occurredAt: ISO8601DateFormatter().string(from: Date()), underlyingError: error))
        log("HARPOON_BRIDGE_FAILURE category=bridge_unavailable stage=listen error=\(error)"); close(fd); listenerFd = -1; return false
    }
    ownsDockerSocket = true
    log("UNIX socket listening at \(config.dockerSocketPath) 0600")
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    var nextId = 0
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    listenerSource = source
    source.setEventHandler { [weak self] in
        guard let self = self else { return }
        while true {
            var ca = sockaddr_un()
            var cl: socklen_t = socklen_t(MemoryLayout<sockaddr_un>.size)
            let cfd = withUnsafeMutablePointer(to: &ca) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in accept(fd, sp, &cl) } }
            if cfd < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                self.log("accept error \(String(cString:strerror(errno)))")
                // out of descriptors: a level-triggered listener would fire again at once and spin; pause it briefly instead
                if acceptShouldBackOff(errno) { source.suspend(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { source.resume() } }
                break
            }
            let bid = nextId; nextId += 1
            self.logTrace("BRIDGE_ACCEPT \(bid) fd=\(cfd)")
            guard self.dockerSlots.acquire() else {
                self.log("BRIDGE_BUSY \(bid) \(self.dockerSlots.live) connections already open (limit \(self.dockerSlots.limits.maxPairs)); closing")
                close(cfd); continue
            }
            guard let dev = self.vsockDevice else { self.log("BRIDGE_CLOSE \(bid) vsock not ready"); close(cfd); self.dockerSlots.release(); continue }
            guard vsockHealth.allow() else { self.log("BRIDGE_CLOSE \(bid) guest vsock unavailable (recent connects failed); not connecting"); close(cfd); self.dockerSlots.release(); continue }
            // Resolved exactly once: by the guest's answer or by the timeout, so a connect that never answers cannot hold the client open.
            let pending = PendingConnect()
            DispatchQueue.main.asyncAfter(deadline: .now() + self.dockerSlots.limits.connectTimeoutSeconds) {
                if pending.claim() { vsockHealth.failed(); self.log("BRIDGE_CLOSE \(bid) vsock connect timed out"); close(cfd); self.dockerSlots.release() }
            }
            dev.connect(toPort: self.config.vsockPort) { result in
                guard pending.claim() else { if case .success(let late) = result { vsockHealth.succeeded(); late.close() }; return }
                switch result {
                case .failure(let e):
                    vsockHealth.failed()
                    self.log("VSOCK_CONNECT_FAILURE port \(self.config.vsockPort) error \(e)")
                    self.log("BRIDGE_CLOSE \(bid) vsock connect failed")
                    close(cfd); self.dockerSlots.release()
                case .success(let conn):
                    vsockHealth.succeeded()
                    let vfd = conn.fileDescriptor
                    self.logTrace("BRIDGE_VSOCK_CONNECTED \(bid) vsockFd=\(vfd) clientFd=\(cfd)")
                    do {
                        // M4 keep-alive streaming HTTP/1.1 parser for host-path translation.
                        // For each complete HTTP request on a keep-alive connection, parse request line + headers,
                        // honor Content-Length, translate POST .../containers/create via HostPathTranslator, otherwise forward verbatim.
                        // Detect Connection: Upgrade / Upgrade: tcp hijack and switch to transparent raw proxy.
                        // vsock->client is transparent and half-close aware; client->vsock is streaming parsed.
                        // BridgePair owns both descriptors and runs every handler below on its one serial queue, so the parser state
                        // (clientBuf, hijacked) needs no locking and closing cannot race.
                        let pair = BridgePair(id: bid, tag: "BRIDGE", clientFd: cfd, peerFd: vfd, slots: self.dockerSlots, log: self.log, closePeer: { conn.close() })
                        var hijacked = false
                        var clientBuf = Data()
                        func writeAllToVsock(_ data: Data) -> Bool { pair.writePeer(data) }
                        // Helper to try to parse and forward as many complete requests as available in clientBuf.
                        // Returns true if buffer was consumed and should continue, false if need more data.
                        func drainClientBuffer() {
                            while true {
                                guard let headerEnd = clientBuf.range(of: Data("\r\n\r\n".utf8)) else { break }
                                guard let headerStr = String(data: clientBuf.subdata(in: 0..<headerEnd.upperBound), encoding: .utf8) else {
                                    // binary without valid UTF8 headers — treat as raw and hijack to transparent
                                    self.logTrace("HARPOON_HTTP_HIJACK \(bid) switching-transparent")
                                    hijacked = true
                                    // flush entire buffer raw
                                    _ = writeAllToVsock(clientBuf)
                                    clientBuf.removeAll()
                                    break
                                }
                                let lines = headerStr.components(separatedBy: "\r\n")
                                guard let requestLine = lines.first, !requestLine.isEmpty else { break }
                                let parts = requestLine.split(separator: " ")
                                let method = parts.count > 0 ? String(parts[0]) : ""
                                let path = parts.count > 1 ? String(parts[1]) : ""
                                self.logTrace("HARPOON_HTTP_REQUEST \(bid) \(method) \(path)")
                                // M5: trigger port sync on container lifecycle API
                                if path.contains("/containers/") && (method == "POST" || method == "DELETE") {
                                    if path.contains("/start") || path.contains("/stop") || path.contains("/restart") || path.contains("/create") || path.contains("/remove") || method == "DELETE" {
                                        self.portManager?.scheduleSync(delayMs: 800)
                                        self.portManager?.scheduleSync(delayMs: 2000)
                                    }
                                }
                                if method == "POST" && path.contains("/containers/create") {
                                    self.portManager?.scheduleSync(delayMs: 1000)
                                }
                                var contentLength: Int? = nil
                                var isChunked = false
                                var isUpgrade = false
                                for l in lines {
                                    let lower = l.lowercased()
                                    if lower.hasPrefix("content-length:") {
                                        let v = l.components(separatedBy: ":").last?.trimmingCharacters(in: .whitespaces) ?? ""
                                        contentLength = Int(v)
                                    }
                                    if lower.contains("transfer-encoding:") && lower.contains("chunked") { isChunked = true }
                                    if lower.hasPrefix("connection:") && lower.contains("upgrade") { isUpgrade = true }
                                    if lower.hasPrefix("upgrade:") && (lower.contains("tcp") || lower.contains("h2c") || lower.contains("hijack")) { isUpgrade = true }
                                }
                                // also catch general upgrade header without tcp keyword
                                let lowerHeader = headerStr.lowercased()
                                if lowerHeader.contains("connection: upgrade") && lowerHeader.contains("upgrade:") { isUpgrade = true }
                                let headerLen = headerEnd.upperBound
                                var bodyLen = 0
                                var needMore = false
                                if isChunked {
                                    // chunked body framing: need to find terminating 0 chunk. Until then wait for more data unless we decide to treat as hijack.
                                    // For containers/create chunked is not expected; still need to frame request boundary.
                                    // Look for terminating sequence \r\n0\r\n\r\n
                                    if let term = clientBuf.range(of: Data("\r\n0\r\n\r\n".utf8), options: [], in: headerLen..<clientBuf.count) {
                                        bodyLen = term.upperBound - headerLen
                                    } else if let term2 = clientBuf.range(of: Data("\n0\n\n".utf8)) {
                                        bodyLen = term2.upperBound - headerLen
                                    } else {
                                        // not yet complete chunked body
                                        if clientBuf.count > 1024*1024 { // avoid unbounded growth, fallback to raw
                                            self.logTrace("HARPOON_HTTP_HIJACK \(bid) switching-transparent")
                                            hijacked = true
                                            _ = writeAllToVsock(clientBuf)
                                            clientBuf.removeAll()
                                            break
                                        }
                                        needMore = true
                                    }
                                } else if let cl = contentLength {
                                    bodyLen = cl
                                    if clientBuf.count < headerLen + bodyLen { needMore = true }
                                } else {
                                    bodyLen = 0
                                }
                                if needMore { break }
                                let totalLen = headerLen + bodyLen
                                if clientBuf.count < totalLen { break }
                                let requestData = clientBuf.subdata(in: 0..<totalLen)
                                let bodyData = bodyLen > 0 ? clientBuf.subdata(in: headerLen..<totalLen) : Data()
                                // hijack detection: after parsing complete request, if upgrade, forward and switch
                                if isUpgrade {
                                    self.logTrace("HARPOON_HTTP_HIJACK \(bid) switching-transparent")
                                    _ = writeAllToVsock(requestData)
                                    clientBuf.removeSubrange(0..<totalLen)
                                    hijacked = true
                                    // flush any remaining buffered data raw (pipelined after hijack is raw stream)
                                    if !clientBuf.isEmpty {
                                        _ = writeAllToVsock(clientBuf)
                                        clientBuf.removeAll()
                                    }
                                    break
                                }
                                // Reject missing sources before Docker can create a directory for a file bind.
                                func firstInvalidHostPath(in data: Data) -> (path: String, reason: String)? {
                                    func issue(_ src: String) -> (path: String, reason: String)? {
                                        guard src.hasPrefix("/") else { return nil }
                                        guard self.translator.translateHostPath(src) != nil else { return (src, "not shared") }
                                        return FileManager.default.fileExists(atPath: src) ? nil : (src, "missing")
                                    }
                                    guard let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return nil }
                                    // HostConfig.Binds
                                    if let hostConfig = json["HostConfig"] as? [String: Any], let binds = hostConfig["Binds"] as? [String] {
                                        for b in binds {
                                            let parts = b.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                                            guard parts.count >= 2 else { continue }
                                            let src = parts[0]
                                            if let found = issue(src) { return found }
                                        }
                                    }
                                    // HostConfig.Mounts (bind only)
                                    if let hostConfig = json["HostConfig"] as? [String: Any], let mounts = hostConfig["Mounts"] as? [[String: Any]] {
                                        for m in mounts {
                                            guard let src = m["Source"] as? String else { continue }
                                            let t = m["Type"] as? String
                                            // only bind mounts are host paths; volume/named mounts are not host paths
                                            if t == nil || t == "bind" {
                                                if let found = issue(src) { return found }
                                            }
                                        }
                                    }
                                    // top-level Mounts
                                    if let mounts = json["Mounts"] as? [[String: Any]] {
                                        for m in mounts {
                                            guard let src = m["Source"] as? String else { continue }
                                            let t = m["Type"] as? String
                                            if t == nil || t == "bind" {
                                                if let found = issue(src) { return found }
                                            }
                                        }
                                    }
                                    // top-level Binds (rare)
                                    if let binds = json["Binds"] as? [String] {
                                        for b in binds {
                                            let parts = b.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                                            guard parts.count >= 2 else { continue }
                                            let src = parts[0]
                                            if let found = issue(src) { return found }
                                        }
                                    }
                                    return nil
                                }
                                let isCreate = method == "POST" && path.contains("containers/create")
                                var outData: Data = requestData
                                if isCreate && bodyLen > 0 && !isChunked {
                                    if let invalid = firstInvalidHostPath(in: bodyData) {
                                        let msg = invalid.reason == "missing" ? "Harpoon: host bind source \"\(invalid.path)\" does not exist; refusing to let Docker create a directory with the wrong type." : "Harpoon: host path \"\(invalid.path)\" is not shared. Supported Harpoon shared roots are /Users and /tmp (/private/tmp). Host path must be under /Users or /tmp to be bind-mounted. Unsupported host path: \(invalid.path)"
                                        let errObj: [String: Any] = ["message": msg]
                                        let errBody = (try? JSONSerialization.data(withJSONObject: errObj, options: [])) ?? Data("{\"message\":\"unsupported host path\"}".utf8)
                                        let errHeader = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nContent-Length: \(errBody.count)\r\n\r\n"
                                        var errData = Data(errHeader.utf8)
                                        errData.append(errBody)
                                        self.log("HARPOON_TRANSLATION_REJECT \(bid) path=\(invalid.path) reason=\(invalid.reason)")
                                        // write error directly to client (Docker CLI)
                                        _ = pair.writeClient(Array(errData))
                                        clientBuf.removeSubrange(0..<totalLen)
                                        // do not forward to vsock; continue to next pipelined request
                                        continue
                                    }
                                    if let translatedBody = self.translator.translateCreateBody(bodyData) {
                                        // rebuild with updated Content-Length
                                        let newLen = translatedBody.count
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
                                            newLines.insert("Content-Length: \(newLen)", at: newLines.count - 1)
                                        }
                                        let newHeaderStr = newLines.joined(separator: "\r\n")
                                        outData = Data(newHeaderStr.utf8) + translatedBody
                                        // preserve any pipelined extra already in clientBuf beyond this request? already handled via totalLen
                                        self.logTrace("HARPOON_TRANSLATION_APPLIED \(bid) \(path)")
                                    }
                                }
                                if !writeAllToVsock(outData) { clientBuf.removeAll(); break }
                                clientBuf.removeSubrange(0..<totalLen)
                                // continue to parse next pipelined request if any
                            }
                        }
                        pair.onClientData = { pair, chunk in
                            if hijacked {
                                // transparent raw forwarding after hijack
                                _ = pair.writePeer(chunk)
                                return
                            }
                            clientBuf.append(contentsOf: chunk)
                            if clientBuf.count > 4*1024*1024 {
                                // safety: avoid unbounded buffer, switch to transparent
                                self.logTrace("HARPOON_HTTP_HIJACK \(bid) switching-transparent")
                                hijacked = true
                                _ = writeAllToVsock(clientBuf)
                                clientBuf.removeAll()
                                return
                            }
                            drainClientBuffer()
                            // if buffer still holds incomplete request, wait for more data (do not forward partial)
                        }
                        pair.start()
                        self.logTrace("BRIDGE_VSOCK_CONNECTED \(bid) proxy start streaming")
                    }
                }
            }
        }
    }
    source.setCancelHandler { close(fd) }
    source.resume()
    return true
}

}
