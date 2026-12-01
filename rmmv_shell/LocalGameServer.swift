import Foundation
import Darwin

final class LocalGameServer {
    private let wwwRoot: URL
    private let defaultSaveRoot: URL
    private let userSaveRoot: URL

    private var listenFD: Int32 = -1
    private var isRunning = false
    private let acceptQueue = DispatchQueue(label: "com.iosport.ayuurei.accept", qos: .userInteractive)
    private let clientQueue = DispatchQueue(label: "com.iosport.ayuurei.client", qos: .userInteractive, attributes: .concurrent)
    private let saveLock = NSLock()

    private(set) var port: UInt16 = 0

    init(wwwRoot: URL, defaultSaveRoot: URL) {
        self.wwwRoot = wwwRoot.standardizedFileURL
        self.defaultSaveRoot = defaultSaveRoot.standardizedFileURL
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.userSaveRoot = docs.appendingPathComponent("save", isDirectory: true).standardizedFileURL
        seedDefaultSavesIfNeeded(forceOverwrite: false)
    }

    deinit {
        stop()
    }

    @discardableResult
    func seedDefaultSavesIfNeeded(forceOverwrite: Bool) -> Int {
        saveLock.lock()
        defer { saveLock.unlock() }

        let fm = FileManager.default
        try? fm.createDirectory(at: userSaveRoot, withIntermediateDirectories: true)

        let marker = userSaveRoot.appendingPathComponent(".seeded_ending2_v1")
        if !forceOverwrite && fm.fileExists(atPath: marker.path) {
            return 0
        }

        guard fm.fileExists(atPath: defaultSaveRoot.path),
              let items = try? fm.contentsOfDirectory(at: defaultSaveRoot, includingPropertiesForKeys: nil) else {
            return 0
        }

        var copied = 0
        for src in items where src.pathExtension.lowercased() == "rpgsave" {
            let dst = userSaveRoot.appendingPathComponent(src.lastPathComponent)
            if forceOverwrite || !fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
                do {
                    try fm.copyItem(at: src, to: dst)
                    copied += 1
                } catch {
                    NSLog("[LocalGameServer] Failed copying save \(src.lastPathComponent): \(error)")
                }
            }
        }
        try? Data("seeded\n".utf8).write(to: marker, options: .atomic)
        NSLog("[LocalGameServer] Seeded \(copied) Ending-2 save files into Documents/save/ (force=\(forceOverwrite))")
        return copied
    }

    func start() throws -> UInt16 {
        if isRunning && port > 0 { return port }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LocalGameServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // Ephemeral available port
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "LocalGameServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "bind() failed"])
        }

        guard Darwin.listen(fd, 128) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "LocalGameServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "listen() failed"])
        }

        var assigned = sockaddr_in()
        var assignedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &assignedLen)
            }
        }
        guard nameRes == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "LocalGameServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "getsockname() failed"])
        }

        self.port = UInt16(bigEndian: assigned.sin_port)
        self.listenFD = fd
        self.isRunning = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
        NSLog("[LocalGameServer] Listening on http://127.0.0.1:\(self.port)/")
        return self.port
    }

    func stop() {
        isRunning = false
        if listenFD >= 0 {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            listenFD = -1
        }
    }

    private func acceptLoop() {
        while isRunning && listenFD >= 0 {
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if !isRunning { break }
                if errno == EINTR { continue }
                usleep(5000)
                continue
            }
            var yes: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let request = readHTTPRequest(fd: fd) else { return }

        if request.path.hasPrefix("/__save/") {
            handleSaveAPI(fd: fd, req: request)
            return
        }

        handleStaticFile(fd: fd, req: request)
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private func readHTTPRequest(fd: Int32) -> HTTPRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        let separator = Data([13, 10, 13, 10]) // \r\n\r\n
        var headerEndRange: Range<Data.Index>? = nil

        while headerEndRange == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            headerEndRange = buffer.range(of: separator)
            if buffer.count > 1_048_576 && headerEndRange == nil { return nil }
        }

        guard let range = headerEndRange else { return nil }
        let headerData = buffer[..<range.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        var body = Data(buffer[range.upperBound...])
        while body.count < contentLength {
            let need = min(chunk.count, contentLength - body.count)
            let n = Darwin.recv(fd, &chunk, need, 0)
            if n <= 0 { break }
            body.append(contentsOf: chunk[0..<n])
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        // Parse path & query
        var pathPart = rawTarget
        var queryDict: [String: String] = [:]
        if let qIdx = rawTarget.firstIndex(of: "?") {
            pathPart = String(rawTarget[..<qIdx])
            let qStr = String(rawTarget[rawTarget.index(after: qIdx)...])
            for pair in qStr.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let v = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                queryDict[k] = v
            }
        }
        let decodedPath = pathPart.removingPercentEncoding ?? pathPart
        return HTTPRequest(method: method, path: decodedPath, query: queryDict, headers: headers, body: body)
    }

    private func sanitizeSaveName(_ name: String?) -> String? {
        guard let name = name, !name.isEmpty, name.count <= 64 else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-")
        guard name.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              !name.contains(".."),
              !name.hasPrefix(".") else {
            return nil
        }
        return name
    }

    private func handleSaveAPI(fd: Int32, req: HTTPRequest) {
        let fm = FileManager.default
        if req.path == "/__save/list" {
            saveLock.lock()
            let files = (try? fm.contentsOfDirectory(atPath: userSaveRoot.path))?
                .filter { $0.hasSuffix(".rpgsave") }
                .sorted() ?? []
            saveLock.unlock()
            let jsonData = (try? JSONSerialization.data(withJSONObject: files)) ?? Data("[]".utf8)
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json; charset=utf-8", body: jsonData)
            return
        }

        if req.path == "/__save/restore_default" && req.method == "POST" {
            let count = seedDefaultSavesIfNeeded(forceOverwrite: true)
            sendResponse(fd: fd, status: "200 OK", contentType: "text/plain; charset=utf-8", body: Data("\(count)".utf8))
            return
        }

        guard let name = sanitizeSaveName(req.query["name"]) else {
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "text/plain", body: Data("Invalid save name".utf8))
            return
        }
        let fileURL = userSaveRoot.appendingPathComponent(name)

        switch req.path {
        case "/__save/exists":
            saveLock.lock()
            let exists = fm.fileExists(atPath: fileURL.path)
            saveLock.unlock()
            sendResponse(fd: fd, status: "200 OK", contentType: "text/plain", body: Data((exists ? "1" : "0").utf8))

        case "/__save/read":
            saveLock.lock()
            let data = try? Data(contentsOf: fileURL)
            saveLock.unlock()
            if let data = data {
                sendResponse(fd: fd, status: "200 OK", contentType: "text/plain; charset=utf-8", body: data)
            } else {
                sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data())
            }

        case "/__save/write":
            saveLock.lock()
            try? fm.createDirectory(at: userSaveRoot, withIntermediateDirectories: true)
            let ok: Bool
            do {
                try req.body.write(to: fileURL, options: .atomic)
                ok = true
            } catch {
                NSLog("[LocalGameServer] Save write failed \(name): \(error)")
                ok = false
            }
            saveLock.unlock()
            if ok {
                sendResponse(fd: fd, status: "200 OK", contentType: "text/plain", body: Data("OK".utf8))
            } else {
                sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "text/plain", body: Data("Write failed".utf8))
            }

        case "/__save/delete":
            saveLock.lock()
            try? fm.removeItem(at: fileURL)
            saveLock.unlock()
            sendResponse(fd: fd, status: "200 OK", contentType: "text/plain", body: Data("OK".utf8))

        default:
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Unknown API".utf8))
        }
    }

    private func handleStaticFile(fd: Int32, req: HTTPRequest) {
        var relPath = req.path
        if relPath == "/" || relPath.isEmpty { relPath = "/index.html" }
        while relPath.hasPrefix("/") { relPath.removeFirst() }

        let targetURL = wwwRoot.appendingPathComponent(relPath).standardizedFileURL
        guard targetURL.path.hasPrefix(wwwRoot.path) else {
            sendResponse(fd: fd, status: "403 Forbidden", contentType: "text/plain", body: Data("Forbidden".utf8))
            return
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), !isDir.boolValue else {
            sendResponse(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8))
            return
        }

        guard let attrs = try? fm.attributesOfItem(atPath: targetURL.path),
              let fileSizeNum = attrs[.size] as? NSNumber else {
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "text/plain", body: Data())
            return
        }
        let fileSize = fileSizeNum.int64Value
        let mime = mimeType(for: targetURL.pathExtension.lowercased())

        var start: Int64 = 0
        var end: Int64 = max(0, fileSize - 1)
        var isPartial = false

        if let rangeHeader = req.headers["range"], rangeHeader.hasPrefix("bytes=") {
            let spec = String(rangeHeader.dropFirst(6)).split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if !bounds[0].isEmpty, let s = Int64(bounds[0]) {
                    start = s
                    if !bounds[1].isEmpty, let e = Int64(bounds[1]) {
                        end = min(e, max(0, fileSize - 1))
                    } else {
                        end = max(0, fileSize - 1)
                    }
                    isPartial = true
                } else if !bounds[1].isEmpty, let suffix = Int64(bounds[1]) {
                    start = max(0, fileSize - suffix)
                    end = max(0, fileSize - 1)
                    isPartial = true
                }
            }
        }

        if isPartial && (start >= fileSize || start > end) {
            let hdr = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(fileSize)\r\nConnection: close\r\n\r\n"
            sendAll(fd: fd, data: Data(hdr.utf8))
            return
        }

        let contentLen = fileSize == 0 ? 0 : (end - start + 1)
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(mime)\r\n"
        header += "Content-Length: \(contentLen)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        if isPartial {
            header += "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n"
        }
        header += "Cache-Control: no-cache\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Connection: close\r\n\r\n"

        guard sendAll(fd: fd, data: Data(header.utf8)) else { return }
        if req.method == "HEAD" || contentLen == 0 { return }

        guard let fh = try? FileHandle(forReadingFrom: targetURL) else { return }
        defer { try? fh.close() }
        if start > 0 {
            try? fh.seek(toOffset: UInt64(start))
        }

        var remaining = contentLen
        let chunkSize = 65536
        while remaining > 0 {
            let toRead = Int(min(Int64(chunkSize), remaining))
            let data = fh.readData(ofLength: toRead)
            if data.isEmpty { break }
            if !sendAll(fd: fd, data: data) { break }
            remaining -= Int64(data.count)
        }
    }

    private func sendResponse(fd: Int32, status: String, contentType: String, body: Data) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Connection: close\r\n\r\n"
        _ = sendAll(fd: fd, data: Data(header.utf8))
        if !body.isEmpty {
            _ = sendAll(fd: fd, data: body)
        }
    }

    private func sendAll(fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var totalSent = 0
            while totalSent < data.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if sent <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                totalSent += sent
            }
            return true
        }
    }

    private func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "ogg": return "audio/ogg"
        case "wav": return "audio/wav"
        case "mp4": return "video/mp4"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}
