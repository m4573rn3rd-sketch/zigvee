#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation

/// Configuration for Zigvee's built-in 100% Swift static Web Server.
struct BuiltInWebServerConfig: Equatable {
    var host: String = "0.0.0.0"
    var port: UInt16 = 8080
    var rootDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
}

/// 100% Swift cross-platform (macOS + Linux) HTTP/1.1 static web server for rendering
/// `.html`, `.css`, `.js`, `.svg`, and other web assets cleanly without external dependencies.
final class BuiltInWebServer: @unchecked Sendable {
    let config: BuiltInWebServerConfig
    private let canonicalRootURL: URL
    private let canonicalRootPath: String
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var actualPort: UInt16 = 0
    private let acceptQueue = DispatchQueue(label: "com.zigvee.web.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "com.zigvee.web.client", qos: .userInitiated, attributes: .concurrent)

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    var boundPort: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return actualPort
    }

    var resolvedRootDirectory: URL {
        canonicalRootURL
    }

    init(config: BuiltInWebServerConfig) {
        self.config = config
        let resolved = config.rootDirectory.standardizedFileURL.resolvingSymlinksInPath()
        self.canonicalRootURL = resolved
        self.canonicalRootPath = resolved.path.hasSuffix("/") ? resolved.path : (resolved.path + "/")
    }

    deinit {
        stop()
    }

