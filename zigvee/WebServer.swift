#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Dispatch
import Foundation

/// Configuration for Zigvee's built-in 100% Swift static Web Server + optional SQLite Data API.
struct BuiltInWebServerConfig: Equatable {
    var host: String = "0.0.0.0"
    var port: UInt16 = 8080
    var rootDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    var databasePath: URL? = nil
    var apiSeedUser: String? = nil
    var apiSeedPassword: String? = nil
    /// Largest request body accepted (supports 25 MB Web Suite uploads & rendered storyboard videos).
    var maxBodyBytes: Int = 100 * 1024 * 1024
}

/// 100% Swift cross-platform (macOS + Linux) HTTP/1.1 static web server + SQLite JSON REST API.
final class BuiltInWebServer: @unchecked Sendable {
    let config: BuiltInWebServerConfig
    private let canonicalRootURL: URL
    private let canonicalRootPath: String
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var actualPort: UInt16 = 0
    private var sqliteStore: SQLiteStore? = nil
    private var webSuiteAPI: WebSuiteAPI? = nil

    /// Optional hook consulted before the built-in routes. Return `true` when the request was fully
    /// handled (response already written to `fd`). Used by the desktop GUI mode (`zigvee --gui`) to add
    /// its local `/desktop-api/*` endpoints on top of the static file server. Set before `start()`.
    typealias RouteHandler = (_ request: ParsedHTTPRequest, _ fd: Int32, _ server: BuiltInWebServer) -> Bool
    var routeHandler: RouteHandler? = nil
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

        // Open SQLite store, Web Suite backend & seed API account if configured
        if let dbPath = config.databasePath {
            let store = try SQLiteStore(databaseURL: dbPath)
            if let user = config.apiSeedUser?.trimmingCharacters(in: .whitespacesAndNewlines),
               let pass = config.apiSeedPassword,
               !user.isEmpty, !pass.isEmpty {
                try store.upsertUser(username: user, password: pass, role: "admin")
            }
            let suite = try WebSuiteAPI(databaseURL: dbPath)
            self.sqliteStore = store
            self.webSuiteAPI = suite
        }

        // Ignore SIGPIPE so disconnecting HTTP clients never terminate the server process
        #if !os(Windows)
        signal(SIGPIPE, SIG_IGN)
        #endif

