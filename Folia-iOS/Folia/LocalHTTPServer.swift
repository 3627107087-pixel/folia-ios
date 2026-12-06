import Foundation

/// 极简本地静态 HTTP 服务器。
///
/// 为什么必须有它：
/// WKWebView 用 `file://` 加载时，ES module（`<script type="module">`）、
/// ES module 类型的 Worker、以及 `fetch()` 都会被同源策略挡掉。
/// Folia 的前端三者全都用到，所以必须给它一个真正的 http://127.0.0.1:PORT 源。
///
/// 设计取舍：
/// - 只监听 127.0.0.1，不对外暴露；
/// - 端口从 8731 起自动找空闲端口，避免与其他 App 冲突；
/// - 只读 www/ 目录，并做路径穿越防护。
final class LocalHTTPServer {

    static let shared = LocalHTTPServer()

    private var socketFD: Int32 = -1
    private(set) var port: UInt16 = 0
    private let rootURL: URL
    private let queue = DispatchQueue(label: "folia.httpserver", attributes: .concurrent)

    private init() {
        rootURL = Bundle.main.url(forResource: "www", withExtension: nil)
            ?? Bundle.main.bundleURL.appendingPathComponent("www")
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)/")! }

    // MARK: - 生命周期

    func start() {
        guard socketFD < 0 else { return }
        for candidate in UInt16(8731)...UInt16(8780) {
            if bindAndListen(port: candidate) {
                port = candidate
                acceptLoop()
                NSLog("[Folia] local server on \(baseURL.absoluteString)")
                return
            }
        }
        NSLog("[Folia] local server failed to bind any port")
    }

    func stop() {
        if socketFD >= 0 { close(socketFD); socketFD = -1 }
    }

    // MARK: - 套接字

    private func bindAndListen(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let bound = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            close(fd)
            return false
        }
        socketFD = fd
        return true
    }

    private func acceptLoop() {
        let fd = socketFD
        queue.async { [weak self] in
            guard let self = self else { return }
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                self.queue.async {
                    self.handle(client: client)
                }
            }
        }
    }

    // MARK: - 请求处理

    private func handle(client: Int32) {
        defer { close(client) }

        // 设置读超时，避免慢连接长期占用线程
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let requestLine = readRequestLine(client) else { return }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return respond(client, status: "400 Bad Request", body: Data()) }

        var rawPath = String(parts[1])
        if let q = rawPath.firstIndex(of: "?") { rawPath = String(rawPath[..<q]) }
        rawPath = rawPath.removingPercentEncoding ?? rawPath
        if rawPath.isEmpty || rawPath == "/" { rawPath = "/index.html" }

        // 路径穿越防护：规范化后必须仍在 www 目录内
        let candidate = rootURL.appendingPathComponent(String(rawPath.dropFirst()))
        let normalized = candidate.standardizedFileURL.path
        guard normalized.hasPrefix(rootURL.standardizedFileURL.path) else {
            return respond(client, status: "403 Forbidden", body: Data())
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir) else {
            return respond(client, status: "404 Not Found", body: Data("Not Found".utf8))
        }
        if isDir.boolValue {
            let idx = (normalized as NSString).appendingPathComponent("index.html")
            guard let data = FileManager.default.contents(atPath: idx) else {
                return respond(client, status: "404 Not Found", body: Data())
            }
            return respond(client, status: "200 OK", body: data, mime: "text/html; charset=utf-8")
        }

        guard let data = FileManager.default.contents(atPath: normalized) else {
            return respond(client, status: "404 Not Found", body: Data())
        }
        respond(client, status: "200 OK", body: data, mime: Self.mimeType(for: normalized))
    }

    private func readRequestLine(_ client: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var collected = [UInt8]()
        let terminator = Array("\r\n\r\n".utf8)
        while collected.count < 32 * 1024 {
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { break }
            collected.append(contentsOf: buffer[0..<n])
            // 请求头读全即可（本服务器不处理请求体）
            if collected.count >= terminator.count,
               collected.range(of: terminator) != nil {
                break
            }
        }
        guard let text = String(bytes: collected, encoding: .utf8),
              let firstLine = text.components(separatedBy: "\r\n").first else { return nil }
        return firstLine
    }

    private func respond(_ client: Int32, status: String, body: Data, mime: String = "application/octet-stream") {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(mime)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-cache\r\n"
        // 允许 Worker / module 从同源加载
        header += "Cross-Origin-Opener-Policy: same-origin\r\n"
        header += "Cross-Origin-Embedder-Policy: require-corp\r\n"
        // 本地媒体与 Web Audio 不限制
        header += "Cross-Origin-Resource-Policy: same-origin\r\n"
        header += "Connection: close\r\n\r\n"

        var payload = Data(header.utf8)
        payload.append(body)
        payload.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(client, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private static func mimeType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs":   return "text/javascript; charset=utf-8"
        case "css":         return "text/css; charset=utf-8"
        case "json":        return "application/json; charset=utf-8"
        case "wasm":        return "application/wasm"
        case "png":         return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp":        return "image/webp"
        case "svg":         return "image/svg+xml"
        case "ico":         return "image/x-icon"
        case "woff":        return "font/woff"
        case "woff2":       return "font/woff2"
        case "ttf":         return "font/ttf"
        case "otf":         return "font/otf"
        case "mp3":         return "audio/mpeg"
        case "m4a":         return "audio/mp4"
        case "wav":         return "audio/wav"
        case "flac":        return "audio/flac"
        case "ogg":         return "audio/ogg"
        case "mp4":         return "video/mp4"
        case "webm":        return "video/webm"
        case "txt", "log":  return "text/plain; charset=utf-8"
        default:            return "application/octet-stream"
        }
    }
}