    func start() throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonicalRootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(
                domain: "BuiltInWebServer",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Web root directory does not exist: \(canonicalRootURL.path)"]
            )
        }

        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }

        // Ignore SIGPIPE so disconnecting HTTP clients never terminate the server process
        signal(SIGPIPE, SIG_IGN)

        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #else
        let sockType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, sockType, 0)
        guard fd >= 0 else {
            stateLock.unlock()
            throw NSError(
                domain: "BuiltInWebServer",
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Failed to create server socket (errno \(errno))."]
            )
        }

        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = config.port.bigEndian

        let bindHost = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if bindHost.isEmpty || bindHost == "0.0.0.0" || bindHost == "*" {
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        } else {
            let parsed = inet_addr(bindHost)
            if parsed == INADDR_NONE {
                close(fd)
                stateLock.unlock()
                throw NSError(
                    domain: "BuiltInWebServer",
                    code: 22,
                    userInfo: [NSLocalizedDescriptionKey: "Invalid bind IPv4 address: \(bindHost)"]
                )
            }
            addr.sin_addr = in_addr(s_addr: parsed)
        }

        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard bindRC == 0 else {
            let err = errno
            close(fd)
            stateLock.unlock()
            throw NSError(
                domain: "BuiltInWebServer",
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "Failed to bind \(bindHost):\(config.port) (errno \(err) — port may already be in use or require root)."]
            )
        }

        guard listen(fd, 64) == 0 else {
            let err = errno
            close(fd)
            stateLock.unlock()
            throw NSError(
                domain: "BuiltInWebServer",
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "Failed to listen on port \(config.port) (errno \(err))."]
            )
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &addrLen)
            }
        }

        self.listenFD = fd
        self.actualPort = UInt16(bigEndian: boundAddr.sin_port)
        self.running = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(serverFD: fd)
        }
    }

    func stop() {
        stateLock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        actualPort = 0
        stateLock.unlock()
        if fd >= 0 {
            shutdown(fd, Int32(SHUT_RDWR))
            close(fd)
        }
    }

    // MARK: - MIME Types & Path Resolution

    static func mimeType(for fileURL: URL) -> String {
        switch fileURL.pathExtension.lowercased() {
        case "html", "htm":
            return "text/html; charset=utf-8"
        case "css":
            return "text/css; charset=utf-8"
        case "js", "mjs", "cjs":
            return "application/javascript; charset=utf-8"
        case "svg", "svgz":
            return "image/svg+xml"
        case "json", "map":
            return "application/json; charset=utf-8"
        case "png":
            return "image/png"
        case "jpg", "jpeg":
            return "image/jpeg"
        case "gif":
            return "image/gif"
        case "webp":
            return "image/webp"
        case "ico":
            return "image/x-icon"
        case "txt", "log":
            return "text/plain; charset=utf-8"
        case "md", "markdown":
            return "text/markdown; charset=utf-8"
        case "xml":
            return "application/xml; charset=utf-8"
        case "woff":
            return "font/woff"
        case "woff2":
            return "font/woff2"
        case "ttf":
            return "font/ttf"
        case "wasm":
            return "application/wasm"
        case "pdf":
            return "application/pdf"
        case "dmg":
            return "application/x-apple-diskimage"
        case "zip":
            return "application/zip"
        default:
            return "application/octet-stream"
        }
    }

    static func shouldForceDownload(for fileURL: URL) -> Bool {
        switch fileURL.pathExtension.lowercased() {
        case "dmg", "zip", "pkg", "tar", "gz":
            return true
        default:
            return false
        }
    }

    enum ResolveOutcome {
        case file(URL)
        case forbidden
        case notFound
    }

    func resolveRequestPath(_ rawTarget: String) -> ResolveOutcome {
        // Strip query string and fragment
        let pathOnly = rawTarget
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "/"
        let cleanTarget = pathOnly
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "/"

        guard let decoded = cleanTarget.removingPercentEncoding else {
            return .forbidden
        }

        // Reject null bytes and explicit parent-directory segments before filesystem resolution
        if decoded.contains("\0") || decoded.contains("\\") {
            return .forbidden
        }
        let segments = decoded.split(separator: "/", omittingEmptySubsequences: true)
        if segments.contains("..") {
            return .forbidden
        }

        var candidate = canonicalRootURL
        for seg in segments {
            if seg == "." { continue }
            candidate.appendPathComponent(String(seg))
        }

        // Resolve symlinks and verify strictly inside canonicalRootURL
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedPath = resolved.path
        let isRootItself = (resolvedPath == canonicalRootURL.path)
        let isInsideRoot = resolvedPath.hasPrefix(canonicalRootPath)
        guard isRootItself || isInsideRoot else {
            return .forbidden
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedPath, isDirectory: &isDir) else {
            return .notFound
        }

        if isDir.boolValue {
            let indexFile = resolved.appendingPathComponent("index.html").standardizedFileURL.resolvingSymlinksInPath()
            guard indexFile.path.hasPrefix(canonicalRootPath) else {
                return .forbidden
            }
            var indexIsDir: ObjCBool = false
            if fm.fileExists(atPath: indexFile.path, isDirectory: &indexIsDir), !indexIsDir.boolValue {
                return .file(indexFile)
            }
            return .notFound
        }

        return .file(resolved)
    }

    // MARK: - Socket Accept & Request Handling

    private func acceptLoop(serverFD: Int32) {
        while isRunning {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(serverFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                if !isRunning { break }
                if errno == EINTR { continue }
                usleep(10_000)
                continue
            }

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        // Prevent slowloris/stalled connections with 15s read/write timeout
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let requestHeader = readHTTPHeader(fd: fd) else {
            sendSimpleError(fd: fd, status: 400, reason: "Bad Request", message: "Malformed HTTP request.", headOnly: false)
            return
        }

        guard let firstLine = requestHeader.components(separatedBy: "\r\n").first else {
            sendSimpleError(fd: fd, status: 400, reason: "Bad Request", message: "Empty request line.", headOnly: false)
            return
        }
        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendSimpleError(fd: fd, status: 400, reason: "Bad Request", message: "Invalid HTTP request line.", headOnly: false)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let headOnly = (method == "HEAD")

        guard method == "GET" || method == "HEAD" else {
            let body = Data("<h1>405 Method Not Allowed</h1><p>Only GET and HEAD are supported.</p>".utf8)
            sendResponse(
                fd: fd,
                status: 405,
                reason: "Method Not Allowed",
                contentType: "text/html; charset=utf-8",
                extraHeaders: ["Allow": "GET, HEAD"],
                body: body,
                headOnly: false
            )
            return
        }

        switch resolveRequestPath(rawTarget) {
        case .file(let fileURL):
            do {
                let data = try Data(contentsOf: fileURL)
                let mime = Self.mimeType(for: fileURL)
                var headers: [String: String] = ["Cache-Control": "no-cache"]
                if Self.shouldForceDownload(for: fileURL) {
                    let safeName = fileURL.lastPathComponent.replacingOccurrences(of: "\"", with: "")
                    headers["Content-Disposition"] = "attachment; filename=\"\(safeName)\""
                }
                sendResponse(
                    fd: fd,
                    status: 200,
                    reason: "OK",
                    contentType: mime,
                    extraHeaders: headers,
                    body: data,
                    headOnly: headOnly
                )
            } catch {
                sendSimpleError(fd: fd, status: 500, reason: "Internal Server Error", message: "Unable to read file.", headOnly: headOnly)
            }

        case .forbidden:
            sendSimpleError(fd: fd, status: 403, reason: "Forbidden", message: "Access denied.", headOnly: headOnly)

        case .notFound:
            // Built-in JSON health probe if no static /_health file exists
            let pathOnly = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
            if pathOnly == "/_health" {
                let json = Data("{\"status\":\"ok\",\"server\":\"zigvee-webserver\",\"version\":\"\(AppMetadata.version)\"}\n".utf8)
                sendResponse(
                    fd: fd,
                    status: 200,
                    reason: "OK",
                    contentType: "application/json; charset=utf-8",
                    extraHeaders: ["Cache-Control": "no-store"],
                    body: json,
                    headOnly: headOnly
                )
                return
            }
            sendSimpleError(fd: fd, status: 404, reason: "Not Found", message: "The requested resource was not found.", headOnly: headOnly)
        }
    }

    private func readHTTPHeader(fd: Int32) -> String? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data([13, 10, 13, 10]) // \r\n\r\n
        let maxHeaderBytes = 64 * 1024

        while data.count < maxHeaderBytes {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            data.append(buffer, count: n)
            if let range = data.range(of: separator) {
                return String(data: data.subdata(in: 0..<range.lowerBound), encoding: .utf8)
            }
        }
        return nil
    }

    private func sendSimpleError(fd: Int32, status: Int, reason: String, message: String, headOnly: Bool) {
        let html = """
        <!doctype html>
        <html lang="en">
        <head><meta charset="utf-8"><title>\(status) \(reason)</title></head>
        <body style="font-family:system-ui,-apple-system,sans-serif;padding:2rem;background:#0f1117;color:#e5e7eb;">
        <h1>\(status) \(reason)</h1><p>\(message)</p>
        </body></html>
        """
        sendResponse(
            fd: fd,
            status: status,
            reason: reason,
            contentType: "text/html; charset=utf-8",
            extraHeaders: [:],
            body: Data(html.utf8),
            headOnly: headOnly
        )
    }

    private func sendResponse(
        fd: Int32,
        status: Int,
        reason: String,
        contentType: String,
        extraHeaders: [String: String],
        body: Data,
        headOnly: Bool
    ) {
        var headerLines = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "X-Content-Type-Options: nosniff",
            "Server: zigvee-webserver/\(AppMetadata.version)",
            "Connection: close"
        ]
        for (k, v) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            headerLines.append("\(k): \(v)")
        }
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var payload = Data(headerString.utf8)
        if !headOnly {
            payload.append(body)
        }
        sendAll(fd: fd, data: payload)
    }

    private func sendAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                #if canImport(Darwin)
                let sent = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                #else
                let sent = Glibc.send(fd, base.advanced(by: offset), data.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if sent <= 0 {
                    if errno == EINTR { continue }
                    break
                }
                offset += sent
            }
        }
    }
}