        #if os(Windows)
        let fd = zvTCPSocket()
        #else
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #else
        let sockType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, sockType, 0)
        #endif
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
                #elseif os(Windows)
                zvBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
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
        let store = sqliteStore
        let suite = webSuiteAPI
        listenFD = -1
        running = false
        actualPort = 0
        sqliteStore = nil
        webSuiteAPI = nil
        stateLock.unlock()
        if fd >= 0 {
            shutdown(fd, Int32(SHUT_RDWR))
            close(fd)
        }
        suite?.close()
        store?.close()
    }

    // MARK: - MIME Types & Path Resolution

    static func mimeType(for fileURL: URL) -> String {
        switch fileURL.pathExtension.lowercased() {
        case "mp4", "m4v":
            return "video/mp4"
        case "webm":
            return "video/webm"
        case "mp3":
            return "audio/mpeg"
        case "wav":
            return "audio/wav"
        case "m4a":
            return "audio/mp4"
        case "ogg", "oga", "opus":
            return "audio/ogg"
        case "csv":
            return "text/csv; charset=utf-8"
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
        case "exe":
            return "application/vnd.microsoft.portable-executable"
        case "msi":
            return "application/x-msi"
        case "zip":
            return "application/zip"
        default:
            return "application/octet-stream"
        }
    }

    static func shouldForceDownload(for fileURL: URL) -> Bool {
        switch fileURL.pathExtension.lowercased() {
        case "dmg", "zip", "pkg", "tar", "gz", "exe", "msi", "deb", "rpm", "appimage", "7z", "xz", "tgz", "msix", "iso", "bz2", "zst", "rar":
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

    struct ParsedHTTPRequest {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        // Prevent slowloris/stalled connections with 30s per-packet read/write timeout (handles cellular mobile uploads)
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        switch readHTTPRequest(fd: fd) {
        case .payloadTooLarge(let limitBytes):
            let limitMB = max(1, limitBytes / (1024 * 1024))
            sendJSON(
                fd: fd,
                status: 413,
                reason: "Payload Too Large",
                object: ["error": "Upload exceeds the \(limitMB) MB single-request limit."],
                extraHeaders: ["Cache-Control": "no-store"]
            )
            return
        case .invalid:
            sendSimpleError(fd: fd, status: 400, reason: "Bad Request", message: "Malformed HTTP request.", headOnly: false)
            return
        case .ok(let req):
            handleParsedRequest(fd: fd, req: req)
        }
    }

    private func handleParsedRequest(fd: Int32, req: ParsedHTTPRequest) {

        if let routeHandler, routeHandler(req, fd, self) {
            return
        }

        if let suite = currentWebSuiteAPI(), suite.handle(request: req, fd: fd, server: self) {
            return
        }

        let method = req.method
        let rawTarget = req.target
        let headOnly = (method == "HEAD")
        let pathOnly = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        // Route /api/* requests to authenticated SQLite Data API
        if pathOnly == "/api" || pathOnly.hasPrefix("/api/") {
            handleAPIRequest(fd: fd, req: req, pathOnly: pathOnly)
            return
        }

        // Password-protect /api-docs and /api-docs.html using the same SQLite account credentials
        if pathOnly == "/api-docs" || pathOnly == "/api-docs.html" {
            guard let store = currentSQLiteStore() else {
                sendSimpleError(fd: fd, status: 503, reason: "Service Unavailable", message: "SQLite API is not enabled on this server.", headOnly: headOnly)
                return
            }
            guard authenticateRequest(req, store: store) != nil else {
                sendResponse(
                    fd: fd,
                    status: 401,
                    reason: "Unauthorized",
                    contentType: "text/html; charset=utf-8",
                    extraHeaders: [
                        "WWW-Authenticate": "Basic realm=\"Zigvee API Docs\"",
                        "Cache-Control": "no-store"
                    ],
                    body: Data("<!doctype html><html><body><h1>401 Unauthorized</h1><p>Sign in with your Zigvee API account to view API documentation.</p></body></html>".utf8),
                    headOnly: headOnly
                )
                return
            }
            let docsTarget = (pathOnly == "/api-docs") ? "/api-docs.html" : rawTarget
            if case .file(let fileURL) = resolveRequestPath(docsTarget),
               let data = try? Data(contentsOf: fileURL) {
                sendResponse(
                    fd: fd,
                    status: 200,
                    reason: "OK",
                    contentType: Self.mimeType(for: fileURL),
                    extraHeaders: ["Cache-Control": "no-store"],
                    body: data,
                    headOnly: headOnly
                )
            } else {
                sendSimpleError(fd: fd, status: 404, reason: "Not Found", message: "API documentation page not found.", headOnly: headOnly)
            }
            return
        }

        guard method == "GET" || method == "HEAD" else {
            let body = Data("<h1>405 Method Not Allowed</h1><p>Only GET and HEAD are supported for static files.</p>".utf8)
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
            if pathOnly == "/_health" {
                let hasSQLite = (currentSQLiteStore() != nil)
                let json = Data("{\"status\":\"ok\",\"server\":\"zigvee-webserver\",\"version\":\"\(AppMetadata.version)\",\"sqlite\":\(hasSQLite ? "true" : "false")}\n".utf8)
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

    private func currentSQLiteStore() -> SQLiteStore? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sqliteStore
    }

    private func currentWebSuiteAPI() -> WebSuiteAPI? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return webSuiteAPI
    }

    // MARK: - Authenticated SQLite REST API (/api/*)

    private func handleAPIRequest(fd: Int32, req: ParsedHTTPRequest, pathOnly: String) {
        let corsHeaders: [String: String] = [
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Headers": "Authorization, Content-Type",
            "Access-Control-Allow-Methods": "GET, POST, PUT, DELETE, OPTIONS"
        ]

        if req.method == "OPTIONS" {
            sendResponse(fd: fd, status: 204, reason: "No Content", contentType: "application/json; charset=utf-8", extraHeaders: corsHeaders, body: Data(), headOnly: true)
            return
        }

        guard let store = currentSQLiteStore() else {
            sendJSON(fd: fd, status: 503, reason: "Service Unavailable", object: ["error": "SQLite database is not enabled on this server. Pass --web-db <path>."], extraHeaders: corsHeaders)
            return
        }

        // POST /api/auth/login -> returns Bearer session token
        if pathOnly == "/api/auth/login" {
            guard req.method == "POST" else {
                sendJSON(fd: fd, status: 405, reason: "Method Not Allowed", object: ["error": "Use POST /api/auth/login"], extraHeaders: corsHeaders)
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let username = json["username"] as? String,
                  let password = json["password"] as? String else {
                sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "Expected JSON body: {\"username\":\"...\",\"password\":\"...\"}"], extraHeaders: corsHeaders)
                return
            }
            guard let authedUser = store.authenticate(username: username, password: password) else {
                sendJSON(fd: fd, status: 401, reason: "Unauthorized", object: ["error": "Invalid username or password."], extraHeaders: corsHeaders)
                return
            }
            do {
                let token = try store.createSession(username: authedUser, ttlSeconds: 86_400)
                sendJSON(fd: fd, status: 200, reason: "OK", object: [
                    "token": token,
                    "username": authedUser,
                    "token_type": "Bearer",
                    "expires_in": 86_400
                ], extraHeaders: corsHeaders)
            } catch {
                sendJSON(fd: fd, status: 500, reason: "Internal Server Error", object: ["error": error.localizedDescription], extraHeaders: corsHeaders)
            }
            return
        }

        // All other /api/* endpoints require Basic Auth OR Bearer Token
        guard let authedUser = authenticateRequest(req, store: store) else {
            // Omit WWW-Authenticate on JSON API endpoints (standard REST practice; avoids browser Basic modal on fetch & Linux URLSession challenge hang)
            sendJSON(fd: fd, status: 401, reason: "Unauthorized", object: ["error": "Authentication required. Supply HTTP Basic Auth or Bearer token from POST /api/auth/login."], extraHeaders: corsHeaders)
            return
        }

        // GET /api/collections
        if pathOnly == "/api/collections" && req.method == "GET" {
            do {
                let cols = try store.listCollections().map { ["name": $0.name, "count": $0.count] as [String: Any] }
                sendJSON(fd: fd, status: 200, reason: "OK", object: ["collections": cols], extraHeaders: corsHeaders)
            } catch {
                sendJSON(fd: fd, status: 500, reason: "Internal Server Error", object: ["error": error.localizedDescription], extraHeaders: corsHeaders)
            }
            return
        }

        // /api/data, /api/data/<collection>, /api/data/<collection>/<id>
        let segments = pathOnly.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count >= 2 && segments[0] == "api" && segments[1] == "data" else {
            sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["error": "Unknown API endpoint: \(pathOnly)"], extraHeaders: corsHeaders)
            return
        }

        let pathCollection = segments.count >= 3 ? sanitizeCollectionName(segments[2]) : nil
        let pathID: Int64? = segments.count >= 4 ? Int64(segments[3]) : nil
        let queryParams = parseQueryParams(req.target)

        switch req.method {
        case "POST":
            guard !req.body.isEmpty,
                  let parsed = try? JSONSerialization.jsonObject(with: req.body) else {
                sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "Request body must be valid JSON."], extraHeaders: corsHeaders)
                return
            }
            var collection = pathCollection ?? "default"
            var payloadObject: Any = parsed
            if let dict = parsed as? [String: Any] {
                if pathCollection == nil, let bodyCol = dict["collection"] as? String {
                    let clean = sanitizeCollectionName(bodyCol)
                    if !clean.isEmpty { collection = clean }
                }
                if let nested = dict["data"] {
                    payloadObject = nested
                }
            }
            guard JSONSerialization.isValidJSONObject(payloadObject),
                  let serialized = try? JSONSerialization.data(withJSONObject: payloadObject, options: [.sortedKeys]),
                  let dataJSON = String(data: serialized, encoding: .utf8) else {
                sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "Data payload must be a JSON object or array."], extraHeaders: corsHeaders)
                return
            }
            do {
                let rec = try store.insertRecord(collection: collection, dataJSON: dataJSON, createdBy: authedUser)
                sendJSON(fd: fd, status: 201, reason: "Created", object: rec.toDictionary(), extraHeaders: corsHeaders)
            } catch {
                sendJSON(fd: fd, status: 500, reason: "Internal Server Error", object: ["error": error.localizedDescription], extraHeaders: corsHeaders)
            }

        case "GET":
            do {
                if let id = pathID {
                    guard let rec = try store.getRecord(id: id, collection: pathCollection) else {
                        sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["error": "Record \(id) not found."], extraHeaders: corsHeaders)
                        return
                    }
                    sendJSON(fd: fd, status: 200, reason: "OK", object: rec.toDictionary(), extraHeaders: corsHeaders)
                } else {
                    let limit = Int(queryParams["limit"] ?? "") ?? 100
                    let offset = Int(queryParams["offset"] ?? "") ?? 0
                    let items = try store.listRecords(collection: pathCollection, limit: limit, offset: offset)
                    sendJSON(fd: fd, status: 200, reason: "OK", object: [
                        "collection": pathCollection ?? "all",
                        "count": items.count,
                        "records": items.map { $0.toDictionary() }
                    ], extraHeaders: corsHeaders)
                }
            } catch {
                sendJSON(fd: fd, status: 500, reason: "Internal Server Error", object: ["error": error.localizedDescription], extraHeaders: corsHeaders)
            }

        case "PUT":
            guard let id = pathID else {
                sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "PUT requires /api/data/<collection>/<id>."], extraHeaders: corsHeaders)
                return
            }
            guard !req.body.isEmpty,
                  let parsed = try? JSONSerialization.jsonObject(with: req.body) else {
                sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "Request body must be valid JSON."], extraHeaders: corsHeaders)
                return
            }
            let payloadObject: Any = (parsed as? [String: Any])?["data"] ?? parsed
            guard JSONSerialization.isValidJSONObject(payloadObject),
                  let serialized = try? JSONSerialization.data(withJSONObject: payloadObject, options: [.sortedKeys]),
                  let dataJSON = String(data: serialized, encoding: .utf8) else {
                sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "Data payload must be a JSON object or array."], extraHeaders: corsHeaders)
                return
            }
            do {
                guard let updated = try store.updateRecord(id: id, collection: pathCollection, dataJSON: dataJSON) else {
                    sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["error": "Record \(id) not found."], extraHeaders: corsHeaders)
                    return
                }
                sendJSON(fd: fd, status: 200, reason: "OK", object: updated.toDictionary(), extraHeaders: corsHeaders)
            } catch {
                sendJSON(fd: fd, status: 500, reason: "Internal Server Error", object: ["error": error.localizedDescription], extraHeaders: corsHeaders)
            }

        case "DELETE":
            guard let id = pathID else {
                sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "DELETE requires /api/data/<collection>/<id>."], extraHeaders: corsHeaders)
                return
            }
            do {
                let deleted = try store.deleteRecord(id: id, collection: pathCollection)
                guard deleted else {
                    sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["error": "Record \(id) not found."], extraHeaders: corsHeaders)
                    return
                }
                sendJSON(fd: fd, status: 200, reason: "OK", object: ["deleted": true, "id": id], extraHeaders: corsHeaders)
            } catch {
                sendJSON(fd: fd, status: 500, reason: "Internal Server Error", object: ["error": error.localizedDescription], extraHeaders: corsHeaders)
            }

        default:
            sendJSON(fd: fd, status: 405, reason: "Method Not Allowed", object: ["error": "Unsupported HTTP method \(req.method)"], extraHeaders: corsHeaders)
        }
    }

    private func authenticateRequest(_ req: ParsedHTTPRequest, store: SQLiteStore) -> String? {
        guard let auth = req.headers["authorization"]?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        let lower = auth.lowercased()
        if lower.hasPrefix("bearer ") {
            let token = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            return store.validateSession(token: token)
        }
        if lower.hasPrefix("basic ") {
            let b64 = String(auth.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let raw = Data(base64Encoded: b64),
                  let pair = String(data: raw, encoding: .utf8),
                  let colon = pair.firstIndex(of: ":") else {
                return nil
            }
            let user = String(pair[..<colon])
            let pass = String(pair[pair.index(after: colon)...])
            return store.authenticate(username: user, password: pass)
        }
        return nil
    }

    private func sanitizeCollectionName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(raw.unicodeScalars.filter { allowed.contains($0) })
        return cleaned.isEmpty ? "default" : String(cleaned.prefix(64))
    }

    private func parseQueryParams(_ rawTarget: String) -> [String: String] {
        guard let qIdx = rawTarget.firstIndex(of: "?") else { return [:] }
        let query = rawTarget[rawTarget.index(after: qIdx)...]
        var out: [String: String] = [:]
        for part in query.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                out[k] = v
            }
        }
        return out
    }

    func sendJSON(fd: Int32, status: Int, reason: String, object: [String: Any], extraHeaders: [String: String]) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        sendResponse(
            fd: fd,
            status: status,
            reason: reason,
            contentType: "application/json; charset=utf-8",
            extraHeaders: extraHeaders,
            body: data,
            headOnly: false
        )
    }

    private enum ReadHTTPOutcome {
        case ok(ParsedHTTPRequest)
        case payloadTooLarge(Int)
        case invalid
    }

    private func readHTTPRequest(fd: Int32) -> ReadHTTPOutcome {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let separator = Data([13, 10, 13, 10]) // \r\n\r\n
        let maxHeaderBytes = 64 * 1024
        let maxBodyBytes = config.maxBodyBytes

        var headerEndRange: Range<Data.Index>? = nil
        while data.count < maxHeaderBytes {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            data.append(buffer, count: n)
            if let range = data.range(of: separator) {
                headerEndRange = range
                break
            }
        }
        guard let sepRange = headerEndRange,
              let headerStr = String(data: data.subdata(in: 0..<sepRange.lowerBound), encoding: .utf8) else {
            return .invalid
        }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { return .invalid }
        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .invalid }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        var body = data.subdata(in: sepRange.upperBound..<data.count)
        let contentLength = Int(headers["content-length"] ?? "") ?? 0
        if contentLength > maxBodyBytes {
            return .payloadTooLarge(maxBodyBytes)
        }
        if let expect = headers["expect"], expect.lowercased().contains("100-continue"), body.count < contentLength {
            sendAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }
        while body.count < contentLength {
            let remaining = contentLength - body.count
            let toRead = min(buffer.count, remaining)
            let n = recv(fd, &buffer, toRead, 0)
            if n <= 0 { break }
            body.append(buffer, count: n)
        }
        // A connection that dies mid-upload must not be stored as a shorter file.
        guard body.count >= contentLength else { return .invalid }
        if body.count > contentLength && contentLength >= 0 {
            body = body.subdata(in: 0..<contentLength)
        }

        return .ok(ParsedHTTPRequest(method: method, target: target, headers: headers, body: body))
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

    func sendResponse(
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

    /// Writes all bytes to the client socket. Returns `false` if the client disconnected / the write failed.
    @discardableResult
    func sendAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                #if canImport(Darwin)
                let sent = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                #elseif os(Windows)
                let sent = send(fd, base.advanced(by: offset), data.count - offset, 0)
                #else
                let sent = Glibc.send(fd, base.advanced(by: offset), data.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if sent <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += sent
            }
            return true
        }
    }
}

extension BuiltInWebServer {
    static func sanitizeURLPath(_ path: String) -> String {
        let allowedCharacterSet = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "?&=+"))
        return path.components(separatedBy: "/").map { $0.addingPercentEncoding(withAllowedCharacters: allowedCharacterSet) ?? "" }.joined(separator: "/")
    }
}

extension BuiltInWebServer {
    static func sanitizeHTML(_ html: String) -> String {
        let unescaped = html.replacingOccurrences(of: "&", with: "&amp;")
        let escaped = unescaped.replacingOccurrences(of: "<", with: "&lt;")
        return escaped.replacingOccurrences(of: ">", with: "&gt;")
    }
}
