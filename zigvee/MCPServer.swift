#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Configuration for Zigvee's built-in 100% Swift MCP (Model Context Protocol) server.
struct BuiltInMCPServerConfig: Equatable {
    var host: String = "0.0.0.0"
    var port: UInt16 = 8090
    var apiKey: String = ""
    var authUsername: String = ""
    var authPassword: String = ""
    var serverName: String = "zigvee-mcp"
    var upstreamBaseURL: URL? = nil
    var imageModelPath: URL? = nil
    var imageModelsDir: URL? = nil
    var musicEngineDir: URL? = nil
    var musicModelsDir: URL? = nil
    var inheritedListenFD: Int32? = nil
    var hotStorageDir: URL? = nil
}

/// Serializes on-host image/music/video runs so concurrent requests don't exhaust memory.
private actor MCPImageGenerationGate {
    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try await work()
    }
}

/// Thread-safe live task queue tracker for active, queued, and recent MCP server jobs.
final class MCPTaskTracker: @unchecked Sendable {
    struct Entry {
        let id: String
        let kind: String
        let label: String
        let promptPreview: String
        var status: String // queued, running, completed, failed
        var stage: String
        let createdAt: Date
        var startedAt: Date?
        var finishedAt: Date?
        var error: String?

        func toJSON(now: Date = Date()) -> [String: Any] {
            let iso = ISO8601DateFormatter()
            let base = startedAt ?? createdAt
            let end = finishedAt ?? now
            let elapsed = max(0, Int(end.timeIntervalSince(base).rounded()))
            var d: [String: Any] = [
                "id": id,
                "kind": kind,
                "label": label,
                "prompt": promptPreview,
                "status": status,
                "stage": stage,
                "created_at": iso.string(from: createdAt),
                "elapsed_seconds": elapsed
            ]
            if let s = startedAt { d["started_at"] = iso.string(from: s) }
            if let f = finishedAt { d["finished_at"] = iso.string(from: f) }
            if let e = error { d["error"] = e }
            return d
        }
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let maxRecent = 25
    private let database: ZigveeDatabase?

    init(database: ZigveeDatabase? = nil) {
        self.database = database
        hydrateFromDatabase()
    }

    private func hydrateFromDatabase() {
        guard let db = database else { return }
        let iso = ISO8601DateFormatter()
        let rows = db.listRecentMCPTasks(limit: maxRecent).reversed()
        var loaded: [Entry] = []
        for row in rows {
            guard let id = row["id"] as? String,
                  let kind = row["kind"] as? String,
                  let label = row["label"] as? String else { continue }
            var status = (row["status"] as? String) ?? "completed"
            var stage = (row["stage"] as? String) ?? ""
            var error = row["error"] as? String
            let createdAt = (row["created_at"] as? String).flatMap { iso.date(from: $0) } ?? Date()
            let startedAt = (row["started_at"] as? String).flatMap { iso.date(from: $0) }
            var finishedAt = (row["finished_at"] as? String).flatMap { iso.date(from: $0) }
            if status == "running" || status == "queued" {
                status = "failed"
                stage = "Interrupted by server restart"
                error = error ?? "Server restarted before task completed"
                finishedAt = finishedAt ?? Date()
            }
            let entry = Entry(
                id: id,
                kind: kind,
                label: label,
                promptPreview: (row["prompt"] as? String) ?? "",
                status: status,
                stage: stage,
                createdAt: createdAt,
                startedAt: startedAt,
                finishedAt: finishedAt,
                error: error
            )
            loaded.append(entry)
            if (row["status"] as? String) == "running" || (row["status"] as? String) == "queued" {
                persistLocked(entry)
            }
        }
        lock.lock()
        entries = loaded
        lock.unlock()
    }

    private func persistLocked(_ entry: Entry) {
        guard let db = database else { return }
        let iso = ISO8601DateFormatter()
        try? db.upsertMCPTask(
            id: entry.id,
            kind: entry.kind,
            label: entry.label,
            prompt: entry.promptPreview,
            status: entry.status,
            stage: entry.stage,
            error: entry.error ?? "",
            createdAt: iso.string(from: entry.createdAt),
            startedAt: entry.startedAt.map { iso.string(from: $0) } ?? "",
            finishedAt: entry.finishedAt.map { iso.string(from: $0) } ?? ""
        )
    }

    func enqueue(kind: String, label: String, prompt: String) -> String {
        let id = "task-\(UUID().uuidString.prefix(8).lowercased())"
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = trimmed.count > 120 ? String(trimmed.prefix(120)) + "…" : trimmed
        let entry = Entry(
            id: id,
            kind: kind,
            label: label,
            promptPreview: preview,
            status: "queued",
            stage: "Waiting in queue…",
            createdAt: Date(),
            startedAt: nil,
            finishedAt: nil,
            error: nil
        )
        lock.lock()
        entries.append(entry)
        trimLocked()
        persistLocked(entry)
        lock.unlock()
        return id
    }

    func markRunning(id: String, stage: String) {
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].status = "running"
            if entries[idx].startedAt == nil { entries[idx].startedAt = Date() }
            entries[idx].stage = stage
            persistLocked(entries[idx])
        }
        lock.unlock()
    }

    func updateStage(id: String, stage: String) {
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].stage = stage
            persistLocked(entries[idx])
        }
        lock.unlock()
    }

    func finish(id: String, summary: String) {
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].status = "completed"
            entries[idx].stage = summary
            entries[idx].finishedAt = Date()
            persistLocked(entries[idx])
        }
        trimLocked()
        lock.unlock()
    }

    func fail(id: String, error: String) {
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].status = "failed"
            entries[idx].stage = "Failed"
            entries[idx].error = error
            entries[idx].finishedAt = Date()
            persistLocked(entries[idx])
        }
        trimLocked()
        lock.unlock()
    }

    private func trimLocked() {
        let done = entries.filter { $0.status == "completed" || $0.status == "failed" }
        if done.count > maxRecent {
            let dropIDs = Set(done.prefix(done.count - maxRecent).map(\.id))
            entries.removeAll { dropIDs.contains($0.id) }
        }
    }

    func snapshot() -> [String: Any] {
        let now = Date()
        if let db = database {
            let rows = db.listRecentMCPTasks(limit: 40)
            let iso = ISO8601DateFormatter()
            var active: [[String: Any]] = []
            var queued: [[String: Any]] = []
            var recent: [[String: Any]] = []
            for row in rows {
                let status = (row["status"] as? String) ?? "failed"
                let createdStr = (row["created_at"] as? String) ?? ""
                let startedStr = (row["started_at"] as? String) ?? ""
                let finishedStr = (row["finished_at"] as? String) ?? ""
                let createdAt = iso.date(from: createdStr) ?? now
                let startedAt = iso.date(from: startedStr)
                let finishedAt = iso.date(from: finishedStr)
                let refStart = startedAt ?? createdAt
                let refEnd = finishedAt ?? now
                let elapsed = max(0, Int(refEnd.timeIntervalSince(refStart)))
                var item: [String: Any] = [
                    "id": (row["id"] as? String) ?? "",
                    "kind": (row["kind"] as? String) ?? "",
                    "label": (row["label"] as? String) ?? "",
                    "prompt": (row["prompt"] as? String) ?? "",
                    "status": status,
                    "stage": (row["stage"] as? String) ?? "",
                    "created_at": createdStr,
                    "elapsed_seconds": elapsed
                ]
                if !startedStr.isEmpty { item["started_at"] = startedStr }
                if !finishedStr.isEmpty { item["finished_at"] = finishedStr }
                if let err = row["error"] as? String, !err.isEmpty { item["error"] = err }
                switch status {
                case "running": active.append(item)
                case "queued": queued.append(item)
                default: recent.append(item)
                }
            }
            let activeElapsed = active.reduce(0) { $0 + (($1["elapsed_seconds"] as? Int) ?? 0) }
            let totalElapsed = rows.reduce(0) { acc, row in
                let cStr = (row["created_at"] as? String) ?? ""
                let sStr = (row["started_at"] as? String) ?? ""
                let fStr = (row["finished_at"] as? String) ?? ""
                let refStart = iso.date(from: sStr) ?? iso.date(from: cStr) ?? now
                let refEnd = iso.date(from: fStr) ?? now
                return acc + max(0, Int(refEnd.timeIntervalSince(refStart)))
            }
            return [
                "source": "sqlite",
                "active_count": active.count,
                "queued_count": queued.count,
                "active_elapsed_seconds": activeElapsed,
                "total_elapsed_seconds": totalElapsed,
                "active": active,
                "queued": queued,
                "recent": Array(recent.prefix(maxRecent))
            ]
        }
        lock.lock()
        let active = entries.filter { $0.status == "running" }.map { $0.toJSON(now: now) }
        let queued = entries.filter { $0.status == "queued" }.map { $0.toJSON(now: now) }
        let recent = entries.filter { $0.status == "completed" || $0.status == "failed" }.reversed().map { $0.toJSON(now: now) }
        lock.unlock()
        return [
            "source": "memory",
            "active_count": active.count,
            "queued_count": queued.count,
            "active": active,
            "queued": queued,
            "recent": recent
        ]
    }
}

/// 100% Swift cross-platform (macOS + Linux) Streamable-HTTP MCP (JSON-RPC 2.0) + OpenAI-compatible SSE server.
final class BuiltInMCPServer: @unchecked Sendable {
    /// Longer than AutoLoop's own limit, so AutoLoop sees a slow reply as a timeout instead of a finished, cut-off one.
    static let upstreamReplyTimeoutSeconds = AutoLoop.remoteReplyTimeoutSeconds + 60

    typealias EngineProvider = @Sendable () -> (engine: NativeLlamaActor, modelName: String)?

    let config: BuiltInMCPServerConfig
    private let memoryStore: MemoryStore
    private let engineProvider: EngineProvider
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private let acceptQueue = DispatchQueue(label: "com.zigvee.mcp.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "com.zigvee.mcp.client", qos: .userInitiated, attributes: .concurrent)
    private let imageGenGate = MCPImageGenerationGate()
    private let taskTracker: MCPTaskTracker
    private let database: ZigveeDatabase?
    private let loginAuthEnabled: Bool
    let hotSwap: HotCodeSwapCoordinator
    let jepa: JEPAEngine
    /// Shared with chat, RAG and tools in this process. Nil only when the database could not be opened.
    private let runtime: ZigveeRuntime?
    private let startedAt = Date()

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

    private var actualPort: UInt16 = 0

    init(
        config: BuiltInMCPServerConfig,
        memoryStore: MemoryStore = .shared,
        engineProvider: @escaping EngineProvider
    ) {
        self.config = config
        self.memoryStore = memoryStore
        self.engineProvider = engineProvider
        let db = try? ZigveeDatabase.shared(at: memoryStore.databaseURL)
        self.database = db
        let cleanUser = config.authUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanUser.isEmpty && !config.authPassword.isEmpty {
            try? db?.upsertMCPUser(username: cleanUser, password: config.authPassword)
            self.loginAuthEnabled = true
        } else {
            self.loginAuthEnabled = false
        }
        self.taskTracker = MCPTaskTracker(database: db)
        let runtime = db.map { ZigveeRuntime.shared(database: $0, storageDir: config.hotStorageDir) }
        self.runtime = runtime
        self.hotSwap = runtime?.hotSwap ?? HotCodeSwapCoordinator(
            storageDir: config.hotStorageDir ?? HotSwapRuntimeInfo.defaultStorageDir(),
            database: nil
        )
        self.jepa = runtime?.jepa ?? JEPAEngine(database: nil)
        runtime?.sync(force: true)
        self.hotSwap.releaseHandler.onScheduleZeroDowntimeExec = { [weak self] executablePath in
            guard let self else { return false }
            self.stateLock.lock()
            let fd = self.listenFD
            self.stateLock.unlock()
            guard fd >= 0 else { return false }
            let args = CommandLine.arguments
            let dbRef = db
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) {
                dbRef?.checkpointWAL()
                _ = HotCodeSwapCoordinator.performZeroDowntimeExec(
                    executablePath: executablePath,
                    listenFD: fd,
                    originalArgs: args
                )
            }
            return true
        }
    }

    deinit {
        stop()
    }

    func start() throws {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }

        // Ignore SIGPIPE so disconnecting HTTP/SSE clients never terminate the process
        #if !os(Windows)
        signal(SIGPIPE, SIG_IGN)
        #endif

        // Zero-downtime Level 2 binary handoff: adopt an already-bound listening socket FD if passed
        if let inheritedFD = config.inheritedListenFD, inheritedFD >= 0 {
            var boundAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &boundAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(inheritedFD, $0, &addrLen)
                }
            }
            self.listenFD = inheritedFD
            self.actualPort = UInt16(bigEndian: boundAddr.sin_port)
            self.running = true
            stateLock.unlock()
            acceptQueue.async { [weak self] in
                self?.acceptLoop(serverFD: inheritedFD)
            }
            return
        }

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
            throw NSError(domain: "BuiltInMCPServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to create server socket (errno \(errno))."])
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
                throw NSError(domain: "BuiltInMCPServer", code: 22, userInfo: [NSLocalizedDescriptionKey: "Invalid bind IPv4 address: \(bindHost)"])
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
            throw NSError(domain: "BuiltInMCPServer", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to bind \(bindHost):\(config.port) (errno \(err) — port may already be in use)."])
        }

        guard listen(fd, 32) == 0 else {
            let err = errno
            close(fd)
            stateLock.unlock()
            throw NSError(domain: "BuiltInMCPServer", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to listen on port \(config.port) (errno \(err))."])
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
            #if canImport(Darwin)
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            #elseif canImport(Glibc)
            _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
            #elseif os(Windows)
            shutdown(fd, SHUT_RDWR)
            #endif
            close(fd)
        }
    }

    private func acceptLoop(serverFD: Int32) {
        while isRunning {
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(serverFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if !isRunning { break }
                if errno == EINTR { continue }
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }

            #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif

            clientQueue.async { [weak self] in
                guard let self else {
                    close(clientFD)
                    return
                }
                Task {
                    await self.handleConnection(fd: clientFD)
                    close(clientFD)
                }
            }
        }
    }

    // MARK: - HTTP Parsing & Writing

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private func readHTTPRequest(fd: Int32) -> HTTPRequest? {
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let headerSep = Data([13, 10, 13, 10]) // \r\n\r\n
        var headerEndRange: Range<Data.Index>? = nil

        while headerEndRange == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            headerEndRange = buffer.range(of: headerSep)
            if buffer.count > 65_536 && headerEndRange == nil {
                return nil
            }
        }

        guard let sep = headerEndRange,
              let headerText = String(data: buffer.subdata(in: 0..<sep.lowerBound), encoding: .utf8) else {
            return nil
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        var body = buffer.subdata(in: sep.upperBound..<buffer.endIndex)
        let maxBody = 64 * 1024 * 1024
        guard contentLength <= maxBody else { return nil }

        if headers["expect"]?.lowercased() == "100-continue" && body.count < contentLength {
            _ = sendAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }

        while body.count < contentLength {
            let n = recv(fd, &chunk, min(chunk.count, contentLength - body.count), 0)
            if n <= 0 { break }
            body.append(contentsOf: chunk[0..<n])
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    @discardableResult
    private func sendAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var sent = 0
            while sent < rawBuf.count {
                #if canImport(Darwin) || os(Windows)
                let flags: Int32 = 0
                #else
                let flags: Int32 = Int32(MSG_NOSIGNAL)
                #endif
                let n = send(fd, base.advanced(by: sent), rawBuf.count - sent, flags)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func sendJSON(fd: Int32, status: Int = 200, statusText: String = "OK", object: Any, extraHeaders: [String] = []) {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        let extra = extraHeaders.isEmpty ? "" : (extraHeaders.joined(separator: "\r\n") + "\r\n")
        let header = """
        HTTP/1.1 \(status) \(statusText)\r
        Content-Type: application/json; charset=utf-8\r
        Content-Length: \(body.count)\r
        Access-Control-Allow-Origin: *\r
        Access-Control-Allow-Headers: Content-Type, Authorization\r
        Access-Control-Allow-Methods: GET, POST, OPTIONS\r
        \(extra)Connection: close\r
        \r\n
        """
        var packet = Data(header.utf8)
        packet.append(body)
        sendAll(fd: fd, data: packet)
    }

    private func sendRedirect(fd: Int32, location: String) {
        let header = """
        HTTP/1.1 302 Found\r
        Location: \(location)\r
        Content-Length: 0\r
        Cache-Control: no-store\r
        Connection: close\r
        \r\n
        """
        sendAll(fd: fd, data: Data(header.utf8))
    }

    private func sendHTML(fd: Int32, status: Int = 200, statusText: String = "OK", html: String) {
        let body = Data(html.utf8)
        let header = """
        HTTP/1.1 \(status) \(statusText)\r
        Content-Type: text/html; charset=utf-8\r
        Content-Length: \(body.count)\r
        Cache-Control: no-cache\r
        Connection: close\r
        \r\n
        """
        var packet = Data(header.utf8)
        packet.append(body)
        sendAll(fd: fd, data: packet)
    }

    private func sendEmpty(fd: Int32, status: Int, statusText: String) {
        let header = """
        HTTP/1.1 \(status) \(statusText)\r
        Content-Length: 0\r
        Access-Control-Allow-Origin: *\r
        Access-Control-Allow-Headers: Content-Type, Authorization\r
        Access-Control-Allow-Methods: GET, POST, OPTIONS\r
        Connection: close\r
        \r\n
        """
        sendAll(fd: fd, data: Data(header.utf8))
    }

    private func beginSSE(fd: Int32) -> Bool {
        let header = """
        HTTP/1.1 200 OK\r
        Content-Type: text/event-stream; charset=utf-8\r
        Cache-Control: no-cache\r
        Access-Control-Allow-Origin: *\r
        Connection: close\r
        \r\n
        """
        return sendAll(fd: fd, data: Data(header.utf8))
    }

    private func sendSSEJSON(fd: Int32, object: Any) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return true
        }
        return sendAll(fd: fd, data: Data("data: \(str)\n\n".utf8))
    }

    // MARK: - Routing & Auth

    private func extractSessionCookie(_ req: HTTPRequest) -> String? {
        guard let rawCookie = req.headers["cookie"] else { return nil }
        for part in rawCookie.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("zigvee_mcp_session=") {
                return String(trimmed.dropFirst("zigvee_mcp_session=".count))
            }
        }
        return nil
    }

    private func authenticatedUser(_ req: HTTPRequest) -> String? {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let auth = req.headers["authorization"] ?? ""
        if auth.hasPrefix("Bearer ") {
            let token = String(auth.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && token == key {
                return "api-key"
            }
            if let user = database?.validateMCPSession(token: token) {
                return user
            }
        }
        if let cookieTok = extractSessionCookie(req),
           let user = database?.validateMCPSession(token: cookieTok) {
            return user
        }
        return nil
    }

    private func isAuthorized(_ req: HTTPRequest) -> Bool {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !loginAuthEnabled && key.isEmpty { return true }
        return authenticatedUser(req) != nil
    }

    /// Tools that run or change code inside this process.
    private static let codeToolNames: Set<String> = [
        "hot_load_module", "hot_invoke_module", "hot_purge_module", "hot_unload_module", "hot_upgrade", "hot_patch_apply"
    ]
    private static let codeAccessMessage =
        "Hot-swap changes from another machine need authentication. Start the server with --mcp-api-key or a login (--api-user / --api-password)."

    private func isCodeTool(_ name: String) -> Bool {
        Self.codeToolNames.contains(name) || runtime?.hotToolVersion(name) != nil
    }

    /// Whether a request may load or run code. With a key or login configured, `handleConnection` has already
    /// authenticated it. Without one, only this machine qualifies, and not via a web page from another site.
    private func mayRunCode(_ req: HTTPRequest, fd: Int32) -> Bool {
        if loginAuthEnabled || !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        var peer = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
        }
        guard rc == 0, withUnsafeBytes(of: peer.sin_addr, { $0.first }) == 127 else { return false }
        func isLoopback(_ url: String) -> Bool {
            guard let host = URL(string: url)?.host?.lowercased() else { return false }
            return host == "localhost" || host == "127.0.0.1"
        }
        guard isLoopback("http://" + (req.headers["host"] ?? "")) else { return false }
        if let origin = req.headers["origin"], !origin.isEmpty { return isLoopback(origin) }
        return true
    }

    private func toolSpecs() -> [[String: Any]] {
        Self.builtInToolSpecs + (runtime?.hotToolSchemas() ?? []).compactMap { schema in
            guard let fn = schema["function"] as? [String: Any], let name = fn["name"] as? String else { return nil }
            return ["name": name, "description": fn["description"] ?? "", "inputSchema": fn["parameters"] ?? [String: Any]()]
        }
    }

    private func availableModelNames() async -> [String] {
        var names: [String] = []
        if let active = engineProvider() {
            names.append(active.modelName)
        }
        if let upstream = config.upstreamBaseURL {
            let upstreamModels = await fetchUpstreamModels(baseURL: upstream)
            for m in upstreamModels where !names.contains(m) {
                names.append(m)
            }
        }
        return names
    }

    private func handleConnection(fd: Int32) async {
        guard let req = readHTTPRequest(fd: fd) else { return }

        if req.method == "OPTIONS" {
            sendEmpty(fd: fd, status: 204, statusText: "No Content")
            return
        }

        if req.method == "GET" && req.path == "/health" {
            sendJSON(fd: fd, object: await buildHealthPayload())
            return
        }

        if req.method == "GET" && req.path == "/login" {
            if isAuthorized(req) && loginAuthEnabled {
                sendRedirect(fd: fd, location: "/")
                return
            }
            sendHTML(fd: fd, html: buildLoginPageHTML())
            return
        }

        if req.method == "POST" && req.path == "/api/v1/auth/login" {
            handleAuthLogin(fd: fd, body: req.body)
            return
        }

        if req.method == "POST" && req.path == "/api/v1/auth/logout" {
            handleAuthLogout(fd: fd, req: req)
            return
        }

        if req.method == "GET" && req.path == "/api/v1/auth/me" {
            let user = authenticatedUser(req)
            sendJSON(fd: fd, object: [
                "authenticated": user != nil || (!loginAuthEnabled && config.apiKey.isEmpty),
                "username": user ?? "",
                "login_required": loginAuthEnabled
            ])
            return
        }

        if req.method == "GET" && (req.path == "/coder" || req.path == "/live") {
            if loginAuthEnabled && !isAuthorized(req) {
                sendRedirect(fd: fd, location: "/login?next=\(req.path)")
                return
            }
            sendHTML(fd: fd, html: buildLiveCoderHTML())
            return
        }

        if req.method == "GET" && (req.path == "/" || req.path == "/ui" || req.path == "/docs") {
            let accept = (req.headers["accept"] ?? "").lowercased()
            let wantsJSONOnly = req.path == "/" && accept.contains("application/json") && !accept.contains("text/html")
            if wantsJSONOnly {
                sendJSON(fd: fd, object: await buildHealthPayload())
            } else {
                if loginAuthEnabled && !isAuthorized(req) {
                    sendRedirect(fd: fd, location: "/login?next=\(req.path)")
                    return
                }
                sendHTML(fd: fd, html: renderLandingPageHTML())
            }
            return
        }

        if req.method == "GET" && req.path == "/api/v1/openapi.json" {
            sendJSON(fd: fd, object: buildOpenAPISpec())
            return
        }

        if !isAuthorized(req) {
            sendJSON(fd: fd, status: 401, statusText: "Unauthorized", object: [
                "error": ["message": "Unauthorized: invalid or missing Bearer token."]
            ])
            return
        }

        if req.path.hasPrefix("/api/v1/hot/") {
            if req.method == "POST" && !mayRunCode(req, fd: fd) {
                sendJSON(fd: fd, status: 403, statusText: "Forbidden", object: ["ok": false, "error": ["message": Self.codeAccessMessage]])
                return
            }
            runtime?.sync()
        }

        switch (req.method, req.path) {
        case ("GET", "/v1/models"):
            let models = await availableModelNames()
            let list: [[String: Any]] = models.map {
                ["id": $0, "object": "model", "owned_by": "zigvee"]
            }
            sendJSON(fd: fd, object: ["object": "list", "data": list])

        case ("GET", "/api/v1/status"):
            await handleAPIStatus(fd: fd)

        case ("GET", "/api/v1/tasks"):
            sendJSON(fd: fd, object: taskTracker.snapshot())

        case ("GET", "/api/v1/autoloop/live"):
            handleAutoLoopLive(fd: fd)

        case ("POST", "/api/v1/autoloop/pause"):
            handleAutoLoopPauseControl(fd: fd, paused: true)

        case ("POST", "/api/v1/autoloop/resume"):
            handleAutoLoopPauseControl(fd: fd, paused: false)

        case ("GET", "/api/v1/autoloop/config"):
            handleAutoLoopConfigGet(fd: fd)

        case ("POST", "/api/v1/autoloop/config"):
            handleAutoLoopConfigPost(fd: fd, body: req.body)

        case ("GET", "/api/v1/autoloop/features"):
            handleAutoLoopFeaturesGet(fd: fd)

        case ("POST", "/api/v1/autoloop/features"):
            handleAutoLoopFeaturesPost(fd: fd, body: req.body)

        case ("POST", "/api/v1/autoloop/features/retry"):
            handleAutoLoopFeatureRetry(fd: fd, body: req.body)

        case ("POST", "/api/v1/autoloop/features/reject"):
            handleAutoLoopFeatureReject(fd: fd, body: req.body)

        case ("POST", "/api/v1/autoloop/features/delete"):
            handleAutoLoopFeatureDelete(fd: fd, body: req.body)

        case ("GET", "/api/v1/hot/status"):
            sendJSON(fd: fd, object: hotSwap.statusSnapshot())

        case ("GET", "/api/v1/hot/modules"):
            let mods = hotSwap.moduleManager.inspectModules()
            sendJSON(fd: fd, object: [
                "count": mods.count,
                "in_flight_calls": hotSwap.moduleManager.totalInFlightCalls(),
                "swiftc_available": HotSwapRuntimeInfo.findSwiftc() != nil,
                "modules": mods
            ])

        case ("POST", "/api/v1/hot/load"):
            handleHotModuleLoad(fd: fd, body: req.body)

        case ("POST", "/api/v1/hot/invoke"):
            handleHotModuleInvoke(fd: fd, body: req.body)

        case ("POST", "/api/v1/hot/purge"):
            handleHotModulePurge(fd: fd, body: req.body)

        case ("POST", "/api/v1/hot/unload"):
            handleHotModuleUnload(fd: fd, body: req.body)

        case ("POST", "/api/v1/hot/upgrade"):
            handleHotAppUpgrade(fd: fd, body: req.body)

        case ("POST", "/api/v1/hot/patch"):
            handleHotSystemPatch(fd: fd, body: req.body)

        case ("POST", "/api/v1/hot/rollback"):
            handleHotPatchRollback(fd: fd, body: req.body)

        case ("GET", "/api/v1/hot/sanity"):
            sendJSON(fd: fd, object: hotSwap.patchManager.sanityCheck())

        case ("GET", "/api/v1/jepa/status"):
            sendJSON(fd: fd, object: jepa.statusSnapshot())

        case ("POST", "/api/v1/jepa/encode"):
            handleJEPAEncode(fd: fd, body: req.body)

        case ("POST", "/api/v1/jepa/predict"):
            handleJEPAPredict(fd: fd, body: req.body)

        case ("POST", "/api/v1/jepa/train"):
            handleJEPATrain(fd: fd, body: req.body)

        case ("POST", "/api/v1/jepa/learn"):
            do {
                sendJSON(fd: fd, object: try jepa.learnFromEpisodes())
            } catch {
                sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
            }

        case ("POST", "/api/v1/jepa/critic"):
            handleJEPACritic(fd: fd, body: req.body)

        case ("POST", "/api/v1/jepa/plan"):
            handleJEPAPlan(fd: fd, body: req.body)

        case ("GET", "/api/v1/jepa/memory"):
            handleJEPAMemoryList(fd: fd)

        case ("POST", "/api/v1/jepa/memory"):
            handleJEPAMemoryPost(fd: fd, body: req.body)

        case ("POST", "/api/v1/jepa/memory/search"):
            handleJEPAMemorySearch(fd: fd, body: req.body)

        case ("GET", "/api/v1/models"):
            let models = await availableModelNames()
            let imgModels = availableImageModelURLs()
            let imgReady = (findSDCLIBinary() != nil) && !imgModels.isEmpty
            let musicInfo = availableMusicCapabilities()
            let videoReady = findFFmpegBinary() != nil
            sendJSON(fd: fd, object: [
                "chat_models": models,
                "image_models": imgModels.map(\.lastPathComponent),
                "image_generation_available": imgReady,
                "music_models": musicInfo.models,
                "music_generation_available": musicInfo.available,
                "video_generation_available": videoReady
            ])

        case ("GET", "/api/v1/tools"):
            sendJSON(fd: fd, object: [
                "count": toolSpecs().count,
                "tools": toolSpecs()
            ])

        case ("GET", "/api/v1/memory"):
            let files: [[String: Any]] = memoryStore.listFiles().map {
                ["name": $0.name, "bytes": $0.bytes]
            }
            sendJSON(fd: fd, object: [
                "directory": memoryStore.directory.path,
                "count": files.count,
                "files": files
            ])

        case ("POST", "/api/v1/memory"):
            handleAPIMemoryWrite(fd: fd, body: req.body)

        case ("POST", "/mcp"), ("POST", "/mcp/"):
            await handleMCPJSONRPC(fd: fd, body: req.body, mayRunCode: mayRunCode(req, fd: fd))

        case ("POST", "/v1/chat/completions"):
            await handleChatCompletions(fd: fd, body: req.body)

        case ("POST", "/v1/images/generations"):
            await handleImageGenerations(fd: fd, body: req.body)

        case ("POST", "/v1/audio/generations"):
            await handleAudioGenerations(fd: fd, body: req.body)

        case ("POST", "/v1/videos/generations"):
            await handleVideoGenerations(fd: fd, body: req.body)

        default:
            if req.method == "POST" && req.path.hasPrefix("/api/v1/tools/") {
                let rawName = String(req.path.dropFirst("/api/v1/tools/".count))
                let toolName = rawName.removingPercentEncoding ?? rawName
                await handleAPIToolInvoke(fd: fd, toolName: toolName, body: req.body, mayRunCode: mayRunCode(req, fd: fd))
                return
            }
            if req.method == "GET" && req.path.hasPrefix("/api/v1/memory/") {
                let rawTopic = String(req.path.dropFirst("/api/v1/memory/".count))
                let decoded = (rawTopic.removingPercentEncoding ?? rawTopic).trimmingCharacters(in: .whitespacesAndNewlines)
                handleAPIMemoryRead(fd: fd, rawTopic: decoded)
                return
            }
            sendJSON(fd: fd, status: 404, statusText: "Not Found", object: [
                "error": ["message": "Not found: \(req.method) \(req.path)"]
            ])
        }
    }

    // MARK: - MCP JSON-RPC 2.0

    static var builtInToolSpecs: [[String: Any]] {
        [
            [
                "name": "system_info",
                "description": "Return host OS, architecture, CPU cores, and uptime from the MCP host.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:],
                    "required": []
                ]
            ],
            [
                "name": "disk_usage",
                "description": "Return root filesystem disk usage (df -h /) on the MCP host.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:],
                    "required": []
                ]
            ],
            [
                "name": "memory_list",
                "description": "List saved Markdown (.md) memory files on the MCP host.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:],
                    "required": []
                ]
            ],
            [
                "name": "memory_read",
                "description": "Read a saved Markdown (.md) memory file on the MCP host.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "topic": [
                            "type": "string",
                            "description": "Optional topic name (omit for MEMORY.md)."
                        ]
                    ],
                    "required": []
                ]
            ],
            [
                "name": "memory_write",
                "description": "Append a note or fact to a Markdown (.md) memory file on the MCP host.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "entry": [
                            "type": "string",
                            "description": "Markdown text entry to save."
                        ],
                        "topic": [
                            "type": "string",
                            "description": "Optional topic name (omit for MEMORY.md)."
                        ]
                    ],
                    "required": ["entry"]
                ]
            ],
            [
                "name": "generate_image",
                "description": "Generate an AI image on the MCP host using local Stable Diffusion (sd-cli) and return it as base64 PNG.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "prompt": [
                            "type": "string",
                            "description": "Detailed visual description of the image to generate."
                        ],
                        "negative_prompt": [
                            "type": "string",
                            "description": "Optional things to avoid (e.g. blurry, watermark)."
                        ],
                        "width": [
                            "type": "integer",
                            "description": "Optional image width in pixels (multiple of 64, 128-768)."
                        ],
                        "height": [
                            "type": "integer",
                            "description": "Optional image height in pixels (multiple of 64, 128-768)."
                        ],
                        "steps": [
                            "type": "integer",
                            "description": "Optional diffusion sampling steps (4-30)."
                        ],
                        "model": [
                            "type": "string",
                            "description": "Optional image model filename on the MCP host."
                        ]
                    ],
                    "required": ["prompt"]
                ]
            ],
            [
                "name": "generate_music",
                "description": "Generate an AI song (.mp3 or .wav) on the MCP host using the local Zigvee music engine.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "prompt": ["type": "string", "description": "Musical style, genre, instruments, mood, and vocal description."],
                        "lyrics": ["type": "string", "description": "Optional song lyrics (omit to let the model write them)."],
                        "instrumental": ["type": "boolean", "description": "True for instrumental-only audio."],
                        "duration": ["type": "integer", "description": "Song duration in seconds (10-240)."],
                        "bpm": ["type": "integer", "description": "Optional tempo in BPM."],
                        "format": ["type": "string", "description": "Audio format: mp3 or wav."]
                    ],
                    "required": ["prompt"]
                ]
            ],
            [
                "name": "generate_video",
                "description": "Generate an H.264/AAC .mp4 video on the MCP host from a prompt, optional base64 image, and optional base64 audio soundtrack.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "prompt": ["type": "string", "description": "Visual description for the video scene."],
                        "duration": ["type": "integer", "description": "Video duration in seconds (3-60)."],
                        "width": ["type": "integer", "description": "Output width in pixels (default 1280)."],
                        "height": ["type": "integer", "description": "Output height in pixels (default 720)."],
                        "fps": ["type": "integer", "description": "Frames per second (default 24)."],
                        "image_base64": ["type": "string", "description": "Optional base64-encoded PNG/JPEG frame to animate."],
                        "audio_base64": ["type": "string", "description": "Optional base64-encoded MP3/WAV soundtrack to mux."],
                        "audio_format": ["type": "string", "description": "Format of audio_base64 (mp3 or wav)."]
                    ],
                    "required": ["prompt"]
                ]
            ],
            [
                "name": "hot_status",
                "description": "Inspect the 3-level OTP hot-code-swap state: Level 1 Current/Old modules, Level 2 stateful release upgrades, and Level 3 system patches & sanity check.",
                "inputSchema": ["type": "object", "properties": [:], "required": []]
            ],
            [
                "name": "hot_load_module",
                "description": "Level 1 BEAM-style hot code swap: load a .dylib/.so or live-compile Swift source into Current, demoting prior Current to Old (with optional code_change/3).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "name": ["type": "string", "description": "Module name (alphanumeric, _, -)."],
                        "version": ["type": "string", "description": "Optional version string."],
                        "library_path": ["type": "string", "description": "Path to compiled .dylib/.so."],
                        "swift_source": ["type": "string", "description": "Optional Swift source exporting @_cdecl(\"zigvee_module_invoke\") to compile & load live."],
                        "auto_purge_old": ["type": "boolean", "description": "If true, purge drained Old version automatically when loading a 3rd version."]
                    ],
                    "required": ["name"]
                ]
            ],
            [
                "name": "hot_invoke_module",
                "description": "Invoke the Current version of a hot-loaded module (tracks active in-flight calls for safe transitions).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "module": ["type": "string", "description": "Loaded module name."],
                        "action": ["type": "string", "description": "Action name passed to zigvee_module_invoke."],
                        "payload": ["type": "string", "description": "Optional JSON/text payload."]
                    ],
                    "required": ["module", "action"]
                ]
            ],
            [
                "name": "hot_purge_module",
                "description": "BEAM-style code:purge: unload the Old version of a hot-loaded module once in-flight calls drain.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "module": ["type": "string", "description": "Loaded module name."],
                        "force": ["type": "boolean", "description": "Detach Old even if calls are in-flight."]
                    ],
                    "required": ["module"]
                ]
            ],
            [
                "name": "hot_unload_module",
                "description": "Remove a hot-loaded module completely so it is no longer restored at startup.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "module": ["type": "string", "description": "Module name."],
                        "force": ["type": "boolean", "description": "Remove it even if calls are in flight."]
                    ],
                    "required": ["module"]
                ]
            ],
            [
                "name": "jepa_learn",
                "description": "Train JEPA on recorded tool and AutoLoop episodes. New weights are kept only if they improve on held-out episodes.",
                "inputSchema": ["type": "object", "properties": [:], "required": []]
            ],
            [
                "name": "hot_upgrade",
                "description": "Level 2 .appup/.relup stateful application upgrade: suspend/drain, transactional SQLite migrations + KV state transforms + module code_change/3, optional zero-downtime execv, resume.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "release_id": ["type": "string"],
                        "to_version": ["type": "string"],
                        "sql_migrations": ["type": "array"],
                        "kv_state_transforms": ["type": "array"],
                        "module_upgrades": ["type": "array"]
                    ],
                    "required": ["to_version"]
                ]
            ],
            [
                "name": "hot_patch_apply",
                "description": "Level 3 otp_patch_apply: verify runtime_dependencies & SHA-256 checksums, snapshot backup, apply patch bundle atomically, and run sanity_check().",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "bundle_path": ["type": "string", "description": "Path to patch directory or patch.json."]
                    ],
                    "required": ["bundle_path"]
                ]
            ],
            [
                "name": "hot_sanity_check",
                "description": "Level 3 system_information:sanity_check(): verify SQLite integrity, FTS5, loaded hot modules, and applied patch checksums.",
                "inputSchema": ["type": "object", "properties": [:], "required": []]
            ],
            [
                "name": "jepa_status",
                "description": "Inspect Zigvee's 100% Swift Joint-Embedding Predictive Architecture (JEPA) world model, EMA target encoder, collapse diagnostics, and episodic memory count.",
                "inputSchema": ["type": "object", "properties": [:], "required": []]
            ],
            [
                "name": "jepa_encode",
                "description": "Encode text/state into JEPA's 64-dim latent embedding space using either the trainable Context Encoder or stop-gradient EMA Target Encoder.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "Input text or state description."],
                        "role": ["type": "string", "description": "context (default) or target (EMA stop-gradient)."]
                    ],
                    "required": ["text"]
                ]
            ],
            [
                "name": "jepa_predict",
                "description": "Predict future/masked target embeddings from context + optional action(s) in JEPA latent space (and compare against actual_target if provided).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "context": ["type": "string", "description": "Visible context or current state."],
                        "action": ["type": "string", "description": "Optional action/transition conditioning."],
                        "steps": ["type": "array", "description": "Optional multi-step action rollout list."],
                        "actual_target": ["type": "string", "description": "Optional actual target to compute latent prediction energy."]
                    ],
                    "required": ["context"]
                ]
            ],
            [
                "name": "jepa_train",
                "description": "Run self-supervised JEPA training on {context, action?, target} pairs with stop-gradient EMA target encoder updates & anti-collapse variance regularization.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "pairs": ["type": "array", "description": "Array of {context, action?, target} objects."],
                        "epochs": ["type": "integer"],
                        "lr": ["type": "number"],
                        "ema_decay": ["type": "number"]
                    ],
                    "required": ["pairs"]
                ]
            ],
            [
                "name": "jepa_critic",
                "description": "Agentic JEPA Cost/Critic module: evaluate a candidate claim/response in embedding space against context, world-model prediction, evidence, and zigvee.db memory to flag hallucinations.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "context": ["type": "string"],
                        "candidate": ["type": "string"],
                        "action": ["type": "string"],
                        "evidence": ["type": "array"],
                        "use_memory": ["type": "boolean"]
                    ],
                    "required": ["context", "candidate"]
                ]
            ],
            [
                "name": "jepa_plan",
                "description": "Agentic JEPA Multi-Step Latent Planner: roll out candidate action plans in embedding space and rank them by terminal goal energy, constraint avoidance, and memory prior.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "current_state": ["type": "string"],
                        "goal_state": ["type": "string"],
                        "candidate_plans": ["type": "array"],
                        "constraints": ["type": "array"]
                    ],
                    "required": ["current_state", "goal_state", "candidate_plans"]
                ]
            ],
            [
                "name": "jepa_memory",
                "description": "Store or search episodic latent memories (state, action, outcome, reward) in zigvee.db for JEPA world-model grounding and planning.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "If set without 'state', searches semantic memories."],
                        "state": ["type": "string"],
                        "action": ["type": "string"],
                        "outcome": ["type": "string"],
                        "reward": ["type": "number"],
                        "limit": ["type": "integer"]
                    ],
                    "required": []
                ]
            ],
            [
                "name": "autoloop_post_feature",
                "description": "Post a new feature request into zigvee.db (status=requested) so the AutoLoop prioritizes building, testing, and committing it.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "title": ["type": "string"],
                        "description": ["type": "string"],
                        "target_file": ["type": "string"],
                        "category": ["type": "string"],
                        "rationale": ["type": "string"]
                    ],
                    "required": ["title"]
                ]
            ],
            [
                "name": "autoloop_list_features",
                "description": "List all AutoLoop feature requests, built/committed features, and status counts from zigvee.db.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "status": ["type": "string", "description": "Optional status filter: requested, in_progress, committed, proposed, reverted, rejected."]
                    ],
                    "required": []
                ]
            ],
            [
                "name": "autoloop_set_workspace",
                "description": "Configure the local codebase directory path that zigvee --autoloop should improve (persisted in zigvee.db).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "workspace_dir": ["type": "string", "description": "Absolute path to the SwiftPM/git project directory."]
                    ],
                    "required": ["workspace_dir"]
                ]
            ]
        ]
    }

    private func handleMCPJSONRPC(fd: Int32, body: Data, mayRunCode: Bool) async {
        guard let rpc = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32700, "message": "Invalid JSON-RPC payload"]
            ])
            return
        }

        let idVal: Any = rpc["id"] ?? NSNull()
        let method = (rpc["method"] as? String) ?? ""
        let params = (rpc["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            let models = await availableModelNames()
            let imgModels = availableImageModelURLs()
            let imgReady = (findSDCLIBinary() != nil) && !imgModels.isEmpty
            let musicInfo = availableMusicCapabilities()
            let videoReady = findFFmpegBinary() != nil
            sendJSON(fd: fd, object: [
                "jsonrpc": "2.0",
                "id": idVal,
                "result": [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [
                        "tools": [:],
                        "sampling": [:],
                        "image_generation": ["available": imgReady],
                        "music_generation": ["available": musicInfo.available],
                        "video_generation": ["available": videoReady]
                    ],
                    "serverInfo": [
                        "name": config.serverName,
                        "version": AppMetadata.version
                    ],
                    "models": models,
                    "imageModels": imgModels.map(\.lastPathComponent),
                    "musicModels": musicInfo.models
                ]
            ])

        case "notifications/initialized", "ping":
            sendJSON(fd: fd, object: [
                "jsonrpc": "2.0",
                "id": idVal,
                "result": [:]
            ])

        case "tools/list":
            sendJSON(fd: fd, object: [
                "jsonrpc": "2.0",
                "id": idVal,
                "result": ["tools": toolSpecs()]
            ])

        case "tools/call":
            let toolName = (params["name"] as? String) ?? ""
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            if isCodeTool(toolName) && !mayRunCode {
                sendJSON(fd: fd, object: ["jsonrpc": "2.0", "id": idVal, "error": ["code": -32001, "message": Self.codeAccessMessage]])
                return
            }
            if toolName == "generate_image" {
                let prompt = ((args["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty else {
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "error": ["code": -32602, "message": "Missing required 'prompt' argument."]
                    ])
                    return
                }
                let neg = (args["negative_prompt"] as? String) ?? ""
                let w = args["width"] as? Int
                let h = args["height"] as? Int
                let steps = args["steps"] as? Int
                let cfgScale = args["cfg_scale"] as? Double
                let reqModel = args["model"] as? String
                do {
                    let result = try await generateImageOnHost(
                        prompt: prompt,
                        negativePrompt: neg,
                        width: w,
                        height: h,
                        steps: steps,
                        cfgScale: cfgScale,
                        requestedModel: reqModel
                    )
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "result": [
                            "content": [
                                [
                                    "type": "image",
                                    "data": result.pngData.base64EncodedString(),
                                    "mimeType": "image/png"
                                ],
                                [
                                    "type": "text",
                                    "text": "Generated \(result.width)x\(result.height) image using \(result.modelName)."
                                ]
                            ],
                            "meta": [
                                "model": result.modelName,
                                "width": result.width,
                                "height": result.height
                            ]
                        ]
                    ])
                } catch {
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "error": ["code": -32000, "message": error.localizedDescription]
                    ])
                }
                return
            }
            if toolName == "generate_music" {
                let prompt = ((args["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty else {
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "error": ["code": -32602, "message": "Missing required 'prompt' argument."]
                    ])
                    return
                }
                do {
                    let result = try await generateMusicOnHost(
                        prompt: prompt,
                        lyrics: (args["lyrics"] as? String) ?? "",
                        instrumental: (args["instrumental"] as? Bool) ?? false,
                        duration: args["duration"] as? Int,
                        bpm: args["bpm"] as? Int,
                        keyScale: (args["key_scale"] as? String) ?? "",
                        language: (args["vocal_language"] as? String) ?? "en",
                        format: (args["format"] as? String) ?? "mp3"
                    )
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "result": [
                            "content": [
                                [
                                    "type": "audio",
                                    "data": result.audioData.base64EncodedString(),
                                    "mimeType": result.mimeType
                                ],
                                [
                                    "type": "text",
                                    "text": "Generated \(result.durationSeconds)s \(result.format.uppercased()) song in \(result.elapsedSeconds)s."
                                ]
                            ],
                            "meta": [
                                "format": result.format,
                                "duration": result.durationSeconds,
                                "seconds": result.elapsedSeconds,
                                "lyrics": result.lyrics,
                                "model": result.modelName
                            ]
                        ]
                    ])
                } catch {
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "error": ["code": -32000, "message": error.localizedDescription]
                    ])
                }
                return
            }
            if toolName == "generate_video" {
                let prompt = ((args["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty else {
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "error": ["code": -32602, "message": "Missing required 'prompt' argument."]
                    ])
                    return
                }
                let imgData = (args["image_base64"] as? String).flatMap { Data(base64Encoded: $0) }
                let audData = (args["audio_base64"] as? String).flatMap { Data(base64Encoded: $0) }
                do {
                    let result = try await generateVideoOnHost(
                        prompt: prompt,
                        duration: args["duration"] as? Int,
                        width: args["width"] as? Int,
                        height: args["height"] as? Int,
                        fps: args["fps"] as? Int,
                        imageData: imgData,
                        audioData: audData,
                        audioFormat: (args["audio_format"] as? String) ?? "mp3"
                    )
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "result": [
                            "content": [
                                [
                                    "type": "video",
                                    "data": result.videoData.base64EncodedString(),
                                    "mimeType": "video/mp4"
                                ],
                                [
                                    "type": "text",
                                    "text": "Generated \(result.width)x\(result.height) \(result.durationSeconds)s MP4 video in \(result.elapsedSeconds)s."
                                ]
                            ],
                            "meta": [
                                "format": "mp4",
                                "width": result.width,
                                "height": result.height,
                                "duration": result.durationSeconds,
                                "seconds": result.elapsedSeconds,
                                "has_audio": result.hasAudio
                            ]
                        ]
                    ])
                } catch {
                    sendJSON(fd: fd, object: [
                        "jsonrpc": "2.0",
                        "id": idVal,
                        "error": ["code": -32000, "message": error.localizedDescription]
                    ])
                }
                return
            }
            let output = executeBuiltInMCPTool(name: toolName, args: args)
            sendJSON(fd: fd, object: [
                "jsonrpc": "2.0",
                "id": idVal,
                "result": [
                    "content": [
                        ["type": "text", "text": output]
                    ]
                ]
            ])

        case "sampling/createMessage":
            await handleMCPSampling(fd: fd, idVal: idVal, params: params)

        default:
            sendJSON(fd: fd, object: [
                "jsonrpc": "2.0",
                "id": idVal,
                "error": ["code": -32601, "message": "Method not found: \(method)"]
            ])
        }
    }

    private func executeBuiltInMCPTool(name: String, args: [String: Any]) -> String {
        // `tool_*` modules add or replace tools here too, but never the hot_* tools that manage them.
        if !name.hasPrefix("hot_"), let hot = runtime?.runHotTool(name: name, args: args) { return hot.result }
        switch name {
        case "system_info":
            let p = ProcessInfo.processInfo
            let uptimeMin = Int(p.systemUptime / 60)
            let memGiB = String(format: "%.2f GiB", Double(p.physicalMemory) / pow(1024.0, 3.0))
            return """
            Host: \(p.hostName)
            OS: \(p.operatingSystemVersionString)
            CPU Cores: \(p.processorCount)
            Physical Memory: \(memGiB)
            Uptime: \(uptimeMin) minutes
            Server: \(config.serverName) v\(AppMetadata.version) (Swift)
            """

        case "disk_usage":
            #if os(Windows)
            // No `df` on Windows: report each mounted volume via FileManager.
            let volumeKeys: [URLResourceKey] = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: volumeKeys, options: []) ?? []
            let gib = pow(1024.0, 3.0)
            let rows = volumes.compactMap { url -> String? in
                guard let values = try? url.resourceValues(forKeys: Set(volumeKeys)),
                      let total = values.volumeTotalCapacity, total > 0,
                      let free = values.volumeAvailableCapacity else { return nil }
                let used = Double(total - free) / Double(total) * 100.0
                return String(format: "%@  %.1f GiB total  %.1f GiB free  %.0f%% used", url.path, Double(total) / gib, Double(free) / gib, used)
            }
            return rows.isEmpty ? "No volumes reported." : rows.joined(separator: "\n")
            #else
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/df")
            proc.arguments = ["-h", "/"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                proc.waitUntilExit()
                return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "No output"
            } catch {
                return "Failed to run df: \(error.localizedDescription)"
            }
            #endif

        case "memory_list":
            let files = memoryStore.listFiles()
            if files.isEmpty {
                return "No memory files saved in \(memoryStore.directory.path)."
            }
            return files.map { "- \($0.name) (\($0.bytes) bytes)" }.joined(separator: "\n")

        case "memory_read":
            let topic = args["topic"] as? String
            do {
                return try memoryStore.read(topic: topic)
            } catch {
                return "Error reading memory: \(error.localizedDescription)"
            }

        case "memory_write":
            let entry = ((args["entry"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else {
                return "Error writing memory: 'entry' must not be empty."
            }
            let topic = (args["topic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let url = try memoryStore.appendEntry(topic: (topic?.isEmpty == false) ? topic : nil, entry: entry)
                return "Saved entry to \(url.lastPathComponent)."
            } catch {
                return "Error writing memory: \(error.localizedDescription)"
            }

        case "hot_status":
            return Self.prettyJSONString(hotSwap.statusSnapshot())

        case "hot_sanity_check":
            return Self.prettyJSONString(hotSwap.patchManager.sanityCheck())

        case "hot_load_module":
            do {
                let name = (args["name"] as? String) ?? ""
                let version = args["version"] as? String
                let autoPurge = (args["auto_purge_old"] as? Bool) ?? false
                let extra = args["code_change_extra"] as? String
                let res: [String: Any]
                if let src = args["swift_source"] as? String, !src.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    res = try hotSwap.moduleManager.compileAndLoadModule(name: name, version: version, swiftSource: src, autoPurgeOld: autoPurge, codeChangeExtra: extra)
                } else if let lib = args["library_path"] as? String, !lib.isEmpty {
                    res = try hotSwap.moduleManager.loadModule(name: name, version: version, libraryPath: lib, autoPurgeOld: autoPurge, codeChangeExtra: extra)
                } else {
                    return "Error: provide 'library_path' or 'swift_source'."
                }
                return Self.prettyJSONString(res)
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "hot_invoke_module":
            do {
                let mod = (args["module"] as? String) ?? (args["name"] as? String) ?? ""
                let action = (args["action"] as? String) ?? "default"
                let payload = (args["payload"] as? String) ?? "{}"
                let res = try hotSwap.moduleManager.invokeModule(name: mod, action: action, payload: payload)
                return Self.prettyJSONString(res)
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "hot_purge_module":
            do {
                let mod = (args["module"] as? String) ?? (args["name"] as? String) ?? ""
                let force = (args["force"] as? Bool) ?? false
                let res = try hotSwap.moduleManager.purgeOld(name: mod, force: force)
                return Self.prettyJSONString(res)
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "hot_unload_module":
            do {
                return Self.prettyJSONString(try hotSwap.moduleManager.unloadModule(
                    name: (args["module"] as? String) ?? "", force: (args["force"] as? Bool) ?? false))
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "jepa_learn":
            do { return Self.prettyJSONString(try jepa.learnFromEpisodes()) } catch { return "Error: \(error.localizedDescription)" }

        case "hot_upgrade":
            do {
                let manifest = try AppUpgradeManifest.parse(from: args)
                let res = try hotSwap.releaseHandler.applyUpgrade(manifest)
                return Self.prettyJSONString(res)
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "hot_patch_apply":
            do {
                guard let path = (args["bundle_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
                    return "Error: 'bundle_path' is required."
                }
                let res = try hotSwap.patchManager.applyPatchBundle(bundleDir: expandPath(path))
                return Self.prettyJSONString(res)
            } catch {
                return "Error: \(error.localizedDescription)"
            }

        case "jepa_status":
            return Self.prettyJSONString(jepa.statusSnapshot())

        case "jepa_encode":
            do {
                let text = (args["text"] as? String) ?? ""
                let role = (args["role"] as? String) ?? "context"
                let raw = args["features"] as? [Double]
                return Self.prettyJSONString(try jepa.encode(text: text, role: role, rawFeatures: raw))
            } catch { return "Error: \(error.localizedDescription)" }

        case "jepa_predict":
            do {
                let ctx = (args["context"] as? String) ?? ""
                let act = (args["action"] as? String) ?? ""
                let steps = (args["steps"] as? [String]) ?? []
                let tgt = args["actual_target"] as? String
                return Self.prettyJSONString(try jepa.predict(context: ctx, action: act, actualTarget: tgt, steps: steps))
            } catch { return "Error: \(error.localizedDescription)" }

        case "jepa_train":
            do {
                let rawPairs = (args["pairs"] as? [[String: Any]]) ?? []
                let pairs = rawPairs.compactMap { p -> JEPATrainingPair? in
                    guard let c = p["context"] as? String, let t = p["target"] as? String else { return nil }
                    return JEPATrainingPair(context: c, action: (p["action"] as? String) ?? "", target: t)
                }
                let epochs = (args["epochs"] as? Int) ?? 1
                let lr = (args["lr"] as? Double) ?? 0.04
                let ema = args["ema_decay"] as? Double
                return Self.prettyJSONString(try jepa.train(pairs: pairs, epochs: epochs, learningRate: lr, emaDecayOverride: ema))
            } catch { return "Error: \(error.localizedDescription)" }

        case "jepa_critic":
            do {
                let ctx = (args["context"] as? String) ?? ""
                let cand = (args["candidate"] as? String) ?? ""
                let act = (args["action"] as? String) ?? ""
                let ev = (args["evidence"] as? [String]) ?? []
                let useMem = (args["use_memory"] as? Bool) ?? true
                return Self.prettyJSONString(try jepa.evaluateCritic(context: ctx, candidate: cand, action: act, evidence: ev, useMemory: useMem))
            } catch { return "Error: \(error.localizedDescription)" }

        case "jepa_plan":
            do {
                let cur = (args["current_state"] as? String) ?? ""
                let goal = (args["goal_state"] as? String) ?? ""
                let constraints = (args["constraints"] as? [String]) ?? []
                let plans = Self.parseJEPACandidatePlans(args["candidate_plans"])
                return Self.prettyJSONString(try jepa.plan(currentState: cur, goalState: goal, candidatePlans: plans, constraints: constraints))
            } catch { return "Error: \(error.localizedDescription)" }

        case "jepa_memory":
            do {
                if let q = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !q.isEmpty,
                   ((args["state"] as? String)?.isEmpty ?? true) {
                    return Self.prettyJSONString(try jepa.searchMemories(query: q, limit: (args["limit"] as? Int) ?? 5))
                }
                let state = (args["state"] as? String) ?? ""
                let action = (args["action"] as? String) ?? ""
                let outcome = (args["outcome"] as? String) ?? ""
                let reward = (args["reward"] as? Double) ?? Double((args["reward"] as? Int) ?? 0)
                let tags = (args["tags"] as? [String]) ?? []
                return Self.prettyJSONString(try jepa.storeMemory(state: state, action: action, outcome: outcome, reward: reward, tags: tags))
            } catch { return "Error: \(error.localizedDescription)" }

        case "autoloop_post_feature":
            guard let db = database else { return "Error: zigvee.db unavailable." }
            let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return "Error: 'title' is required." }
            let desc = (args["description"] as? String) ?? ""
            let target = (args["target_file"] as? String) ?? ""
            let cat = ((args["category"] as? String) ?? "feature").lowercased()
            let rat = (args["rationale"] as? String) ?? ""
            let id = "req-\(UUID().uuidString.prefix(8).lowercased())"
            do {
                try db.upsertAutoLoopFeature(id: id, title: title, category: cat, status: "requested", targetFile: target, description: desc, rationale: rat)
                return Self.prettyJSONString(["ok": true, "id": id, "title": title, "status": "requested", "targetFile": target])
            } catch { return "Error: \(error.localizedDescription)" }

        case "autoloop_list_features":
            guard let db = database else { return "Error: zigvee.db unavailable." }
            let status = args["status"] as? String
            let list = db.listAutoLoopFeatures(limit: 100, status: status)
            return Self.prettyJSONString(["count": list.count, "counts_by_status": db.autoLoopFeatureStatusCounts(), "features": list])

        case "autoloop_set_workspace":
            guard let db = database else { return "Error: zigvee.db unavailable." }
            let rawDir = ((args["workspace_dir"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawDir.isEmpty else { return "Error: 'workspace_dir' is required." }
            let expanded = expandPath(rawDir).standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded.path, isDirectory: &isDir), isDir.boolValue else {
                return "Error: Directory does not exist: \(expanded.path)"
            }
            do {
                try AutoLoop.saveWorkspaceDirectory(expanded.path, database: db)
                return Self.prettyJSONString(buildAutoLoopConfigPayload())
            } catch { return "Error: \(error.localizedDescription)" }

        default:
            return "Unknown MCP tool: \(name)"
        }
    }

    private func handleMCPSampling(fd: Int32, idVal: Any, params: [String: Any]) async {
        var chatMsgs: [[String: Any]] = []
        if let sys = params["systemPrompt"] as? String, !sys.isEmpty {
            chatMsgs.append(["role": "system", "content": sys])
        }
        if let rawMsgs = params["messages"] as? [[String: Any]] {
            for m in rawMsgs {
                let role = (m["role"] as? String) ?? "user"
                let text: String
                if let cObj = m["content"] as? [String: Any], let t = cObj["text"] as? String {
                    text = t
                } else if let s = m["content"] as? String {
                    text = s
                } else {
                    text = ""
                }
                chatMsgs.append(["role": role, "content": text])
            }
        }
        let temp = (params["temperature"] as? Double) ?? 0.7
        let maxTok = (params["maxTokens"] as? Int) ?? 1024

        if let active = engineProvider() {
            do {
                let res = try await active.engine.generate(
                    messages: chatMsgs,
                    tools: nil,
                    temperature: temp,
                    maxTokens: maxTok,
                    enableThinking: false,
                    callbacks: StreamCallbacks()
                )
                let promptToks = (res.timings["prompt_n"] as? Int) ?? 0
                let outToks = (res.timings["predicted_n"] as? Int) ?? 0
                sendJSON(fd: fd, object: [
                    "jsonrpc": "2.0",
                    "id": idVal,
                    "result": [
                        "role": "assistant",
                        "model": active.modelName,
                        "content": ["type": "text", "text": res.content],
                        "usage": [
                            "prompt_tokens": promptToks,
                            "completion_tokens": outToks
                        ]
                    ]
                ])
                return
            } catch {
                sendJSON(fd: fd, object: [
                    "jsonrpc": "2.0",
                    "id": idVal,
                    "error": ["code": -32000, "message": error.localizedDescription]
                ])
                return
            }
        }

        if let upstream = config.upstreamBaseURL {
            do {
                let (text, modelUsed, usage) = try await callUpstreamNonStreaming(
                    baseURL: upstream,
                    requestedModel: nil,
                    messages: chatMsgs,
                    temperature: temp,
                    maxTokens: maxTok
                )
                sendJSON(fd: fd, object: [
                    "jsonrpc": "2.0",
                    "id": idVal,
                    "result": [
                        "role": "assistant",
                        "model": modelUsed,
                        "content": ["type": "text", "text": text],
                        "usage": usage
                    ]
                ])
                return
            } catch {
                sendJSON(fd: fd, object: [
                    "jsonrpc": "2.0",
                    "id": idVal,
                    "error": ["code": -32000, "message": error.localizedDescription]
                ])
                return
            }
        }

        sendJSON(fd: fd, object: [
            "jsonrpc": "2.0",
            "id": idVal,
            "error": ["code": -32001, "message": "No local GGUF model loaded or upstream server configured."]
        ])
    }

    // MARK: - OpenAI-Compatible /v1/chat/completions

    private func handleChatCompletions(fd: Int32, body: Data) async {
        guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let messages = payload["messages"] as? [[String: Any]] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Invalid JSON body or missing 'messages' array."]
            ])
            return
        }

        let stream = (payload["stream"] as? Bool) ?? false
        let temperature = (payload["temperature"] as? Double) ?? 0.7
        let topP = (payload["top_p"] as? Double) ?? 0.95
        let maxTokens = (payload["max_tokens"] as? Int) ?? 1024
        let requestedModel = payload["model"] as? String
        let reqTools = payload["tools"] as? [[String: Any]]

        if let active = engineProvider() {
            let modelName = active.modelName
            let completionID = "chatcmpl-\(UUID().uuidString.prefix(12))"
            let created = Int(Date().timeIntervalSince1970)

            if stream {
                guard beginSSE(fd: fd) else { return }
                final class SSEWriterState: @unchecked Sendable {
                    let lock = NSLock()
                    var alive = true
                }
                let writerState = SSEWriterState()
                let callbacks = StreamCallbacks(
                    onThinking: { chunk in
                        writerState.lock.lock()
                        defer { writerState.lock.unlock() }
                        guard writerState.alive else { return }
                        let ev: [String: Any] = [
                            "id": completionID,
                            "object": "chat.completion.chunk",
                            "created": created,
                            "model": modelName,
                            "choices": [[
                                "index": 0,
                                "delta": ["reasoning_content": chunk],
                                "finish_reason": NSNull()
                            ]]
                        ]
                        writerState.alive = self.sendSSEJSON(fd: fd, object: ev)
                    },
                    onContent: { chunk in
                        writerState.lock.lock()
                        defer { writerState.lock.unlock() }
                        guard writerState.alive else { return }
                        let ev: [String: Any] = [
                            "id": completionID,
                            "object": "chat.completion.chunk",
                            "created": created,
                            "model": modelName,
                            "choices": [[
                                "index": 0,
                                "delta": ["content": chunk],
                                "finish_reason": NSNull()
                            ]]
                        ]
                        writerState.alive = self.sendSSEJSON(fd: fd, object: ev)
                    }
                )

                do {
                    let res = try await active.engine.generate(
                        messages: messages,
                        tools: reqTools,
                        temperature: temperature,
                        maxTokens: maxTokens,
                        enableThinking: false,
                        topP: topP,
                        callbacks: callbacks
                    )
                    let promptToks = (res.timings["prompt_n"] as? Int) ?? 0
                    let outToks = (res.timings["predicted_n"] as? Int) ?? 0
                    var finalChoice: [String: Any] = [
                        "index": 0,
                        "delta": [:],
                        "finish_reason": res.toolCalls.isEmpty ? "stop" : "tool_calls"
                    ]
                    if !res.toolCalls.isEmpty {
                        let tcPayload: [[String: Any]] = res.toolCalls.enumerated().map { idx, tc in
                            [
                                "index": idx,
                                "id": tc.id,
                                "type": tc.type,
                                "function": ["name": tc.name, "arguments": tc.arguments]
                            ]
                        }
                        finalChoice["delta"] = ["tool_calls": tcPayload]
                    }
                    let finalEv: [String: Any] = [
                        "id": completionID,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": modelName,
                        "choices": [finalChoice],
                        "usage": [
                            "prompt_tokens": promptToks,
                            "completion_tokens": outToks,
                            "total_tokens": promptToks + outToks
                        ]
                    ]
                    _ = sendSSEJSON(fd: fd, object: finalEv)
                    _ = sendAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
                } catch {
                    _ = sendSSEJSON(fd: fd, object: ["error": ["message": error.localizedDescription]])
                    _ = sendAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
                }
                return
            } else {
                do {
                    let res = try await active.engine.generate(
                        messages: messages,
                        tools: reqTools,
                        temperature: temperature,
                        maxTokens: maxTokens,
                        enableThinking: false,
                        topP: topP,
                        callbacks: StreamCallbacks()
                    )
                    let promptToks = (res.timings["prompt_n"] as? Int) ?? 0
                    let outToks = (res.timings["predicted_n"] as? Int) ?? 0
                    sendJSON(fd: fd, object: [
                        "id": completionID,
                        "object": "chat.completion",
                        "created": created,
                        "model": modelName,
                        "choices": [[
                            "index": 0,
                            "message": ["role": "assistant", "content": res.content],
                            "finish_reason": "stop"
                        ]],
                        "usage": [
                            "prompt_tokens": promptToks,
                            "completion_tokens": outToks,
                            "total_tokens": promptToks + outToks
                        ]
                    ])
                } catch {
                    sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                        "error": ["message": error.localizedDescription]
                    ])
                }
                return
            }
        }

        // Optional upstream OpenAI-compatible proxy (e.g. Ollama)
        if let upstream = config.upstreamBaseURL {
            let lastUserMsg = messages.last(where: { ($0["role"] as? String) == "user" })?["content"] as? String ?? ""
            let preview = lastUserMsg.replacingOccurrences(of: "\n", with: " ").prefix(100)
            let chatLabel = "LLM: \(requestedModel ?? "default")"
            let chatTaskID = taskTracker.enqueue(kind: "chat", label: chatLabel, prompt: String(preview))
            taskTracker.markRunning(id: chatTaskID, stage: "Generating completion via \(upstream.host ?? "upstream")…")
            if stream {
                do {
                    guard beginSSE(fd: fd) else {
                        taskTracker.fail(id: chatTaskID, error: "Client disconnected")
                        return
                    }
                    let (modelUsed, outToks) = try await callUpstreamStreaming(
                        fd: fd,
                        baseURL: upstream,
                        requestedModel: requestedModel,
                        messages: messages,
                        temperature: temperature,
                        maxTokens: maxTokens,
                        onProgress: { toks in
                            self.taskTracker.updateStage(id: chatTaskID, stage: "Streaming live tokens (\(toks) tok)…")
                        }
                    )
                    taskTracker.finish(id: chatTaskID, summary: "Done (\(modelUsed), \(outToks) tok)")
                } catch {
                    taskTracker.fail(id: chatTaskID, error: error.localizedDescription)
                    _ = sendAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
                }
                return
            }
            do {
                let (text, modelUsed, usage) = try await callUpstreamNonStreaming(
                    baseURL: upstream,
                    requestedModel: requestedModel,
                    messages: messages,
                    temperature: temperature,
                    maxTokens: maxTokens
                )
                let outToks = (usage["completion_tokens"] as? Int) ?? max(1, text.count / 4)
                taskTracker.finish(id: chatTaskID, summary: "Done (\(modelUsed), \(outToks) tok)")
                let completionID = "chatcmpl-\(UUID().uuidString.prefix(12))"
                let created = Int(Date().timeIntervalSince1970)
                sendJSON(fd: fd, object: [
                    "id": completionID,
                    "object": "chat.completion",
                    "created": created,
                    "model": modelUsed,
                    "choices": [[
                        "index": 0,
                        "message": ["role": "assistant", "content": text],
                        "finish_reason": "stop"
                    ]],
                    "usage": usage
                ])
            } catch {
                taskTracker.fail(id: chatTaskID, error: error.localizedDescription)
                sendJSON(fd: fd, status: 502, statusText: "Bad Gateway", object: [
                    "error": ["message": "Upstream error: \(error.localizedDescription)"]
                ])
            }
            return
        }

        sendJSON(fd: fd, status: 503, statusText: "Service Unavailable", object: [
            "error": ["message": "No local GGUF model is loaded in the MCP server. Load a local model or pass --model / --mcp-upstream."]
        ])
    }

    // MARK: - OpenAI-Compatible /v1/images/generations & Host Diffusion

    func findSDCLIBinary() -> URL? {
        let fm = FileManager.default
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = [
            "/usr/local/bin/sd-cli",
            "\(home)/.local/bin/sd-cli",
            "/opt/homebrew/bin/sd-cli",
            "/usr/bin/sd-cli",
            "/usr/local/bin/sd",
            "\(home)/.local/bin/sd"
        ]
        #if os(Windows)
        candidates = ["\(home)/.local/bin/sd-cli.exe", "\(home)/.local/bin/sd.exe"]
        let envPath = ProcessInfo.processInfo.environment
        if let pathEnv = envPath["PATH"] ?? envPath["Path"] {
            for dir in pathEnv.split(separator: ";") {
                candidates.append("\(dir)/sd-cli.exe")
                candidates.append("\(dir)/sd.exe")
            }
        }
        #else
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/sd-cli")
            }
        }
        #endif
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return URL(fileURLWithPath: c)
        }
        return nil
    }

    func availableImageModelURLs() -> [URL] {
        let fm = FileManager.default
        var results: [URL] = []
        var seen: Set<String> = []
        let exts: Set<String> = ["gguf", "safetensors", "ckpt"]

        func appendIfValid(_ url: URL) {
            let std = url.standardizedFileURL
            guard fm.fileExists(atPath: std.path),
                  exts.contains(std.pathExtension.lowercased()),
                  !seen.contains(std.path) else { return }
            seen.insert(std.path)
            results.append(std)
        }

        if let explicit = config.imageModelPath {
            appendIfValid(explicit)
        }

        var searchDirs: [URL] = []
        if let customDir = config.imageModelsDir {
            searchDirs.append(customDir)
        }
        searchDirs.append(expandPath("~/models/image_models"))
        searchDirs.append(expandPath("~/Downloads/source/image_models"))
        searchDirs.append(URL(fileURLWithPath: "/usr/local/share/local-ai/image_models"))

        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            for item in items.sorted(by: { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }) {
                appendIfValid(item)
            }
        }
        return results
    }

    private func resolveImageModelURL(requested: String?) -> URL? {
        let models = availableImageModelURLs()
        guard !models.isEmpty else { return nil }
        if let req = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty, req.lowercased() != "default" {
            let lower = req.lowercased()
            if let exact = models.first(where: { $0.lastPathComponent.lowercased() == lower }) {
                return exact
            }
            if let partial = models.first(where: { $0.lastPathComponent.lowercased().contains(lower) }) {
                return partial
            }
        }
        return models.first
    }

    private static func clampDiffusionDim(_ raw: Int) -> Int {
        let clamped = max(128, min(768, raw))
        return max(128, (clamped / 64) * 64)
    }

    private static func parseSizeString(_ size: String?) -> (width: Int, height: Int)? {
        guard let raw = size?.lowercased().replacingOccurrences(of: "×", with: "x").replacingOccurrences(of: "*", with: "x").replacingOccurrences(of: "by", with: "x").filter({ !$0.isWhitespace }),
              raw.contains("x") else { return nil }
        let parts = raw.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
        return (clampDiffusionDim(w), clampDiffusionDim(h))
    }

    func generateImageOnHost(
        prompt: String,
        negativePrompt: String,
        width: Int?,
        height: Int?,
        steps: Int?,
        cfgScale: Double?,
        requestedModel: String?
    ) async throws -> (pngData: Data, modelName: String, width: Int, height: Int) {
        guard let sdCLI = findSDCLIBinary() else {
            throw NSError(
                domain: "BuiltInMCPServer",
                code: 501,
                userInfo: [NSLocalizedDescriptionKey: "Image generation is not configured on this MCP server (sd-cli not found in /usr/local/bin or ~/.local/bin)."]
            )
        }
        guard let modelURL = resolveImageModelURL(requested: requestedModel) else {
            throw NSError(
                domain: "BuiltInMCPServer",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No image diffusion model (.gguf/.safetensors) found on this MCP server (expected in ~/models/image_models or --image-model)."]
            )
        }

        #if os(macOS)
        let defaultDim = 512
        let defaultStandardSteps = 16
        #else
        let defaultDim = 384
        let defaultStandardSteps = 8
        #endif

        let isTurbo = modelURL.lastPathComponent.lowercased().contains("turbo")
        let finalW = Self.clampDiffusionDim(width ?? defaultDim)
        let finalH = Self.clampDiffusionDim(height ?? defaultDim)
        let finalSteps = max(1, min(30, steps ?? (isTurbo ? 4 : defaultStandardSteps)))
        let finalCFG = cfgScale ?? (isTurbo ? 1.0 : 7.0)
        let cleanNeg = negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        let taskID = taskTracker.enqueue(kind: "image", label: "Picture (\(finalW)x\(finalH), \(finalSteps) steps)", prompt: prompt)
        let tracker = taskTracker

        do {
            let res: (Data, String, Int, Int) = try await imageGenGate.run {
                tracker.markRunning(id: taskID, stage: "Running diffusion (\(modelURL.lastPathComponent), \(finalSteps) steps)")
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("mcp-img-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: tmpURL) }

                var args = [
                    "-m", modelURL.path,
                    "-p", prompt,
                    "-W", String(finalW),
                    "-H", String(finalH),
                    "--steps", String(finalSteps),
                    "--cfg-scale", String(format: "%.1f", finalCFG),
                    "--vae-tiling",
                    "-o", tmpURL.path
                ]
                #if !os(macOS)
                args.append(contentsOf: ["-t", String(max(1, ProcessInfo.processInfo.processorCount))])
                #endif
                if !cleanNeg.isEmpty {
                    args.append(contentsOf: ["-n", cleanNeg])
                }

                let (status, combinedLog) = try await Task.detached(priority: .userInitiated) { () -> (Int32, String) in
                    let proc = Process()
                    proc.executableURL = sdCLI
                    proc.arguments = args
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe
                    try proc.run()
                    proc.waitUntilExit()
                    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let text = (String(data: errData, encoding: .utf8) ?? "") + "\n" + (String(data: outData, encoding: .utf8) ?? "")
                    return (proc.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
                }.value

                guard status == 0, FileManager.default.fileExists(atPath: tmpURL.path) else {
                    let tail = String(combinedLog.suffix(400))
                    throw NSError(
                        domain: "BuiltInMCPServer",
                        code: Int(status),
                        userInfo: [NSLocalizedDescriptionKey: "MCP image generation failed (exit \(status)): \(tail)"]
                    )
                }
                let pngData = try Data(contentsOf: tmpURL)
                return (pngData, modelURL.lastPathComponent, finalW, finalH)
            }
            tracker.finish(id: taskID, summary: "Done (\(res.2)x\(res.3), \(res.0.count) bytes)")
            return res
        } catch {
            tracker.fail(id: taskID, error: error.localizedDescription)
            throw error
        }
    }

    private func handleImageGenerations(fd: Int32, body: Data) async {
        guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let rawPrompt = payload["prompt"] as? String else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Invalid JSON body or missing 'prompt' string."]
            ])
            return
        }
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Image prompt cannot be empty."]
            ])
            return
        }

        let neg = (payload["negative_prompt"] as? String) ?? ""
        let reqModel = payload["model"] as? String
        let parsedSize = Self.parseSizeString(payload["size"] as? String)
        let width = (payload["width"] as? Int) ?? parsedSize?.width
        let height = (payload["height"] as? Int) ?? parsedSize?.height
        let steps = payload["steps"] as? Int
        let cfgScale = payload["cfg_scale"] as? Double

        do {
            let result = try await generateImageOnHost(
                prompt: prompt,
                negativePrompt: neg,
                width: width,
                height: height,
                steps: steps,
                cfgScale: cfgScale,
                requestedModel: reqModel
            )
            sendJSON(fd: fd, object: [
                "created": Int(Date().timeIntervalSince1970),
                "model": result.modelName,
                "width": result.width,
                "height": result.height,
                "data": [[
                    "b64_json": result.pngData.base64EncodedString(),
                    "revised_prompt": prompt
                ]]
            ])
        } catch {
            let nsErr = error as NSError
            let status = (nsErr.code == 404 || nsErr.code == 501) ? nsErr.code : 500
            let statusText = status == 404 ? "Not Found" : (status == 501 ? "Not Implemented" : "Internal Server Error")
            sendJSON(fd: fd, status: status, statusText: statusText, object: [
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    // MARK: - Host Music Generation (/v1/audio/generations) & Video Generation (/v1/videos/generations)

    private func buildHealthPayload() async -> [String: Any] {
        let models = await availableModelNames()
        let imgModels = availableImageModelURLs()
        let imgReady = (findSDCLIBinary() != nil) && !imgModels.isEmpty
        let musicInfo = availableMusicCapabilities()
        let videoReady = findFFmpegBinary() != nil
        let taskSummary = taskTracker.snapshot()
        return [
            "status": "ok",
            "server": config.serverName,
            "version": AppMetadata.version,
            "models": models,
            "image_generation": [
                "available": imgReady,
                "models": imgModels.map(\.lastPathComponent)
            ],
            "music_generation": [
                "available": musicInfo.available,
                "models": musicInfo.models
            ],
            "video_generation": [
                "available": videoReady
            ],
            "active_tasks": taskSummary["active_count"] ?? 0,
            "queued_tasks": taskSummary["queued_count"] ?? 0
        ]
    }

    func findFFmpegBinary() -> URL? {
        let fm = FileManager.default
        #if os(Windows)
        var candidates: [String] = []
        let envPath = ProcessInfo.processInfo.environment
        if let pathEnv = envPath["PATH"] ?? envPath["Path"] {
            for dir in pathEnv.split(separator: ";") {
                candidates.append("\(dir)/ffmpeg.exe")
            }
        }
        #else
        var candidates = [
            "/usr/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/opt/homebrew/bin/ffmpeg"
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/ffmpeg")
            }
        }
        #endif
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return URL(fileURLWithPath: c)
        }
        return nil
    }

    func findMusicEngineDirectory() -> URL? {
        let fm = FileManager.default
        #if os(Windows)
        let lmName = "ace-lm.exe"
        let synthName = "ace-synth.exe"
        #else
        let lmName = "ace-lm"
        let synthName = "ace-synth"
        #endif
        var candidates: [URL] = []
        if let explicit = config.musicEngineDir {
            candidates.append(explicit)
        }
        if let exeDir = Bundle.main.executableURL?.standardizedFileURL.deletingLastPathComponent() {
            candidates.append(exeDir.appendingPathComponent("music-engine"))
            candidates.append(exeDir.deletingLastPathComponent().appendingPathComponent("music-engine"))
        }
        candidates.append(expandPath("~/zigvee/music-engine"))
        candidates.append(URL(fileURLWithPath: "/opt/zigvee/music-engine"))
        candidates.append(URL(fileURLWithPath: "/usr/local/share/zigvee/music-engine"))

        for dir in candidates {
            let lmPath = dir.appendingPathComponent(lmName).path
            let synthPath = dir.appendingPathComponent(synthName).path
            if fm.isExecutableFile(atPath: lmPath) && fm.isExecutableFile(atPath: synthPath) {
                return dir
            }
        }
        return nil
    }

    func availableMusicCapabilities() -> (available: Bool, modelsDir: URL?, models: [String]) {
        let fm = FileManager.default
        guard findMusicEngineDirectory() != nil else {
            return (false, nil, [])
        }
        var searchDirs: [URL] = []
        if let explicit = config.musicModelsDir {
            searchDirs.append(explicit)
        }
        searchDirs.append(expandPath("~/models/music_models"))
        searchDirs.append(expandPath("~/zigvee/music-models"))
        searchDirs.append(URL(fileURLWithPath: "/opt/zigvee/music-models"))

        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            let ggufs = items
                .filter { $0.pathExtension.lowercased() == "gguf" }
                .map(\.lastPathComponent)
                .sorted()
            if MusicModels.isReady(ggufs) {
                return (true, dir, ggufs)
            }
        }
        return (false, nil, [])
    }

    private static func runSubprocess(
        executable: URL,
        arguments: [String],
        workingDirectory: URL? = nil,
        extraEnv: [String: String] = [:]
    ) throws -> (exitCode: Int32, output: String) {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        if let wd = workingDirectory {
            proc.currentDirectoryURL = wd
        }
        if !extraEnv.isEmpty {
            var env = ProcessInfo.processInfo.environment
            for (k, v) in extraEnv { env[k] = v }
            proc.environment = env
        }
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(data: outData, encoding: .utf8) ?? ""
        return (proc.terminationStatus, text)
    }

    func generateMusicOnHost(
        prompt: String,
        lyrics: String = "",
        instrumental: Bool = false,
        duration: Int? = nil,
        bpm: Int? = nil,
        keyScale: String = "",
        language: String = "en",
        format: String = "mp3"
    ) async throws -> (audioData: Data, format: String, mimeType: String, lyrics: String, durationSeconds: Int, elapsedSeconds: Int, modelName: String) {
        guard let engineDir = findMusicEngineDirectory() else {
            throw NSError(
                domain: "BuiltInMCPServer",
                code: 501,
                userInfo: [NSLocalizedDescriptionKey: "Music engine (ace-lm / ace-synth) is not installed on the MCP host."]
            )
        }
        let musicCaps = availableMusicCapabilities()
        guard musicCaps.available, let modelsDir = musicCaps.modelsDir else {
            throw NSError(
                domain: "BuiltInMCPServer",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Music GGUF models are not installed on the MCP host (expected planner, generator, text encoder, and VAE in ~/models/music_models)."]
            )
        }

        let clampedDuration = max(10, min(240, duration ?? 30))
        let requestedFmt = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "wav" ? "wav" : "mp3"
        let ffmpegURL = findFFmpegBinary()

        // Prefer 0.6B planner on ARM/CPU if present for responsiveness, otherwise 1.7B / first installed planner
        let planners = MusicModels.installed("planner", in: musicCaps.models)
        let chosenPlanner = planners.first(where: { $0.file.contains("0.6B") })?.file
            ?? planners.first(where: { $0.file.contains("1.7B") })?.file
            ?? planners[0].file
        let generators = MusicModels.installed("generator", in: musicCaps.models)
        let chosenGenerator = generators.first(where: { $0.file.contains("turbo") })?.file
            ?? generators[0].file

        var song = MusicModels.Song()
        song.caption = prompt
        song.lyrics = lyrics
        song.instrumental = instrumental
        song.seconds = clampedDuration
        song.bpm = bpm ?? 0
        song.keyScale = keyScale
        song.language = language.isEmpty ? "en" : language
        song.planner = chosenPlanner
        song.generator = chosenGenerator

        let requestData = try JSONSerialization.data(withJSONObject: MusicModels.request(song), options: [.prettyPrinted])
        let upstream = config.upstreamBaseURL
        let taskID = taskTracker.enqueue(kind: "music", label: "Song (\(clampedDuration)s \(requestedFmt.uppercased()))", prompt: prompt)
        let tracker = taskTracker

        do {
            let res: (Data, String, String, String, Int, Int, String) = try await imageGenGate.run {
                let started = Date()
                tracker.markRunning(id: taskID, stage: "Preparing memory & unloading chat models")
                // Ask Ollama upstream to free RAM before loading music GGUF weights
                if let upstream {
                    var psReq = URLRequest(url: upstream.appendingPathComponent("api/ps"))
                    psReq.timeoutInterval = 5
                    if let (psData, _) = try? await URLSession.shared.data(for: psReq),
                       let psJSON = try? JSONSerialization.jsonObject(with: psData) as? [String: Any],
                       let loaded = psJSON["models"] as? [[String: Any]] {
                        for m in loaded {
                            if let name = m["name"] as? String {
                                var unload = URLRequest(url: upstream.appendingPathComponent("api/generate"))
                                unload.httpMethod = "POST"
                                unload.timeoutInterval = 15
                                unload.setValue("application/json", forHTTPHeaderField: "Content-Type")
                                unload.httpBody = try? JSONSerialization.data(withJSONObject: ["model": name, "keep_alive": 0])
                                _ = try? await URLSession.shared.data(for: unload)
                            }
                        }
                    }
                }

                let work = FileManager.default.temporaryDirectory
                    .appendingPathComponent("zigvee-mcp-music-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: work) }

                try requestData.write(to: work.appendingPathComponent("request.json"))

                #if os(Windows)
                let lmURL = engineDir.appendingPathComponent("ace-lm.exe")
                let synthURL = engineDir.appendingPathComponent("ace-synth.exe")
                let env: [String: String] = [:]
                #else
                let lmURL = engineDir.appendingPathComponent("ace-lm")
                let synthURL = engineDir.appendingPathComponent("ace-synth")
                let existingLD = ProcessInfo.processInfo.environment["LD_LIBRARY_PATH"] ?? ""
                let ldPath = existingLD.isEmpty ? engineDir.path : "\(engineDir.path):\(existingLD)"
                let env: [String: String] = ["LD_LIBRARY_PATH": ldPath]
                #endif

                tracker.updateStage(id: taskID, stage: "Planning song structure & audio codes (ace-lm)")
                let lmRes = try Self.runSubprocess(
                    executable: lmURL,
                    arguments: ["--models", modelsDir.path, "--request", "request.json"],
                    workingDirectory: work,
                    extraEnv: env
                )
                guard lmRes.exitCode == 0 else {
                    throw NSError(
                        domain: "BuiltInMCPServer",
                        code: 500,
                        userInfo: [NSLocalizedDescriptionKey: "Music planner (ace-lm) failed (exit \(lmRes.exitCode)): \(String(lmRes.output.suffix(500)))"]
                    )
                }

                tracker.updateStage(id: taskID, stage: "Synthesizing 48 kHz stereo audio (ace-synth)")
                var synthArgs = ["--models", modelsDir.path, "--request", "request0.json"]
                if clampedDuration > 60 {
                    // Tile VAE decoding on long tracks (>60s) to keep peak RAM low on 8 GB ARM/Linux hosts
                    synthArgs.append(contentsOf: ["--vae-chunk", "256", "--vae-overlap", "32"])
                }
                let synthRes = try Self.runSubprocess(
                    executable: synthURL,
                    arguments: synthArgs,
                    workingDirectory: work,
                    extraEnv: env
                )
                let wavURL = work.appendingPathComponent("request00.wav")
                guard synthRes.exitCode == 0, FileManager.default.fileExists(atPath: wavURL.path) else {
                    throw NSError(
                        domain: "BuiltInMCPServer",
                        code: 500,
                        userInfo: [NSLocalizedDescriptionKey: "Music synthesizer (ace-synth) failed (exit \(synthRes.exitCode)): \(String(synthRes.output.suffix(500)))"]
                    )
                }

                var plannedLyrics = lyrics
                if !instrumental,
                   let pData = try? Data(contentsOf: work.appendingPathComponent("request0.json")),
                   let pObj = try? JSONSerialization.jsonObject(with: pData) as? [String: Any],
                   let generatedLyrics = pObj["lyrics"] as? String,
                   !generatedLyrics.isEmpty {
                    plannedLyrics = generatedLyrics
                }

                var finalData = try Data(contentsOf: wavURL)
                var finalFormat = "wav"
                var finalMime = "audio/wav"

                if requestedFmt == "mp3", let ffmpeg = ffmpegURL {
                    tracker.updateStage(id: taskID, stage: "Encoding MP3 (ffmpeg)")
                    let mp3URL = work.appendingPathComponent("request00.mp3")
                    let encRes = try Self.runSubprocess(
                        executable: ffmpeg,
                        arguments: ["-y", "-i", wavURL.path, "-vn", "-codec:a", "libmp3lame", "-q:a", "2", mp3URL.path],
                        workingDirectory: work
                    )
                    if encRes.exitCode == 0, let mp3Bytes = try? Data(contentsOf: mp3URL), !mp3Bytes.isEmpty {
                        finalData = mp3Bytes
                        finalFormat = "mp3"
                        finalMime = "audio/mpeg"
                    }
                }

                let elapsed = max(1, Int(Date().timeIntervalSince(started).rounded()))
                return (finalData, finalFormat, finalMime, instrumental ? "" : plannedLyrics, clampedDuration, elapsed, chosenGenerator)
            }
            tracker.finish(id: taskID, summary: "Done (\(res.4)s \(res.1.uppercased()), \(res.0.count) bytes)")
            return res
        } catch {
            tracker.fail(id: taskID, error: error.localizedDescription)
            throw error
        }
    }

    private func handleAudioGenerations(fd: Int32, body: Data) async {
        guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let rawPrompt = payload["prompt"] as? String else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Invalid JSON body or missing 'prompt' string."]
            ])
            return
        }
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Music prompt cannot be empty."]
            ])
            return
        }

        do {
            let result = try await generateMusicOnHost(
                prompt: prompt,
                lyrics: (payload["lyrics"] as? String) ?? "",
                instrumental: (payload["instrumental"] as? Bool) ?? false,
                duration: payload["duration"] as? Int,
                bpm: payload["bpm"] as? Int,
                keyScale: (payload["key_scale"] as? String) ?? "",
                language: (payload["vocal_language"] as? String) ?? "en",
                format: (payload["format"] as? String) ?? "mp3"
            )
            sendJSON(fd: fd, object: [
                "created": Int(Date().timeIntervalSince1970),
                "model": result.modelName,
                "format": result.format,
                "mime_type": result.mimeType,
                "duration": result.durationSeconds,
                "seconds": result.elapsedSeconds,
                "lyrics": result.lyrics,
                "b64_audio": result.audioData.base64EncodedString()
            ])
        } catch {
            let nsErr = error as NSError
            let status = (nsErr.code == 404 || nsErr.code == 501) ? nsErr.code : 500
            let statusText = status == 404 ? "Not Found" : (status == 501 ? "Not Implemented" : "Internal Server Error")
            sendJSON(fd: fd, status: status, statusText: statusText, object: [
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    func generateVideoOnHost(
        prompt: String,
        duration: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        fps: Int? = nil,
        imageData: Data? = nil,
        audioData: Data? = nil,
        audioFormat: String = "mp3"
    ) async throws -> (videoData: Data, width: Int, height: Int, durationSeconds: Int, elapsedSeconds: Int, hasAudio: Bool) {
        guard let ffmpeg = findFFmpegBinary() else {
            throw NSError(
                domain: "BuiltInMCPServer",
                code: 501,
                userInfo: [NSLocalizedDescriptionKey: "ffmpeg is not installed on the MCP host. Install ffmpeg to enable video generation."]
            )
        }

        let finalDuration = max(3, min(60, duration ?? 12))
        let rawW = max(320, min(1920, width ?? 1280))
        let rawH = max(240, min(1080, height ?? 720))
        let finalW = (rawW / 2) * 2
        let finalH = (rawH / 2) * 2
        let finalFPS = max(15, min(30, fps ?? 24))
        let totalFrames = finalDuration * finalFPS

        // If no image was supplied, generate one with sd-cli when available!
        var baseImageData = imageData
        if baseImageData == nil, findSDCLIBinary() != nil, !availableImageModelURLs().isEmpty {
            let generated = try await generateImageOnHost(
                prompt: prompt,
                negativePrompt: "blurry, low quality, text, watermark",
                width: 512,
                height: 320,
                steps: 10,
                cfgScale: 7.0,
                requestedModel: nil
            )
            baseImageData = generated.pngData
        }

        let chosenImageData = baseImageData
        let chosenAudioData = audioData
        let cleanAudioExt = audioFormat.lowercased() == "wav" ? "wav" : "mp3"
        let taskID = taskTracker.enqueue(kind: "video", label: "Video (\(finalW)x\(finalH), \(finalDuration)s MP4)", prompt: prompt)
        let tracker = taskTracker

        do {
            let res: (Data, Int, Int, Int, Int, Bool) = try await imageGenGate.run {
                let started = Date()
                tracker.markRunning(id: taskID, stage: "Encoding H.264/AAC MP4 (ffmpeg)")
                let work = FileManager.default.temporaryDirectory
                    .appendingPathComponent("zigvee-mcp-video-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: work) }

                let outMP4 = work.appendingPathComponent("output.mp4")
                var args: [String] = ["-y"]

                if let imgBytes = chosenImageData, !imgBytes.isEmpty {
                    let frameURL = work.appendingPathComponent("frame.png")
                    try imgBytes.write(to: frameURL)
                    args.append(contentsOf: ["-loop", "1", "-i", frameURL.path])
                } else {
                    // Procedural animated Zigvee dark-indigo visual fallback when no image or sd-cli is present
                    args.append(contentsOf: [
                        "-f", "lavfi",
                        "-i", "color=c=#0f172a:s=\(finalW)x\(finalH):r=\(finalFPS):d=\(finalDuration)"
                    ])
                }

                var hasAudio = false
                if let audBytes = chosenAudioData, !audBytes.isEmpty {
                    let audioURL = work.appendingPathComponent("soundtrack.\(cleanAudioExt)")
                    try audBytes.write(to: audioURL)
                    args.append(contentsOf: ["-i", audioURL.path])
                    hasAudio = true
                }

                if chosenImageData != nil {
                    // Smooth Ken Burns zoom-in with aspect-preserving cover crop
                    let zoomFilter = "scale=\(finalW * 2):\(finalH * 2):force_original_aspect_ratio=increase,crop=\(finalW * 2):\(finalH * 2),zoompan=z='min(zoom+0.0007,1.18)':d=\(totalFrames):x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':s=\(finalW)x\(finalH):fps=\(finalFPS),format=yuv420p"
                    args.append(contentsOf: ["-vf", zoomFilter])
                } else {
                    args.append(contentsOf: ["-vf", "format=yuv420p"])
                }

                args.append(contentsOf: [
                    "-t", "\(finalDuration)",
                    "-c:v", "libx264",
                    "-preset", "fast",
                    "-crf", "22",
                    "-pix_fmt", "yuv420p"
                ])

                if hasAudio {
                    args.append(contentsOf: ["-map", "0:v:0", "-map", "1:a:0", "-c:a", "aac", "-b:a", "192k", "-shortest"])
                } else {
                    args.append("-an")
                }

                args.append(contentsOf: ["-movflags", "+faststart", outMP4.path])

                let res = try Self.runSubprocess(executable: ffmpeg, arguments: args, workingDirectory: work)
                guard res.exitCode == 0, FileManager.default.fileExists(atPath: outMP4.path) else {
                    throw NSError(
                        domain: "BuiltInMCPServer",
                        code: 500,
                        userInfo: [NSLocalizedDescriptionKey: "Video generation (ffmpeg) failed (exit \(res.exitCode)): \(String(res.output.suffix(500)))"]
                    )
                }

                let mp4Data = try Data(contentsOf: outMP4)
                let elapsed = max(1, Int(Date().timeIntervalSince(started).rounded()))
                return (mp4Data, finalW, finalH, finalDuration, elapsed, hasAudio)
            }
            tracker.finish(id: taskID, summary: "Done (\(res.1)x\(res.2) \(res.3)s MP4, \(res.0.count) bytes)")
            return res
        } catch {
            tracker.fail(id: taskID, error: error.localizedDescription)
            throw error
        }
    }

    private func handleVideoGenerations(fd: Int32, body: Data) async {
        guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let rawPrompt = payload["prompt"] as? String else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Invalid JSON body or missing 'prompt' string."]
            ])
            return
        }
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Video prompt cannot be empty."]
            ])
            return
        }

        let imgData = (payload["image_base64"] as? String).flatMap { Data(base64Encoded: $0) }
        let audData = (payload["audio_base64"] as? String).flatMap { Data(base64Encoded: $0) }

        do {
            let result = try await generateVideoOnHost(
                prompt: prompt,
                duration: payload["duration"] as? Int,
                width: payload["width"] as? Int,
                height: payload["height"] as? Int,
                fps: payload["fps"] as? Int,
                imageData: imgData,
                audioData: audData,
                audioFormat: (payload["audio_format"] as? String) ?? "mp3"
            )
            sendJSON(fd: fd, object: [
                "created": Int(Date().timeIntervalSince1970),
                "format": "mp4",
                "mime_type": "video/mp4",
                "width": result.width,
                "height": result.height,
                "duration": result.durationSeconds,
                "seconds": result.elapsedSeconds,
                "has_audio": result.hasAudio,
                "b64_video": result.videoData.base64EncodedString()
            ])
        } catch {
            let nsErr = error as NSError
            let status = (nsErr.code == 404 || nsErr.code == 501) ? nsErr.code : 500
            let statusText = status == 404 ? "Not Found" : (status == 501 ? "Not Implemented" : "Internal Server Error")
            sendJSON(fd: fd, status: status, statusText: statusText, object: [
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    // MARK: - Optional Upstream Helpers

    private func fetchUpstreamModels(baseURL: URL) async -> [String] {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/models"))
        req.timeoutInterval = 5
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }
    }

    private func callUpstreamStreaming(
        fd: Int32,
        baseURL: URL,
        requestedModel: String?,
        messages: [[String: Any]],
        temperature: Double,
        maxTokens: Int,
        onProgress: @escaping @Sendable (Int) -> Void
    ) async throws -> (model: String, outTokens: Int) {
        let models = await fetchUpstreamModels(baseURL: baseURL)
        let chosen = (requestedModel?.isEmpty == false && requestedModel != "default")
            ? requestedModel!
            : (models.first ?? "default")
        let endpoint = baseURL.appendingPathComponent("v1/chat/completions").absoluteString
        let bodyObj: [String: Any] = [
            "model": chosen,
            "messages": messages,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "stream": true
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = [
            "curl", "-sS", "-N", "--max-time", String(Self.upstreamReplyTimeoutSeconds),
            "-X", "POST",
            "-H", "Content-Type: application/json",
            "--data-binary", "@-",
            endpoint
        ]
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        try proc.run()
        inPipe.fileHandleForWriting.write(bodyData)
        try? inPipe.fileHandleForWriting.close()

        let fh = outPipe.fileHandleForReading
        var buffer = Data()
        var approxTokens = 0
        var lastReported = 0
        var sawDone = false

        while true {
            let chunk = fh.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let nlRange = buffer.firstRange(of: Data([0x0A])) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nlRange.lowerBound)
                buffer.removeSubrange(buffer.startIndex...nlRange.lowerBound)
                var line = String(data: lineData, encoding: .utf8) ?? ""
                if line.hasSuffix("\r") { line.removeLast() }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("data:") else { continue }
                let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" {
                    sawDone = true
                    _ = sendAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
                    continue
                }
                if !sendAll(fd: fd, data: Data("data: \(payload)\n\n".utf8)) {
                    proc.terminate()
                    break
                }
                approxTokens += 1
                if approxTokens - lastReported >= 12 {
                    lastReported = approxTokens
                    onProgress(approxTokens)
                }
            }
        }
        proc.waitUntilExit()
        if !sawDone {
            _ = sendAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
        }
        if proc.terminationStatus != 0 && approxTokens == 0 {
            throw NSError(domain: "BuiltInMCPServer", code: 502, userInfo: [NSLocalizedDescriptionKey: "Upstream streaming curl failed (exit \(proc.terminationStatus))"])
        }
        return (chosen, max(1, approxTokens))
    }

    private func handleAutoLoopLive(fd: Int32) {
        let db = try? ZigveeDatabase.shared()
        let pausedRaw = (db?.getKV(namespace: "autoloop", key: "paused") ?? "false").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let paused = (pausedRaw == "true" || pausedRaw == "\"true\"" || pausedRaw == "1")
        var stateObj: [String: Any] = [:]
        if let stateStr = db?.getKV(namespace: "autoloop", key: "live_state"),
           let d = stateStr.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            stateObj = parsed
        }
        let streamText = db?.getKV(namespace: "autoloop", key: "live_stream") ?? ""
        let savings = db?.localTokenSavingsSummary() ?? (requests: 0, promptTokens: 0, completionTokens: 0, totalTokens: 0, estimatedUSDSaved: 0.0)
        let errCounts = db?.autoLoopErrorCountsByStage() ?? [:]
        let recent = db?.listAutoLoopFeatures(limit: 12) ?? []
        sendJSON(fd: fd, object: [
            "paused": paused,
            "state": stateObj,
            "stream": streamText,
            "savings": [
                "requests": savings.requests,
                "promptTokens": savings.promptTokens,
                "completionTokens": savings.completionTokens,
                "totalTokens": savings.totalTokens,
                "estimatedUSDSaved": Double(String(format: "%.4f", savings.estimatedUSDSaved)) ?? savings.estimatedUSDSaved
            ],
            "errorsByStage": errCounts,
            "recentFeatures": recent
        ])
    }

    private func handleAutoLoopPauseControl(fd: Int32, paused: Bool) {
        do {
            let db = try ZigveeDatabase.shared()
            try db.setKV(namespace: "autoloop", key: "paused", json: paused ? "true" : "false")
            sendJSON(fd: fd, object: ["ok": true, "paused": paused])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                "ok": false,
                "error": error.localizedDescription
            ])
        }
    }

    private func callUpstreamNonStreaming(
        baseURL: URL,
        requestedModel: String?,
        messages: [[String: Any]],
        temperature: Double,
        maxTokens: Int
    ) async throws -> (text: String, model: String, usage: [String: Any]) {
        let models = await fetchUpstreamModels(baseURL: baseURL)
        let chosen = (requestedModel?.isEmpty == false && requestedModel != "default")
            ? requestedModel!
            : (models.first ?? "default")

        var req = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        req.httpMethod = "POST"
        req.timeoutInterval = TimeInterval(Self.upstreamReplyTimeoutSeconds)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let bodyObj: [String: Any] = [
            "model": chosen,
            "messages": messages,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "stream": false
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "BuiltInMCPServer", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: errText])
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any] else {
            throw NSError(domain: "BuiltInMCPServer", code: 502, userInfo: [NSLocalizedDescriptionKey: "Invalid response from upstream model server."])
        }
        let text = (msg["content"] as? String) ?? ""
        let usage = (json["usage"] as? [String: Any]) ?? ["prompt_tokens": 0, "completion_tokens": 0]
        return (text, chosen, usage)
    }

    // MARK: - REST API (/api/v1/*)

    private func handleAPIStatus(fd: Int32) async {
        let p = ProcessInfo.processInfo
        let models = await availableModelNames()
        let imgModels = availableImageModelURLs()
        let imgReady = (findSDCLIBinary() != nil) && !imgModels.isEmpty
        let authEnabled = !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let activeEngineName = engineProvider()?.modelName ?? ""
        sendJSON(fd: fd, object: [
            "status": "ok",
            "server": config.serverName,
            "version": AppMetadata.version,
            "auth_required": authEnabled,
            "server_uptime_seconds": Int(max(0, Date().timeIntervalSince(startedAt))),
            "host": [
                "name": p.hostName,
                "os": p.operatingSystemVersionString,
                "cpu_cores": p.processorCount,
                "memory_bytes": Int64(p.physicalMemory),
                "host_uptime_seconds": Int(p.systemUptime)
            ],
            "backends": [
                "in_process_model": activeEngineName,
                "upstream_url": config.upstreamBaseURL?.absoluteString ?? "",
                "image_generation_available": imgReady,
                "music_generation_available": availableMusicCapabilities().available,
                "video_generation_available": findFFmpegBinary() != nil
            ],
            "models": models,
            "image_models": imgModels.map(\.lastPathComponent),
            "music_models": availableMusicCapabilities().models,
            "tools": Self.builtInToolSpecs.compactMap { $0["name"] as? String },
            "tasks": taskTracker.snapshot(),
            "endpoints": [
                "landing_page": "/",
                "health": "/health",
                "openapi": "/api/v1/openapi.json",
                "status": "/api/v1/status",
                "tasks": "/api/v1/tasks",
                "autoloop_live": "/api/v1/autoloop/live",
                "autoloop_pause": "/api/v1/autoloop/pause",
                "autoloop_resume": "/api/v1/autoloop/resume",
                "models": "/api/v1/models",
                "tools": "/api/v1/tools",
                "invoke_tool": "/api/v1/tools/{name}",
                "memory": "/api/v1/memory",
                "mcp_jsonrpc": "/mcp",
                "openai_models": "/v1/models",
                "openai_chat": "/v1/chat/completions",
                "openai_images": "/v1/images/generations",
                "audio_generations": "/v1/audio/generations",
                "video_generations": "/v1/videos/generations"
            ]
        ])
    }

    private func handleAPIToolInvoke(fd: Int32, toolName: String, body: Data, mayRunCode: Bool) async {
        if isCodeTool(toolName) && !mayRunCode {
            sendJSON(fd: fd, status: 403, statusText: "Forbidden", object: ["error": ["message": Self.codeAccessMessage]])
            return
        }
        let validNames = Set(toolSpecs().compactMap { $0["name"] as? String })
        guard validNames.contains(toolName) else {
            sendJSON(fd: fd, status: 404, statusText: "Not Found", object: [
                "error": ["message": "Unknown MCP tool: \(toolName)"]
            ])
            return
        }

        let args: [String: Any]
        if body.isEmpty {
            args = [:]
        } else if let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            if let nested = obj["arguments"] as? [String: Any] {
                args = nested
            } else {
                args = obj
            }
        } else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Invalid JSON body for tool arguments."]
            ])
            return
        }

        if toolName == "generate_image" {
            let prompt = ((args["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                    "error": ["message": "Missing required 'prompt' field."]
                ])
                return
            }
            do {
                let result = try await generateImageOnHost(
                    prompt: prompt,
                    negativePrompt: (args["negative_prompt"] as? String) ?? "",
                    width: args["width"] as? Int,
                    height: args["height"] as? Int,
                    steps: args["steps"] as? Int,
                    cfgScale: args["cfg_scale"] as? Double,
                    requestedModel: args["model"] as? String
                )
                sendJSON(fd: fd, object: [
                    "tool": toolName,
                    "ok": true,
                    "model": result.modelName,
                    "width": result.width,
                    "height": result.height,
                    "mime_type": "image/png",
                    "image_base64": result.pngData.base64EncodedString()
                ])
            } catch {
                sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                    "tool": toolName,
                    "ok": false,
                    "error": ["message": error.localizedDescription]
                ])
            }
            return
        }

        if toolName == "generate_music" {
            let prompt = ((args["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                    "error": ["message": "Missing required 'prompt' field."]
                ])
                return
            }
            do {
                let result = try await generateMusicOnHost(
                    prompt: prompt,
                    lyrics: (args["lyrics"] as? String) ?? "",
                    instrumental: (args["instrumental"] as? Bool) ?? false,
                    duration: args["duration"] as? Int,
                    bpm: args["bpm"] as? Int,
                    keyScale: (args["key_scale"] as? String) ?? "",
                    language: (args["vocal_language"] as? String) ?? "en",
                    format: (args["format"] as? String) ?? "mp3"
                )
                sendJSON(fd: fd, object: [
                    "tool": toolName,
                    "ok": true,
                    "model": result.modelName,
                    "format": result.format,
                    "mime_type": result.mimeType,
                    "duration": result.durationSeconds,
                    "seconds": result.elapsedSeconds,
                    "lyrics": result.lyrics,
                    "b64_audio": result.audioData.base64EncodedString()
                ])
            } catch {
                sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                    "tool": toolName,
                    "ok": false,
                    "error": ["message": error.localizedDescription]
                ])
            }
            return
        }

        if toolName == "generate_video" {
            let prompt = ((args["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                    "error": ["message": "Missing required 'prompt' field."]
                ])
                return
            }
            let imgData = (args["image_base64"] as? String).flatMap { Data(base64Encoded: $0) }
            let audData = (args["audio_base64"] as? String).flatMap { Data(base64Encoded: $0) }
            do {
                let result = try await generateVideoOnHost(
                    prompt: prompt,
                    duration: args["duration"] as? Int,
                    width: args["width"] as? Int,
                    height: args["height"] as? Int,
                    fps: args["fps"] as? Int,
                    imageData: imgData,
                    audioData: audData,
                    audioFormat: (args["audio_format"] as? String) ?? "mp3"
                )
                sendJSON(fd: fd, object: [
                    "tool": toolName,
                    "ok": true,
                    "format": "mp4",
                    "mime_type": "video/mp4",
                    "width": result.width,
                    "height": result.height,
                    "duration": result.durationSeconds,
                    "seconds": result.elapsedSeconds,
                    "has_audio": result.hasAudio,
                    "b64_video": result.videoData.base64EncodedString()
                ])
            } catch {
                sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                    "tool": toolName,
                    "ok": false,
                    "error": ["message": error.localizedDescription]
                ])
            }
            return
        }

        let output = executeBuiltInMCPTool(name: toolName, args: args)
        sendJSON(fd: fd, object: [
            "tool": toolName,
            "ok": true,
            "output": output
        ])
    }

    private func handleAPIMemoryRead(fd: Int32, rawTopic: String) {
        let lower = rawTopic.lowercased()
        let topic: String?
        if rawTopic.isEmpty || lower == "default" || lower == "memory" || lower == "memory.md" {
            topic = nil
        } else if lower.hasSuffix(".md") {
            topic = String(rawTopic.dropLast(3))
        } else {
            topic = rawTopic
        }
        do {
            let content = try memoryStore.read(topic: topic)
            sendJSON(fd: fd, object: [
                "topic": topic ?? "MEMORY.md",
                "content": content
            ])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    private func handleAPIMemoryWrite(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Invalid JSON body."]
            ])
            return
        }
        let entry = ((obj["entry"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entry.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Field 'entry' is required and cannot be empty."]
            ])
            return
        }
        let rawTopic = ((obj["topic"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let topic: String? = (rawTopic.isEmpty || rawTopic.lowercased() == "memory.md") ? nil : rawTopic
        do {
            let savedURL = try memoryStore.appendEntry(topic: topic, entry: entry)
            sendJSON(fd: fd, status: 201, statusText: "Created", object: [
                "ok": true,
                "file": savedURL.lastPathComponent,
                "topic": topic ?? "MEMORY.md"
            ])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    private static func prettyJSONString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    // MARK: - 3-Level Hot Code Swap HTTP Handlers

    private func handleHotModuleLoad(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let name = ((obj["name"] as? String) ?? (obj["module"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let version = obj["version"] as? String
        let autoPurge = (obj["auto_purge_old"] as? Bool) ?? false
        let extraStr: String?
        if let s = obj["code_change_extra"] as? String {
            extraStr = s
        } else if let eObj = obj["code_change_extra"] as? [String: Any],
                  let d = try? JSONSerialization.data(withJSONObject: eObj, options: [.sortedKeys]) {
            extraStr = String(data: d, encoding: .utf8)
        } else {
            extraStr = nil
        }

        let taskID = taskTracker.enqueue(kind: "hot_swap", label: "Hot Load: \(name)", prompt: version ?? "live")
        taskTracker.markRunning(id: taskID, stage: "Loading hot module '\(name)' into Current slot…")
        do {
            let res: [String: Any]
            if let src = obj["swift_source"] as? String, !src.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                taskTracker.updateStage(id: taskID, stage: "Compiling Swift module '\(name)' with swiftc…")
                res = try hotSwap.moduleManager.compileAndLoadModule(
                    name: name,
                    version: version,
                    swiftSource: src,
                    autoPurgeOld: autoPurge,
                    codeChangeExtra: extraStr
                )
            } else if let lib = obj["library_path"] as? String, !lib.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                res = try hotSwap.moduleManager.loadModule(
                    name: name,
                    version: version,
                    libraryPath: lib,
                    autoPurgeOld: autoPurge,
                    codeChangeExtra: extraStr
                )
            } else {
                taskTracker.fail(id: taskID, error: "Missing library_path or swift_source")
                sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                    "error": ["message": "Provide either 'library_path' (.dylib/.so) or 'swift_source'."]
                ])
                return
            }
            let curVer = ((res["current"] as? [String: Any])?["version"] as? String) ?? ""
            taskTracker.finish(id: taskID, summary: "Swapped '\(name)' -> Current v\(curVer)")
            sendJSON(fd: fd, object: res)
        } catch let err as HotSwapError {
            taskTracker.fail(id: taskID, error: err.localizedDescription)
            let code: Int
            let text: String
            switch err {
            case .purgeRequired, .oldModuleBusy:
                code = 409; text = "Conflict"
            case .invalidArgument:
                code = 400; text = "Bad Request"
            default:
                code = 500; text = "Internal Server Error"
            }
            sendJSON(fd: fd, status: code, statusText: text, object: ["ok": false, "error": ["message": err.localizedDescription]])
        } catch {
            taskTracker.fail(id: taskID, error: error.localizedDescription)
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleHotModuleInvoke(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let mod = ((obj["module"] as? String) ?? (obj["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let action = ((obj["action"] as? String) ?? "default").trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: String
        if let s = obj["payload"] as? String {
            payload = s
        } else if let pObj = obj["payload"],
                  JSONSerialization.isValidJSONObject(pObj),
                  let d = try? JSONSerialization.data(withJSONObject: pObj, options: [.sortedKeys]) {
            payload = String(data: d, encoding: .utf8) ?? "{}"
        } else {
            payload = "{}"
        }
        do {
            let res = try hotSwap.moduleManager.invokeModule(name: mod, action: action, payload: payload)
            sendJSON(fd: fd, object: res)
        } catch let err as HotSwapError {
            let code = (err.localizedDescription.contains("not loaded")) ? 404 : 400
            sendJSON(fd: fd, status: code, statusText: code == 404 ? "Not Found" : "Bad Request", object: [
                "ok": false,
                "error": ["message": err.localizedDescription]
            ])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                "ok": false,
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    private func handleHotModuleUnload(fd: Int32, body: Data) {
        let obj = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:]
        let name = (obj["module"] as? String) ?? (obj["name"] as? String) ?? ""
        do {
            sendJSON(fd: fd, object: try hotSwap.moduleManager.unloadModule(name: name, force: (obj["force"] as? Bool) ?? false))
        } catch {
            var status = (400, "Bad Request")
            if case HotSwapError.moduleNotFound = error { status = (404, "Not Found") }
            if case HotSwapError.oldModuleBusy = error { status = (409, "Conflict") }
            sendJSON(fd: fd, status: status.0, statusText: status.1, object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleHotModulePurge(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let mod = ((obj["module"] as? String) ?? (obj["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let force = (obj["force"] as? Bool) ?? false
        do {
            let res = try hotSwap.moduleManager.purgeOld(name: mod, force: force)
            sendJSON(fd: fd, object: res)
        } catch let err as HotSwapError {
            let status: Int
            let text: String
            switch err {
            case .oldModuleBusy: status = 409; text = "Conflict"
            case .moduleNotFound: status = 404; text = "Not Found"
            default: status = 400; text = "Bad Request"
            }
            sendJSON(fd: fd, status: status, statusText: text, object: ["ok": false, "error": ["message": err.localizedDescription]])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleHotAppUpgrade(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let taskID = taskTracker.enqueue(kind: "app_upgrade", label: "Release Upgrade (.appup)", prompt: (obj["to_version"] as? String) ?? "")
        taskTracker.markRunning(id: taskID, stage: "Suspending, migrating state & swapping release…")
        do {
            let manifest = try AppUpgradeManifest.parse(from: obj)
            let res = try hotSwap.releaseHandler.applyUpgrade(manifest)
            taskTracker.finish(id: taskID, summary: "Upgraded -> \(manifest.toVersion)")
            sendJSON(fd: fd, object: res)
        } catch {
            taskTracker.fail(id: taskID, error: error.localizedDescription)
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "ok": false,
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    private func handleHotSystemPatch(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let taskID = taskTracker.enqueue(kind: "system_patch", label: "System Patch (otp_patch_apply)", prompt: (obj["bundle_path"] as? String) ?? (obj["patch_id"] as? String) ?? "")
        taskTracker.markRunning(id: taskID, stage: "Verifying runtime_dependencies, SHA-256 & applying patch…")
        do {
            let res: [String: Any]
            let targetOverride = (obj["target_root"] as? String).flatMap { $0.isEmpty ? nil : expandPath($0) }
            if let bundlePath = (obj["bundle_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !bundlePath.isEmpty {
                res = try hotSwap.patchManager.applyPatchBundle(bundleDir: expandPath(bundlePath), targetRootOverride: targetOverride)
            } else if let manifestDict = obj["manifest"] as? [String: Any],
                      let sourceDir = obj["source_dir"] as? String {
                let manifest = try SystemPatchManifest.parse(from: manifestDict)
                res = try hotSwap.patchManager.applyPatch(
                    manifest: manifest,
                    sourceBundleDir: expandPath(sourceDir),
                    targetRootOverride: targetOverride
                )
            } else {
                taskTracker.fail(id: taskID, error: "Missing bundle_path")
                sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                    "error": ["message": "Provide 'bundle_path' (directory or patch.json) or {'manifest': ..., 'source_dir': ...}."]
                ])
                return
            }
            let pid = (res["patch_id"] as? String) ?? "patch"
            taskTracker.finish(id: taskID, summary: "Applied \(pid) (sanity_check=OK)")
            sendJSON(fd: fd, object: res)
        } catch {
            taskTracker.fail(id: taskID, error: error.localizedDescription)
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "ok": false,
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    private func handleHotPatchRollback(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let patchID = (obj["patch_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !patchID.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "error": ["message": "Field 'patch_id' is required."]
            ])
            return
        }
        do {
            let res = try hotSwap.patchManager.rollbackPatch(patchID: patchID)
            sendJSON(fd: fd, object: res)
        } catch {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "ok": false,
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    // MARK: - JEPA (Joint-Embedding Predictive Architecture) Instant-Integration REST Handlers

    private static func parseJEPACandidatePlans(_ raw: Any?) -> [JEPACandidatePlan] {
        var plans: [JEPACandidatePlan] = []
        if let arr = raw as? [[String: Any]] {
            for (idx, item) in arr.enumerated() {
                let id = (item["id"] as? String) ?? "plan-\(idx + 1)"
                let label = (item["label"] as? String) ?? id
                let steps: [String]
                if let sArr = item["steps"] as? [String] {
                    steps = sArr
                } else if let single = item["action"] as? String {
                    steps = [single]
                } else {
                    steps = []
                }
                if !steps.isEmpty {
                    plans.append(JEPACandidatePlan(id: id, label: label, steps: steps))
                }
            }
        } else if let strArr = raw as? [String] {
            for (idx, s) in strArr.enumerated() where !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                plans.append(JEPACandidatePlan(id: "plan-\(idx + 1)", label: s, steps: [s]))
            }
        }
        return plans
    }

    private func handleJEPAEncode(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let text = (obj["text"] as? String) ?? (obj["state"] as? String) ?? ""
        let role = (obj["role"] as? String) ?? "context"
        let rawFeatures = (obj["features"] as? [NSNumber])?.map(\.doubleValue)
        do {
            sendJSON(fd: fd, object: try jepa.encode(text: text, role: role, rawFeatures: rawFeatures))
        } catch {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleJEPAPredict(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let context = (obj["context"] as? String) ?? (obj["state"] as? String) ?? ""
        let action = (obj["action"] as? String) ?? ""
        let steps = (obj["steps"] as? [String]) ?? []
        let actualTarget = (obj["actual_target"] as? String) ?? (obj["target"] as? String)
        do {
            sendJSON(fd: fd, object: try jepa.predict(context: context, action: action, actualTarget: actualTarget, steps: steps))
        } catch {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleJEPATrain(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        var pairs: [JEPATrainingPair] = []
        if let rawPairs = obj["pairs"] as? [[String: Any]] {
            for p in rawPairs {
                guard let c = p["context"] as? String, let t = p["target"] as? String else { continue }
                pairs.append(JEPATrainingPair(context: c, action: (p["action"] as? String) ?? "", target: t))
            }
        } else if let c = obj["context"] as? String, let t = obj["target"] as? String {
            pairs.append(JEPATrainingPair(context: c, action: (obj["action"] as? String) ?? "", target: t))
        }
        let epochs = (obj["epochs"] as? Int) ?? 1
        let lr = (obj["lr"] as? Double) ?? 0.04
        let ema = obj["ema_decay"] as? Double
        let varW = (obj["variance_weight"] as? Double) ?? 0.08
        let taskID = taskTracker.enqueue(kind: "jepa_train", label: "JEPA EMA Train", prompt: "\(pairs.count) pair(s) x \(epochs) epoch(s)")
        taskTracker.markRunning(id: taskID, stage: "Training Context Encoder + Predictor (stop-gradient EMA target)…")
        do {
            let res = try jepa.train(pairs: pairs, epochs: epochs, learningRate: lr, emaDecayOverride: ema, varianceWeight: varW)
            let e0 = (res["initial_energy"] as? Double) ?? 0
            let e1 = (res["final_energy"] as? Double) ?? 0
            taskTracker.finish(id: taskID, summary: String(format: "Energy %.4f -> %.4f", e0, e1))
            sendJSON(fd: fd, object: res)
        } catch {
            taskTracker.fail(id: taskID, error: error.localizedDescription)
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleJEPACritic(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let context = (obj["context"] as? String) ?? ""
        let candidate = (obj["candidate"] as? String) ?? (obj["response"] as? String) ?? ""
        let action = (obj["action"] as? String) ?? ""
        let evidence = (obj["evidence"] as? [String]) ?? []
        let useMemory = (obj["use_memory"] as? Bool) ?? true
        do {
            sendJSON(fd: fd, object: try jepa.evaluateCritic(context: context, candidate: candidate, action: action, evidence: evidence, useMemory: useMemory))
        } catch {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleJEPAPlan(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let cur = (obj["current_state"] as? String) ?? (obj["state"] as? String) ?? ""
        let goal = (obj["goal_state"] as? String) ?? (obj["goal"] as? String) ?? ""
        let constraints = (obj["constraints"] as? [String]) ?? []
        let plans = Self.parseJEPACandidatePlans(obj["candidate_plans"] ?? obj["plans"])
        do {
            sendJSON(fd: fd, object: try jepa.plan(currentState: cur, goalState: goal, candidatePlans: plans, constraints: constraints))
        } catch {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleJEPAMemoryList(fd: Int32) {
        let db = try? ZigveeDatabase.shared(at: memoryStore.databaseURL)
        let rows = (db?.listJEPAMemories(limit: 50) ?? []).map { row -> [String: Any] in
            var clean = row
            clean.removeValue(forKey: "state_vec_json")
            clean.removeValue(forKey: "outcome_vec_json")
            return clean
        }
        sendJSON(fd: fd, object: ["ok": true, "count": rows.count, "memories": rows])
    }

    private func handleJEPAMemoryPost(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        if let q = (obj["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !q.isEmpty,
           ((obj["state"] as? String)?.isEmpty ?? true) {
            do {
                sendJSON(fd: fd, object: try jepa.searchMemories(query: q, limit: (obj["limit"] as? Int) ?? 5))
            } catch {
                sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
            }
            return
        }
        let state = (obj["state"] as? String) ?? ""
        let action = (obj["action"] as? String) ?? ""
        let outcome = (obj["outcome"] as? String) ?? ""
        let reward = (obj["reward"] as? Double) ?? Double((obj["reward"] as? Int) ?? 0)
        let tags = (obj["tags"] as? [String]) ?? []
        do {
            sendJSON(fd: fd, status: 201, statusText: "Created", object: try jepa.storeMemory(state: state, action: action, outcome: outcome, reward: reward, tags: tags))
        } catch {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func handleJEPAMemorySearch(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let q = (obj["query"] as? String) ?? ""
        let limit = (obj["limit"] as? Int) ?? 5
        do {
            sendJSON(fd: fd, object: try jepa.searchMemories(query: q, limit: limit))
        } catch {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["ok": false, "error": ["message": error.localizedDescription]])
        }
    }

    private func buildOpenAPISpec() -> [String: Any] {
        [
            "openapi": "3.0.3",
            "info": [
                "title": "Zigvee MCP Server API",
                "version": AppMetadata.version,
                "description": "Streamable-HTTP MCP (JSON-RPC 2.0), OpenAI-compatible inference, and REST management API built into Zigvee."
            ],
            "paths": [
                "/health": ["get": ["summary": "Unauthenticated server health and model readiness"]],
                "/api/v1/status": ["get": ["summary": "Detailed host, model, tool, and endpoint status"]],
                "/api/v1/tasks": ["get": ["summary": "Live task queue (running, queued, and recent MCP jobs)"]],
                "/api/v1/autoloop/config": [
                    "get": ["summary": "Get AutoLoop codebase workspace directory, git branch, and recent commits"],
                    "post": ["summary": "Update AutoLoop target codebase directory in zigvee.db"]
                ],
                "/api/v1/autoloop/features": [
                    "get": ["summary": "List AutoLoop feature requests, built/committed features, and build counts from zigvee.db"],
                    "post": ["summary": "Post a new feature request into zigvee.db for AutoLoop to build next"]
                ],
                "/api/v1/autoloop/features/retry": ["post": ["summary": "Approve a proposed idea, or re-queue a reverted feature (status=requested)"]],
                "/api/v1/autoloop/features/reject": ["post": ["summary": "Reject a proposed idea so AutoLoop neither builds nor repeats it"]],
                "/api/v1/autoloop/features/delete": ["post": ["summary": "Delete a feature entry from autoloop_features"]],
                "/api/v1/models": ["get": ["summary": "List available chat and image generation models"]],
                "/api/v1/tools": ["get": ["summary": "List MCP tools and JSON schemas"]],
                "/api/v1/tools/{name}": ["post": ["summary": "Invoke a built-in MCP tool via plain JSON REST"]],
                "/api/v1/memory": [
                    "get": ["summary": "List Markdown memory files on the MCP host"],
                    "post": ["summary": "Append a Markdown entry to MEMORY.md or a topic file"]
                ],
                "/api/v1/memory/{topic}": ["get": ["summary": "Read MEMORY.md (topic=default) or a named topic file"]],
                "/api/v1/openapi.json": ["get": ["summary": "OpenAPI 3.0 machine-readable schema"]],
                "/api/v1/hot/status": ["get": ["summary": "3-level OTP hot-code-swap overview (modules, upgrades, patches, sanity)"]],
                "/api/v1/hot/modules": ["get": ["summary": "List Level 1 Current/Old hot-loaded modules and in-flight call counts"]],
                "/api/v1/hot/load": ["post": ["summary": "Level 1 BEAM-style hot load (.dylib/.so or live Swift source) into Current slot"]],
                "/api/v1/hot/invoke": ["post": ["summary": "Invoke Current version of a hot-loaded module"]],
                "/api/v1/hot/purge": ["post": ["summary": "BEAM-style purge of drained Old module version (dlclose)"]],
                "/api/v1/hot/unload": ["post": ["summary": "Remove a hot module completely (not restored at startup)"]],
                "/api/v1/jepa/learn": ["post": ["summary": "Train JEPA on recorded episodes; kept only if held-out episodes improve"]],
                "/api/v1/hot/upgrade": ["post": ["summary": "Level 2 .appup/.relup stateful upgrade (suspend, migrations, code_change, optional zero-downtime execv, resume)"]],
                "/api/v1/hot/patch": ["post": ["summary": "Level 3 otp_patch_apply with runtime_dependencies, SHA-256 check, backup & sanity_check()"]],
                "/api/v1/hot/rollback": ["post": ["summary": "Roll back an applied Level 3 patch from its backup snapshot"]],
                "/api/v1/hot/sanity": ["get": ["summary": "Run Level 3 system_information:sanity_check()"]],
                "/api/v1/jepa/status": ["get": ["summary": "JEPA World Model status (EMA target encoder, latent dim, training steps, collapse diagnostics)"]],
                "/api/v1/jepa/encode": ["post": ["summary": "JEPA Perception + Context/Target Encoder (returns 64-dim latent embedding)"]],
                "/api/v1/jepa/predict": ["post": ["summary": "JEPA Context Encoder + Action-Conditioned Predictor (predict future/masked target embeddings)"]],
                "/api/v1/jepa/train": ["post": ["summary": "JEPA self-supervised training step (stop-gradient EMA Target Encoder + anti-collapse variance reg)"]],
                "/api/v1/jepa/critic": ["post": ["summary": "JEPA Agentic Cost/Critic & hallucination scorer against context, evidence, and zigvee.db memory"]],
                "/api/v1/jepa/plan": ["post": ["summary": "JEPA Multi-Step Latent Planner ranking candidate plans by goal energy, constraints & memory prior"]],
                "/api/v1/jepa/memory": [
                    "get": ["summary": "List recent JEPA episodic state/action/outcome memories"],
                    "post": ["summary": "Store a JEPA episodic latent memory (or search if 'query' is provided)"]
                ],
                "/api/v1/jepa/memory/search": ["post": ["summary": "Semantic cosine search over JEPA episodic latent memories"]],
                "/mcp": ["post": ["summary": "MCP JSON-RPC 2.0 endpoint (initialize, tools/list, tools/call, sampling/createMessage)"]],
                "/v1/models": ["get": ["summary": "OpenAI-compatible models list"]],
                "/v1/chat/completions": ["post": ["summary": "OpenAI-compatible chat completions (streaming SSE and non-streaming)"]],
                "/v1/images/generations": ["post": ["summary": "OpenAI-compatible image generation (base64 PNG)"]],
                "/v1/audio/generations": ["post": ["summary": "Generate an AI song (.mp3 or .wav) on the MCP host"]],
                "/v1/videos/generations": ["post": ["summary": "Generate an H.264/AAC .mp4 video on the MCP host"]]
            ]
        ]
    }

    // MARK: - Built-in Landing Page & Interactive API Console

    private func renderLandingPageHTML() -> String {
        let serverTitle = Self.escapeHTML(config.serverName)
        let version = Self.escapeHTML(AppMetadata.version)
        let authBadge: String
        if loginAuthEnabled {
            authBadge = "Login Protected"
        } else if config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            authBadge = "Open LAN (No Key)"
        } else {
            authBadge = "Bearer Token Auth"
        }
        let logoutButtonHTML = loginAuthEnabled
            ? "<button type=\"button\" id=\"logout-btn\">Sign Out</button>"
            : ""
        return """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Zigvee MCP Server — \(serverTitle) v\(version)</title>
          <style>
            :root {
              color-scheme: dark;
              --bg: #070b14;
              --card: rgba(15, 23, 42, 0.9);
              --card-2: #0b1222;
              --border: rgba(148, 163, 184, 0.2);
              --border-hi: rgba(56, 189, 248, 0.45);
              --text: #f1f5f9;
              --muted: #94a3b8;
              --accent: #38bdf8;
              --accent-2: #818cf8;
              --ok: #34d399;
              --warn: #fbbf24;
              --err: #f87171;
              --code-bg: #060a14;
            }
            :root[data-theme="light"] {
              color-scheme: light;
              --bg: #f8fafc;
              --card: #ffffff;
              --card-2: #f1f5f9;
              --border: rgba(15, 23, 42, 0.12);
              --border-hi: rgba(2, 132, 199, 0.45);
              --text: #0f172a;
              --muted: #475569;
              --accent: #0284c7;
              --accent-2: #4f46e5;
              --ok: #059669;
              --warn: #d97706;
              --err: #dc2626;
              --code-bg: #0f172a;
            }
            * { box-sizing: border-box; }
            body {
              margin: 0;
              font-family: system-ui, -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, sans-serif;
              background: var(--bg);
              background-image: radial-gradient(880px 380px at 50% -80px, rgba(56,189,248,.18), rgba(129,140,248,.09) 50%, transparent 78%);
              background-repeat: no-repeat;
              color: var(--text);
              line-height: 1.55;
            }
            .wrap { max-width: 1120px; margin: 0 auto; padding: 1.25rem; }
            header {
              display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 1rem;
              padding: 1rem 1.25rem; border-radius: 16px; background: var(--card); border: 1px solid var(--border);
              margin-bottom: 1.25rem;
            }
            .brand { display: flex; align-items: center; gap: 0.75rem; }
            .logo {
              width: 40px; height: 40px; border-radius: 11px; display: grid; place-items: center;
              background: linear-gradient(135deg, #0ea5e9, #4f46e5); color: #fff; font-weight: 800; font-size: 1.15rem;
            }
            h1 { margin: 0; font-size: 1.3rem; letter-spacing: -0.02em; }
            .sub { color: var(--muted); font-size: 0.86rem; }
            .pills { display: flex; flex-wrap: wrap; gap: 0.5rem; align-items: center; }
            .pill {
              display: inline-flex; align-items: center; gap: 0.4rem; padding: 0.3rem 0.7rem;
              border-radius: 999px; font-size: 0.78rem; font-weight: 700;
              border: 1px solid var(--border); background: var(--card-2); color: var(--text);
            }
            .pill-ok { border-color: rgba(52,211,153,.4); color: var(--ok); }
            .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--ok); }
            .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap: 1rem; margin-bottom: 1.25rem; }
            .card {
              background: var(--card); border: 1px solid var(--border); border-radius: 16px;
              padding: 1.15rem 1.25rem;
            }
            .card h2 { margin: 0 0 0.75rem; font-size: 1.02rem; display: flex; align-items: center; justify-content: space-between; gap: 0.5rem; }
            .stat-val { font-size: 1.35rem; font-weight: 800; letter-spacing: -0.02em; }
            .stat-label { color: var(--muted); font-size: 0.82rem; margin-top: 0.15rem; }
            .tag-list { display: flex; flex-wrap: wrap; gap: 0.45rem; }
            .tag {
              padding: 0.25rem 0.6rem; border-radius: 8px; font-size: 0.8rem; font-family: ui-monospace, Menlo, monospace;
              background: var(--card-2); border: 1px solid var(--border); color: var(--accent);
            }
            .two-col { display: grid; grid-template-columns: repeat(auto-fit, minmax(340px, 1fr)); gap: 1rem; margin-bottom: 1.25rem; }
            label { display: block; font-size: 0.8rem; font-weight: 700; color: var(--muted); margin: 0.65rem 0 0.25rem; }
            input, select, textarea {
              width: 100%; padding: 0.55rem 0.75rem; border-radius: 10px; border: 1px solid var(--border);
              background: var(--card-2); color: var(--text); font: inherit; font-size: 0.9rem;
            }
            textarea { min-height: 76px; resize: vertical; font-family: ui-monospace, Menlo, monospace; font-size: 0.82rem; }
            input:focus, select:focus, textarea:focus { outline: none; border-color: var(--border-hi); }
            .row { display: flex; gap: 0.5rem; flex-wrap: wrap; align-items: center; margin-top: 0.75rem; }
            button {
              padding: 0.52rem 0.95rem; border-radius: 10px; border: 1px solid var(--border);
              background: var(--card-2); color: var(--text); font-weight: 700; font-size: 0.84rem; cursor: pointer;
            }
            button:hover { border-color: var(--border-hi); }
            button.primary {
              background: linear-gradient(135deg, #0ea5e9, #4f46e5); color: #fff; border-color: transparent;
            }
            pre {
              margin: 0.75rem 0 0; padding: 0.85rem; border-radius: 10px; background: var(--code-bg); color: #e2e8f0;
              font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 0.8rem; overflow-x: auto; max-height: 300px;
              white-space: pre-wrap; word-break: break-word;
            }
            table { width: 100%; border-collapse: collapse; font-size: 0.86rem; }
            th, td { text-align: left; padding: 0.6rem 0.65rem; border-bottom: 1px solid var(--border); vertical-align: middle; }
            th { color: var(--muted); font-size: 0.74rem; text-transform: uppercase; letter-spacing: 0.05em; }
            tr:last-child td { border-bottom: none; }
            .method {
              display: inline-block; padding: 0.14rem 0.45rem; border-radius: 6px; font-weight: 800; font-size: 0.72rem;
              font-family: ui-monospace, Menlo, monospace;
            }
            .m-get { background: rgba(52,211,153,.15); color: var(--ok); }
            .m-post { background: rgba(56,189,248,.16); color: var(--accent); }
            code { font-family: ui-monospace, Menlo, monospace; font-size: 0.84em; }
            .auth-bar {
              display: flex; flex-wrap: wrap; gap: 0.6rem; align-items: center;
              padding: 0.75rem 1rem; border-radius: 12px; background: var(--card); border: 1px solid var(--border);
              margin-bottom: 1.25rem;
            }
            .auth-bar input { flex: 1 1 240px; }
            footer { text-align: center; color: var(--muted); font-size: 0.82rem; padding: 1rem 0 2rem; }
            footer a { color: var(--accent); text-decoration: none; }
          </style>
        </head>
        <body>
          <div class="wrap">
            <header>
              <div class="brand">
                <div class="logo">Z</div>
                <div>
                  <h1>Zigvee MCP Server <span style="color:var(--accent);font-weight:700;">v\(version)</span></h1>
                  <div class="sub">Server ID: <code>\(serverTitle)</code> · Streamable-HTTP MCP (JSON-RPC 2.0) + REST API + OpenAI-Compatible Inference</div>
                </div>
              </div>
              <div class="pills">
                <span class="pill pill-ok"><span class="dot"></span><span id="health-label">Online</span></span>
                <span class="pill" id="auth-pill">\(authBadge)</span>
                <button type="button" id="refresh-btn">Refresh</button>
                <button type="button" id="theme-btn">Light Mode</button>
                \(logoutButtonHTML)
              </div>
            </header>

            <div class="auth-bar">
              <strong style="font-size:0.86rem;">API Key (optional):</strong>
              <input id="api-key" type="password" placeholder="Bearer token if --mcp-api-key is configured (stored in sessionStorage only)">
              <button type="button" class="primary" id="save-key-btn">Apply Key</button>
              <a href="/api/v1/openapi.json" target="_blank" style="color:var(--accent);font-size:0.84rem;font-weight:700;text-decoration:none;">OpenAPI JSON ↗</a>
            </div>

            <section class="grid">
              <div class="card">
                <h2>Host &amp; Runtime</h2>
                <div class="stat-val" id="host-name">Loading…</div>
                <div class="stat-label" id="host-meta">Checking /api/v1/status…</div>
              </div>
              <div class="card">
                <h2>Chat Models</h2>
                <div class="tag-list" id="chat-models"><span class="sub">Loading…</span></div>
              </div>
              <div class="card">
                <h2>Image &amp; Media Backends</h2>
                <div class="tag-list" id="image-models"><span class="sub">Loading…</span></div>
              </div>
              <div class="card">
                <h2>MCP Tools</h2>
                <div class="tag-list" id="tool-tags"><span class="sub">Loading…</span></div>
              </div>
            </section>

            <section class="card" style="margin-bottom:1.25rem;">
              <h2>
                <span>
                  <a href="/coder" target="_blank" style="color:inherit;text-decoration:none;" title="Open Live Autonomous Coder in its own fullscreen window">Live Autonomous Coder ↗</a>
                  <span class="pill" id="autoloop-status-pill" style="margin-left:0.4rem;">Idle</span>
                </span>
                <span style="display:flex;gap:0.5rem;align-items:center;flex-wrap:wrap;">
                  <span class="sub" id="autoloop-savings-pill">0 local tok · $0.00 saved</span>
                  <a href="/coder" target="_blank" style="text-decoration:none;"><button type="button" style="padding:0.35rem 0.75rem;">⛶ Pop Out Window</button></a>
                  <button type="button" id="autoloop-pause-btn" style="padding:0.35rem 0.75rem;">⏸ Pause</button>
                  <button type="button" class="primary" id="autoloop-resume-btn" style="padding:0.35rem 0.75rem;">▶ Resume</button>
                </span>
              </h2>
              <div class="sub" id="autoloop-meta" style="margin-bottom:0.55rem;">Waiting for <code>zigvee --autoloop</code>…</div>
              <pre id="live-code-stream" style="min-height:240px;max-height:420px;white-space:pre-wrap;word-break:break-word;font-size:0.8rem;line-height:1.45;cursor:pointer;" title="Click to open in its own fullscreen window" onclick="window.open('/coder', '_blank')">No live coding stream yet. Start `zigvee --autoloop --forever --mcp-url http://127.0.0.1:8090` to stream Swift code &amp; test output in real time.</pre>
            </section>

            <section class="card" style="margin-bottom:1.25rem;">
              <h2>
                <span>AutoLoop Workspace, Feature Queue &amp; Build Tracker <span class="pill" id="feat-built-pill" style="margin-left:0.4rem;">0 built</span> <span class="pill" id="feat-req-pill" style="margin-left:0.25rem;">0 queued</span></span>
                <span class="sub" id="ws-status-pill">Loading workspace…</span>
              </h2>
              <div class="two-col" style="margin-bottom:0.85rem;">
                <div>
                  <label for="ws-dir-input">Codebase Directory for AutoLoop to Improve (saved in <code>zigvee.db</code>)</label>
                  <div class="row" style="margin-top:0.25rem;">
                    <input id="ws-dir-input" placeholder="/path/to/your/swift/project" style="flex:1;">
                    <button type="button" class="primary" id="ws-save-btn">Save Directory</button>
                  </div>
                  <div class="sub" id="ws-save-msg" style="margin-top:0.4rem;">AutoLoop checks this directory on startup &amp; between cycles.</div>
                  <label style="margin-top:0.9rem;">Recent Git Commits in Workspace</label>
                  <div style="overflow-x:auto;max-height:190px;overflow-y:auto;border:1px solid var(--border);border-radius:10px;">
                    <table>
                      <thead><tr><th>SHA</th><th>Date</th><th>Author</th><th>Commit</th></tr></thead>
                      <tbody id="ws-commits-body"><tr><td colspan="4" style="color:var(--muted);">Loading git history…</td></tr></tbody>
                    </table>
                  </div>
                </div>
                <div>
                  <label for="feat-title">Post a New Feature Request into <code>zigvee.db</code> (Built First by AutoLoop!)</label>
                  <input id="feat-title" placeholder="Short feature title (e.g. Add CSV export to /api/v1/tasks)">
                  <div class="row" style="margin-top:0.45rem;">
                    <select id="feat-cat" style="flex:1;">
                      <option value="feature">Feature</option>
                      <option value="bugfix">Bug Fix</option>
                      <option value="polish">Polish</option>
                      <option value="test">Regression Test</option>
                      <option value="docs">Docs</option>
                    </select>
                    <input id="feat-target" placeholder="Target file (optional, e.g. zigvee/MCPServer.swift)" style="flex:2;">
                  </div>
                  <textarea id="feat-desc" style="min-height:76px;margin-top:0.45rem;" placeholder="Describe what you want AutoLoop to build, edge cases, or exact behavior…"></textarea>
                  <div class="row">
                    <button type="button" class="primary" id="feat-post-btn">➕ Post Feature to Database Queue</button>
                    <span class="sub" id="feat-post-msg"></span>
                  </div>
                </div>
              </div>
              <div class="row" style="margin-top:0;margin-bottom:0.55rem;justify-content:space-between;">
                <div class="row" style="margin-top:0;">
                  <button type="button" class="feat-filter-btn primary" data-filter="all">All</button>
                  <button type="button" class="feat-filter-btn" data-filter="committed">✅ Built / Committed</button>
                  <button type="button" class="feat-filter-btn" data-filter="requested">⏳ Requested</button>
                  <button type="button" class="feat-filter-btn" data-filter="proposed">💡 Waiting for approval</button>
                  <button type="button" class="feat-filter-btn" data-filter="reverted">↩️ Reverted</button>
                  <button type="button" class="feat-filter-btn" data-filter="rejected">🚫 Rejected</button>
                </div>
                <button type="button" id="feat-refresh-btn">Refresh Tracker</button>
              </div>
              <div style="overflow-x:auto;max-height:340px;overflow-y:auto;">
                <table>
                  <thead>
                    <tr><th>Status</th><th>Feature &amp; Details</th><th>Category</th><th>Target File</th><th>Commit</th><th>Updated</th><th>Actions</th></tr>
                  </thead>
                  <tbody id="feat-tracker-body">
                    <tr><td colspan="7" style="color:var(--muted);">No tracked features yet.</td></tr>
                  </tbody>
                </table>
              </div>
            </section>

            <section class="card" style="margin-bottom:1.25rem;">
              <h2>
                <span>Live Task Queue <span class="pill" id="queue-count-pill" style="margin-left:0.4rem;">Idle</span> <span class="pill" id="queue-time-pill" style="margin-left:0.3rem;">Total: 0s</span></span>
                <span class="sub"><code>GET /api/v1/tasks</code> · SQLite live timer</span>
              </h2>
              <div style="overflow-x:auto;">
                <table>
                  <thead>
                    <tr><th>Status</th><th>Job</th><th>Stage</th><th>Prompt</th><th>Started</th><th>Duration</th></tr>
                  </thead>
                  <tbody id="task-queue-body">
                    <tr><td colspan="6" style="color:var(--muted);">No active or recent tasks yet.</td></tr>
                  </tbody>
                </table>
              </div>
            </section>

            <section class="two-col">
              <div class="card">
                <h2>Quick Tool Runner <span class="sub"><code>POST /api/v1/tools/{name}</code></span></h2>
                <label for="tool-select">Select MCP Tool</label>
                <select id="tool-select"></select>
                <label for="tool-args">JSON Arguments</label>
                <textarea id="tool-args">{}</textarea>
                <div class="row">
                  <button type="button" class="primary" id="run-tool-btn">Run Tool</button>
                  <button type="button" id="sysinfo-btn">system_info</button>
                  <button type="button" id="disk-btn">disk_usage</button>
                  <button type="button" id="memlist-btn">memory_list</button>
                </div>
                <pre id="tool-output">Select a tool and click Run Tool.</pre>
              </div>

              <div class="card">
                <h2>Quick Chat Test <span class="sub"><code>POST /v1/chat/completions</code></span></h2>
                <label for="chat-model">Model</label>
                <select id="chat-model"></select>
                <label for="chat-prompt">Prompt</label>
                <textarea id="chat-prompt" placeholder="Ask the MCP host a quick question…">Say hello in one sentence and tell me what model you are.</textarea>
                <div class="row">
                  <button type="button" class="primary" id="send-chat-btn">Send Prompt</button>
                  <span class="sub" id="chat-status"></span>
                </div>
                <pre id="chat-output">Response will appear here.</pre>
              </div>
            </section>

            <section class="card" style="margin-bottom:1.25rem;">
              <h2>
                <span>Hot Code Swap &amp; Zero-Downtime Upgrades <span class="pill" id="hot-sanity-pill" style="margin-left:0.4rem;">Checking…</span></span>
                <span style="display:flex;gap:0.5rem;align-items:center;flex-wrap:wrap;">
                  <span class="sub" id="hot-meta-pill">Schema v1 · 0 modules</span>
                  <button type="button" id="hot-sanity-btn" style="padding:0.35rem 0.75rem;">✓ Sanity Check</button>
                  <button type="button" id="hot-refresh-btn" style="padding:0.35rem 0.75rem;">Refresh</button>
                </span>
              </h2>
              <div class="two-col" style="margin-bottom:0.75rem;">
                <div>
                  <label>Level 1 — Loaded Hot Modules (BEAM Current &amp; Old Slots)</label>
                  <div style="overflow-x:auto;">
                    <table>
                      <thead><tr><th>Module</th><th>Current</th><th>Old</th><th>In-Flight</th><th>Actions</th></tr></thead>
                      <tbody id="hot-modules-body"><tr><td colspan="5" style="color:var(--muted);">No hot modules loaded yet.</td></tr></tbody>
                    </table>
                  </div>
                </div>
                <div>
                  <label for="hot-mod-name">Quick Hot-Compile &amp; Swap Swift Module (<code>POST /api/v1/hot/load</code>)</label>
                  <div class="row" style="margin-top:0;">
                    <input id="hot-mod-name" value="greeter" placeholder="module name" style="flex:1;">
                    <input id="hot-mod-ver" value="1.0.0" placeholder="version" style="flex:1;">
                  </div>
                  <textarea id="hot-mod-src" style="min-height:110px;margin-top:0.5rem;">import Foundation

        @_cdecl("zigvee_module_invoke")
        public func zigvee_module_invoke(_ action: UnsafePointer&lt;CChar&gt;?, _ payload: UnsafePointer&lt;CChar&gt;?) -&gt; UnsafeMutablePointer&lt;CChar&gt;? {
            let act = action.map { String(cString: $0) } ?? "ping"
            return strdup("v1.0.0 handled \\(act)")
        }</textarea>
                  <div class="row">
                    <button type="button" class="primary" id="hot-load-btn">⚡ Compile &amp; Hot-Swap</button>
                    <button type="button" id="hot-invoke-btn">▶ Invoke Current</button>
                    <button type="button" id="hot-purge-btn">🗑 Purge Old</button>
                  </div>
                </div>
              </div>
              <pre id="hot-output" style="min-height:80px;max-height:220px;">Ready for Level 1 (Module Hot-Swap), Level 2 (.appup/.relup Stateful Upgrades), and Level 3 (otp_patch_apply + sanity_check).</pre>
            </section>

            <section class="card" style="margin-bottom:1.25rem;">
              <h2>
                <span>JEPA World Model — Embedding Predictor, Critic &amp; Planner <span class="pill" id="jepa-status-pill" style="margin-left:0.4rem;">64-dim · EMA</span></span>
                <span style="display:flex;gap:0.5rem;align-items:center;flex-wrap:wrap;">
                  <span class="sub" id="jepa-meta-pill">0 steps · 0 memories</span>
                  <button type="button" id="jepa-refresh-btn" style="padding:0.35rem 0.75rem;">Refresh</button>
                </span>
              </h2>
              <div class="two-col" style="margin-bottom:0.75rem;">
                <div>
                  <label for="jepa-ctx">Context / Current State</label>
                  <textarea id="jepa-ctx" style="min-height:64px;">Zigvee uses SQLite WAL mode with FTS5 full-text search across zigvee.db on macOS, Linux, and Windows.</textarea>
                  <label for="jepa-cand">Candidate Claim (Critic) or Goal State (Planner)</label>
                  <textarea id="jepa-cand" style="min-height:64px;">Zigvee stores persistent state in zigvee.db with SQLite WAL and FTS5 search.</textarea>
                  <div class="row">
                    <button type="button" class="primary" id="jepa-critic-btn">🛡 Run Critic (Hallucination Check)</button>
                    <button type="button" id="jepa-predict-btn">🔮 Predict Latent</button>
                    <button type="button" id="jepa-train-btn">⚡ Train EMA Step</button>
                  </div>
                </div>
                <div>
                  <label for="jepa-plans">Multi-Step Candidate Plans (one plan per line; separate steps with <code>-&gt;</code>)</label>
                  <textarea id="jepa-plans" style="min-height:110px;">Run swift test -&gt; Verify SQLite FTS5 integrity -&gt; Deploy release binary
        Skip all tests -&gt; Force delete database</textarea>
                  <div class="row">
                    <button type="button" class="primary" id="jepa-plan-btn">🧭 Rank Plans in Latent Space</button>
                    <button type="button" id="jepa-mem-btn">🧠 Save Episode to Memory</button>
                  </div>
                </div>
              </div>
              <pre id="jepa-output" style="min-height:90px;max-height:240px;">Ready: Context Encoder + Action Predictor + Stop-Gradient EMA Target Encoder + Critic + Latent Planner (100% Swift).</pre>
            </section>

            <section class="card" style="margin-bottom:1.25rem;">
              <h2>Markdown Memory API <span class="sub"><code>GET/POST /api/v1/memory</code></span></h2>
              <div class="two-col" style="margin-bottom:0;">
                <div>
                  <label for="mem-topic">Topic (optional — leave blank for MEMORY.md)</label>
                  <input id="mem-topic" placeholder="e.g. notes">
                  <label for="mem-entry">Append Memory Entry</label>
                  <textarea id="mem-entry" placeholder="Write a fact or note to persist on this MCP server…"></textarea>
                  <div class="row">
                    <button type="button" class="primary" id="mem-save-btn">Save Entry</button>
                    <button type="button" id="mem-read-btn">Read Topic</button>
                  </div>
                </div>
                <div>
                  <label>Memory Output</label>
                  <pre id="mem-output" style="margin-top:0.25rem;min-height:145px;">Click Read Topic to inspect MEMORY.md.</pre>
                </div>
              </div>
            </section>

            <section class="card">
              <h2>API Endpoints &amp; Quick <code>curl</code> Reference</h2>
              <div style="overflow-x:auto;">
                <table>
                  <thead>
                    <tr><th>Method</th><th>Endpoint</th><th>Description</th><th></th></tr>
                  </thead>
                  <tbody id="endpoints-body"></tbody>
                </table>
              </div>
            </section>

            <footer>
              <strong>Zigvee MCP Server</strong> v\(version) · Connect from Zigvee Desktop using <code id="mcp-url-footer"></code>
            </footer>
          </div>

          <script>
            const origin = window.location.origin;
            document.getElementById("mcp-url-footer").textContent = origin + "/mcp";

            const keyInput = document.getElementById("api-key");
            keyInput.value = localStorage.getItem("zigvee-mcp-key") || sessionStorage.getItem("zigvee-mcp-key") || "";
            function authHeaders(extra = {}) {
              const h = Object.assign({}, extra);
              const k = keyInput.value.trim();
              if (k) h["Authorization"] = "Bearer " + k;
              return h;
            }
            document.getElementById("save-key-btn").addEventListener("click", () => {
              const val = keyInput.value.trim();
              localStorage.setItem("zigvee-mcp-key", val);
              sessionStorage.setItem("zigvee-mcp-key", val);
              loadStatus();
              pollTasks();
              pollAutoLoopLive();
              pollAutoLoopTracker();
              pollHotStatus();
              pollJEPAStatus();
            });

            const root = document.documentElement;
            const themeBtn = document.getElementById("theme-btn");
            if (localStorage.getItem("zigvee-mcp-theme") === "light") root.setAttribute("data-theme", "light");
            function syncTheme() {
              themeBtn.textContent = root.getAttribute("data-theme") === "light" ? "Dark Mode" : "Light Mode";
            }
            syncTheme();
            themeBtn.addEventListener("click", () => {
              const next = root.getAttribute("data-theme") === "light" ? "dark" : "light";
              root.setAttribute("data-theme", next);
              localStorage.setItem("zigvee-mcp-theme", next);
              syncTheme();
            });

            const ENDPOINTS = [
              ["GET", "/health", "Unauthenticated health check, model list, and image capability", `curl -s ${origin}/health`],
              ["GET", "/api/v1/status", "Detailed host metrics, uptime, backends, models, and tools", `curl -s ${origin}/api/v1/status`],
              ["GET", "/api/v1/tasks", "Live task queue (running, queued, and recent MCP jobs)", `curl -s ${origin}/api/v1/tasks`],
              ["GET", "/api/v1/autoloop/config", "Get AutoLoop codebase directory, git branch, and recent commits", `curl -s ${origin}/api/v1/autoloop/config`],
              ["POST", "/api/v1/autoloop/config", "Configure target codebase directory for AutoLoop in zigvee.db", `curl -s -X POST ${origin}/api/v1/autoloop/config -H "Content-Type: application/json" -d '{"workspace_dir":"/path/to/repo"}'`],
              ["GET", "/api/v1/autoloop/features", "List posted feature requests & everything AutoLoop has built", `curl -s ${origin}/api/v1/autoloop/features`],
              ["POST", "/api/v1/autoloop/features", "Post a new feature request into zigvee.db for AutoLoop to build", `curl -s -X POST ${origin}/api/v1/autoloop/features -H "Content-Type: application/json" -d '{"title":"Add health metrics","category":"feature","description":"Expose memory metrics"}'`],
              ["GET", "/api/v1/models", "List chat models and local image generation models", `curl -s ${origin}/api/v1/models`],
              ["GET", "/api/v1/tools", "List MCP tools with JSON input schemas", `curl -s ${origin}/api/v1/tools`],
              ["POST", "/api/v1/tools/{name}", "Invoke any built-in MCP tool via plain JSON REST", `curl -s -X POST ${origin}/api/v1/tools/system_info -H "Content-Type: application/json" -d '{}'`],
              ["GET", "/api/v1/memory", "List saved Markdown (.md) memory files on the MCP host", `curl -s ${origin}/api/v1/memory`],
              ["GET", "/api/v1/memory/{topic}", "Read MEMORY.md (topic=default) or a named topic file", `curl -s ${origin}/api/v1/memory/default`],
              ["POST", "/api/v1/memory", "Append a Markdown entry to MEMORY.md or a topic", `curl -s -X POST ${origin}/api/v1/memory -H "Content-Type: application/json" -d '{"entry":"Hello from API"}'`],
              ["GET", "/api/v1/openapi.json", "OpenAPI 3.0 machine-readable schema", `curl -s ${origin}/api/v1/openapi.json`],
              ["GET", "/api/v1/hot/status", "3-level OTP hot-code-swap overview (modules, upgrades, patches, sanity)", `curl -s ${origin}/api/v1/hot/status`],
              ["POST", "/api/v1/hot/load", "Level 1 BEAM-style hot load (.dylib/.so or live Swift source into Current)", `curl -s -X POST ${origin}/api/v1/hot/load -H "Content-Type: application/json" -d '{"name":"demo","version":"1.0.0","library_path":"/path/to/libdemo.so"}'`],
              ["POST", "/api/v1/hot/invoke", "Invoke Current version of a hot-loaded module", `curl -s -X POST ${origin}/api/v1/hot/invoke -H "Content-Type: application/json" -d '{"module":"demo","action":"ping","payload":"{}"}'`],
              ["POST", "/api/v1/hot/purge", "BEAM-style purge of drained Old module version (dlclose)", `curl -s -X POST ${origin}/api/v1/hot/purge -H "Content-Type: application/json" -d '{"module":"demo","force":false}'`],
              ["POST", "/api/v1/hot/upgrade", "Level 2 .appup/.relup stateful upgrade (suspend, migrations, code_change, execv, resume)", `curl -s -X POST ${origin}/api/v1/hot/upgrade -H "Content-Type: application/json" -d '{"to_version":"1.0.1","kv_state_transforms":[{"namespace":"app","key":"cfg","merge_json":{"v":2}}]}'`],
              ["POST", "/api/v1/hot/patch", "Level 3 otp_patch_apply (runtime_dependencies, SHA-256, backup & sanity_check)", `curl -s -X POST ${origin}/api/v1/hot/patch -H "Content-Type: application/json" -d '{"bundle_path":"/path/to/patch_dir"}'`],
              ["POST", "/api/v1/hot/rollback", "Roll back an applied Level 3 patch from its backup snapshot", `curl -s -X POST ${origin}/api/v1/hot/rollback -H "Content-Type: application/json" -d '{"patch_id":"patch-1"}'`],
              ["GET", "/api/v1/hot/sanity", "Run Level 3 system_information:sanity_check()", `curl -s ${origin}/api/v1/hot/sanity`],
              ["GET", "/api/v1/jepa/status", "JEPA World Model status (EMA target encoder, latent dim, collapse diagnostics)", `curl -s ${origin}/api/v1/jepa/status`],
              ["POST", "/api/v1/jepa/encode", "JEPA Perception + Context/Target Encoder (64-dim latent embedding)", `curl -s -X POST ${origin}/api/v1/jepa/encode -H "Content-Type: application/json" -d '{"text":"Zigvee SQLite WAL engine","role":"context"}'`],
              ["POST", "/api/v1/jepa/predict", "JEPA Context Encoder + Action-Conditioned Predictor (latent transition rollout)", `curl -s -X POST ${origin}/api/v1/jepa/predict -H "Content-Type: application/json" -d '{"context":"Build failing on type mismatch","action":"Fix Float array type","actual_target":"Tests pass"}'`],
              ["POST", "/api/v1/jepa/train", "JEPA self-supervised training (stop-gradient EMA Target Encoder + anti-collapse)", `curl -s -X POST ${origin}/api/v1/jepa/train -H "Content-Type: application/json" -d '{"pairs":[{"context":"code edit","action":"run swift test","target":"all tests pass"}],"epochs":3}'`],
              ["POST", "/api/v1/jepa/critic", "JEPA Cost/Critic hallucination & grounding scorer in embedding space", `curl -s -X POST ${origin}/api/v1/jepa/critic -H "Content-Type: application/json" -d '{"context":"Zigvee uses Swift and SQLite","candidate":"Zigvee uses Swift with SQLite WAL"}'`],
              ["POST", "/api/v1/jepa/plan", "JEPA Multi-Step Latent Planner ranking candidate plans by goal energy", `curl -s -X POST ${origin}/api/v1/jepa/plan -H "Content-Type: application/json" -d '{"current_state":"Unverified patch","goal_state":"Tested release deployed","candidate_plans":[{"label":"Safe","steps":["Run tests","Deploy"]}]}'`],
              ["POST", "/api/v1/jepa/memory", "Store episodic latent state/action/outcome memory in zigvee.db", `curl -s -X POST ${origin}/api/v1/jepa/memory -H "Content-Type: application/json" -d '{"state":"Build broken","action":"Fix Sendable capture","outcome":"Build green","reward":1.0}'`],
              ["POST", "/api/v1/jepa/memory/search", "Semantic cosine search over JEPA episodic memories", `curl -s -X POST ${origin}/api/v1/jepa/memory/search -H "Content-Type: application/json" -d '{"query":"build green","limit":5}'`],
              ["POST", "/mcp", "Streamable-HTTP MCP JSON-RPC 2.0 (initialize, tools/list, tools/call)", `curl -s -X POST ${origin}/mcp -H "Content-Type: application/json" -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'`],
              ["GET", "/v1/models", "OpenAI-compatible model catalog", `curl -s ${origin}/v1/models`],
              ["POST", "/v1/chat/completions", "OpenAI-compatible chat completions (streaming SSE & JSON)", `curl -s -X POST ${origin}/v1/chat/completions -H "Content-Type: application/json" -d '{"model":"default","messages":[{"role":"user","content":"Hello"}],"stream":false}'`],
              ["POST", "/v1/images/generations", "OpenAI-compatible image generation (returns base64 PNG)", `curl -s -X POST ${origin}/v1/images/generations -H "Content-Type: application/json" -d '{"prompt":"a calm alpine lake at sunrise","size":"512x512"}'`],
              ["POST", "/v1/audio/generations", "Generate an AI song (.mp3 or .wav) on the MCP host", `curl -s -X POST ${origin}/v1/audio/generations -H "Content-Type: application/json" -d '{"prompt":"upbeat synthwave anthem","duration":30,"format":"mp3"}'`],
              ["POST", "/v1/videos/generations", "Generate an H.264/AAC .mp4 video (optional image + soundtrack)", `curl -s -X POST ${origin}/v1/videos/generations -H "Content-Type: application/json" -d '{"prompt":"futuristic neon city at dusk","duration":10}'`]
            ];

            const epBody = document.getElementById("endpoints-body");
            ENDPOINTS.forEach(([m, path, desc, cmd]) => {
              const tr = document.createElement("tr");
              tr.innerHTML = `
                <td><span class="method ${m === "GET" ? "m-get" : "m-post"}">${m}</span></td>
                <td><code>${path}</code></td>
                <td style="color:var(--muted)">${desc}</td>
                <td><button type="button">Copy curl</button></td>`;
              tr.querySelector("button").addEventListener("click", async (e) => {
                const k = keyInput.value.trim();
                const full = k && path !== "/health" && path !== "/api/v1/openapi.json"
                  ? cmd.replace("curl -s", `curl -s -H "Authorization: Bearer ${k}"`)
                  : cmd;
                try {
                  await navigator.clipboard.writeText(full);
                  e.target.textContent = "Copied!";
                  setTimeout(() => { e.target.textContent = "Copy curl"; }, 1300);
                } catch {}
              });
              epBody.appendChild(tr);
            });

            function renderTags(elId, items, emptyText) {
              const el = document.getElementById(elId);
              el.innerHTML = "";
              if (!items || items.length === 0) {
                el.innerHTML = `<span class="sub">${emptyText}</span>`;
                return;
              }
              items.forEach((item) => {
                const s = document.createElement("span");
                s.className = "tag";
                s.textContent = item;
                el.appendChild(s);
              });
            }

            async function loadStatus() {
              try {
                const hRes = await fetch("/health");
                const health = await hRes.json();
                document.getElementById("health-label").textContent = health.status === "ok" ? "Online" : "Degraded";
                renderTags("chat-models", health.models || [], "No chat models loaded");
                const imgInfo = health.image_generation || {};
                const musicInfo = health.music_generation || {};
                const videoInfo = health.video_generation || {};
                const mediaTags = [];
                if (imgInfo.available) (imgInfo.models || []).forEach((m) => mediaTags.push("Image: " + m));
                if (musicInfo.available) mediaTags.push("Music: ready (" + (musicInfo.models || []).length + " parts)");
                if (videoInfo.available) mediaTags.push("Video: H.264/AAC");
                renderTags("image-models", mediaTags, "Not configured");

                const sel = document.getElementById("chat-model");
                const prev = sel.value;
                sel.innerHTML = "";
                const modelList = (health.models && health.models.length) ? health.models : ["default"];
                modelList.forEach((m) => {
                  const opt = document.createElement("option");
                  opt.value = m; opt.textContent = m;
                  sel.appendChild(opt);
                });
                if (prev && modelList.includes(prev)) sel.value = prev;

                const sRes = await fetch("/api/v1/status", { headers: authHeaders() });
                if (sRes.status === 401) {
                  document.getElementById("host-name").textContent = "Auth Required";
                  document.getElementById("host-meta").textContent = "Enter your Bearer API key above to inspect host details and run tools.";
                  return;
                }
                const st = await sRes.json();
                const host = st.host || {};
                const memGB = host.memory_bytes ? (host.memory_bytes / (1024 ** 3)).toFixed(1) + " GiB RAM" : "";
                document.getElementById("host-name").textContent = host.name || st.server || "MCP Host";
                document.getElementById("host-meta").textContent = `${host.cpu_cores || "?"} cores · ${memGB} · server uptime ${st.server_uptime_seconds || 0}s`;
                renderTags("tool-tags", st.tools || [], "None");

                const toolSel = document.getElementById("tool-select");
                const prevTool = toolSel.value;
                toolSel.innerHTML = "";
                (st.tools || []).forEach((t) => {
                  const opt = document.createElement("option");
                  opt.value = t; opt.textContent = t;
                  toolSel.appendChild(opt);
                });
                if (prevTool && (st.tools || []).includes(prevTool)) toolSel.value = prevTool;
                if (st.tasks) renderTasks(st.tasks);
              } catch (err) {
                document.getElementById("health-label").textContent = "Error";
                document.getElementById("host-meta").textContent = String(err);
              }
            }

            function fmtElapsed(sec) {
              const s = Math.max(0, Math.floor(Number(sec) || 0));
              const h = Math.floor(s / 3600);
              const m = Math.floor((s % 3600) / 60);
              const r = s % 60;
              if (h > 0) return `${h}h ${String(m).padStart(2, "0")}m ${String(r).padStart(2, "0")}s`;
              if (m > 0) return `${m}m ${String(r).padStart(2, "0")}s`;
              return `${r}s`;
            }

            function fmtClock(iso) {
              if (!iso) return "—";
              const d = new Date(iso);
              if (isNaN(d.getTime())) return iso;
              return d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" });
            }

            let lastTasksSnapshot = null;
            let lastTasksFetchedAt = Date.now();

            function renderTasks(q) {
              lastTasksSnapshot = q;
              const drift = Math.max(0, Math.floor((Date.now() - lastTasksFetchedAt) / 1000));
              const body = document.getElementById("task-queue-body");
              const pill = document.getElementById("queue-count-pill");
              const timePill = document.getElementById("queue-time-pill");
              const active = q.active || [];
              const queued = q.queued || [];
              const recent = q.recent || [];
              if (active.length > 0 || queued.length > 0) {
                pill.textContent = `${active.length} running · ${queued.length} queued`;
                pill.style.borderColor = "var(--border-hi)";
                pill.style.color = "var(--accent)";
              } else {
                pill.textContent = recent.length ? `Idle · ${recent.length} recent` : "Idle";
                pill.style.borderColor = "var(--border)";
                pill.style.color = "var(--muted)";
              }
              const activeSec = (Number(q.active_elapsed_seconds) || 0) + (active.length * drift);
              const totalSec = (Number(q.total_elapsed_seconds) || 0) + (active.length * drift);
              if (timePill) {
                timePill.textContent = active.length > 0
                  ? `Active: ${fmtElapsed(activeSec)} · Total: ${fmtElapsed(totalSec)}`
                  : `Total Tracked: ${fmtElapsed(totalSec)}`;
              }
              const all = [...active, ...queued, ...recent];
              body.innerHTML = "";
              if (all.length === 0) {
                body.innerHTML = '<tr><td colspan="6" style="color:var(--muted);">No active or recent tasks yet.</td></tr>';
                return;
              }
              all.forEach((t) => {
                const tr = document.createElement("tr");
                const cls = t.status === "running" ? "m-post" : (t.status === "completed" ? "m-get" : "");
                const color = t.status === "failed" ? "color:var(--err);" : (t.status === "queued" ? "color:var(--warn);" : "");
                const td1 = document.createElement("td");
                td1.innerHTML = `<span class="method ${cls}" style="${color}">${String(t.status || "").toUpperCase()}</span>`;
                const td2 = document.createElement("td");
                td2.innerHTML = `<strong>${t.label || t.kind || ""}</strong>`;
                const td3 = document.createElement("td");
                td3.textContent = t.error ? `${t.stage}: ${t.error}` : (t.stage || "");
                const td4 = document.createElement("td");
                td4.style.color = "var(--muted)";
                td4.textContent = t.prompt || "";
                const td5 = document.createElement("td");
                td5.style.color = "var(--muted)";
                td5.innerHTML = `<code>${fmtClock(t.started_at || t.created_at)}</code>`;
                const td6 = document.createElement("td");
                const liveDur = (Number(t.elapsed_seconds) || 0) + (t.status === "running" ? drift : 0);
                td6.innerHTML = `<code>${fmtElapsed(liveDur)}</code>`;
                tr.append(td1, td2, td3, td4, td5, td6);
                body.appendChild(tr);
              });
            }

            async function pollTasks() {
              try {
                const res = await fetch("/api/v1/tasks", { headers: authHeaders() });
                if (res.ok) {
                  lastTasksFetchedAt = Date.now();
                  renderTasks(await res.json());
                }
              } catch {}
            }
            setInterval(pollTasks, 3000);
            setInterval(() => {
              if (lastTasksSnapshot && (lastTasksSnapshot.active || []).length > 0) {
                renderTasks(lastTasksSnapshot);
              }
            }, 1000);

            async function pollAutoLoopLive() {
              try {
                const res = await fetch("/api/v1/autoloop/live", { headers: authHeaders() });
                if (!res.ok) return;
                const data = await res.json();
                const pill = document.getElementById("autoloop-status-pill");
                const meta = document.getElementById("autoloop-meta");
                const sav = document.getElementById("autoloop-savings-pill");
                const pre = document.getElementById("live-code-stream");
                const pauseBtn = document.getElementById("autoloop-pause-btn");
                const resumeBtn = document.getElementById("autoloop-resume-btn");
                const st = data.state || {};
                const s = data.savings || {};
                sav.textContent = `${(s.totalTokens || 0).toLocaleString()} local tok · ~$${Number(s.estimatedUSDSaved || 0).toFixed(2)} saved`;
                if (data.paused) {
                  pill.textContent = "PAUSED";
                  pill.style.borderColor = "var(--warn)";
                  pill.style.color = "var(--warn)";
                  pauseBtn.disabled = true;
                  resumeBtn.disabled = false;
                } else if (st.running) {
                  pill.textContent = st.forever ? `RUNNING · FOREVER (Cycle ${st.cycle || 1})` : `RUNNING (${st.iteration || 0})`;
                  pill.style.borderColor = "var(--border-hi)";
                  pill.style.color = "var(--accent)";
                  pauseBtn.disabled = false;
                  resumeBtn.disabled = true;
                } else {
                  pill.textContent = "IDLE";
                  pill.style.borderColor = "var(--border)";
                  pill.style.color = "var(--muted)";
                  pauseBtn.disabled = false;
                  resumeBtn.disabled = false;
                }
                if (st.taskTitle) {
                  meta.innerHTML = `<strong>${st.mode || "autoloop"}</strong> · <code>${st.targetFile || ""}</code> · ${st.taskTitle} — <span>${st.stage || ""}</span> · ✅ ${st.committed || 0} committed · ↩️ ${st.reverted || 0} reverted`;
                }
                if (typeof data.stream === "string" && data.stream.length > 0) {
                  const atBottom = (pre.scrollHeight - pre.scrollTop - pre.clientHeight) < 60;
                  if (pre.textContent !== data.stream) {
                    pre.textContent = data.stream;
                    if (atBottom) pre.scrollTop = pre.scrollHeight;
                  }
                }
              } catch {}
            }
            document.getElementById("autoloop-pause-btn").addEventListener("click", async () => {
              await fetch("/api/v1/autoloop/pause", { method: "POST", headers: authHeaders() });
              pollAutoLoopLive();
              pollTasks();
            });
            document.getElementById("autoloop-resume-btn").addEventListener("click", async () => {
              await fetch("/api/v1/autoloop/resume", { method: "POST", headers: authHeaders() });
              pollAutoLoopLive();
              pollTasks();
            });
            pollAutoLoopLive();
            setInterval(pollAutoLoopLive, 1500);

            async function runTool(name, argsText) {
              const out = document.getElementById("tool-output");
              out.textContent = `Running ${name}…`;
              try {
                const body = argsText ? JSON.parse(argsText) : {};
                const res = await fetch("/api/v1/tools/" + encodeURIComponent(name), {
                  method: "POST",
                  headers: authHeaders({ "Content-Type": "application/json" }),
                  body: JSON.stringify(body)
                });
                const data = await res.json();
                if (data.image_base64) {
                  out.textContent = JSON.stringify({ ...data, image_base64: `<${data.image_base64.length} base64 chars>` }, null, 2);
                } else {
                  out.textContent = typeof data.output === "string" ? data.output : JSON.stringify(data, null, 2);
                }
              } catch (err) {
                out.textContent = "Error: " + err;
              }
            }

            document.getElementById("run-tool-btn").addEventListener("click", () => {
              runTool(document.getElementById("tool-select").value, document.getElementById("tool-args").value);
            });
            document.getElementById("sysinfo-btn").addEventListener("click", () => runTool("system_info", "{}"));
            document.getElementById("disk-btn").addEventListener("click", () => runTool("disk_usage", "{}"));
            document.getElementById("memlist-btn").addEventListener("click", () => runTool("memory_list", "{}"));

            document.getElementById("send-chat-btn").addEventListener("click", async () => {
              const out = document.getElementById("chat-output");
              const st = document.getElementById("chat-status");
              const model = document.getElementById("chat-model").value || "default";
              const prompt = document.getElementById("chat-prompt").value.trim();
              if (!prompt) return;
              st.textContent = "Generating…";
              out.textContent = "";
              const t0 = performance.now();
              try {
                const res = await fetch("/v1/chat/completions", {
                  method: "POST",
                  headers: authHeaders({ "Content-Type": "application/json" }),
                  body: JSON.stringify({ model, messages: [{ role: "user", content: prompt }], stream: false })
                });
                const data = await res.json();
                const ms = Math.round(performance.now() - t0);
                if (!res.ok) {
                  out.textContent = JSON.stringify(data, null, 2);
                  st.textContent = `HTTP ${res.status} (${ms} ms)`;
                  return;
                }
                const text = data.choices && data.choices[0] && data.choices[0].message ? data.choices[0].message.content : JSON.stringify(data, null, 2);
                out.textContent = text;
                st.textContent = `Done in ${ms} ms`;
              } catch (err) {
                out.textContent = "Error: " + err;
                st.textContent = "Failed";
              }
            });

            document.getElementById("mem-read-btn").addEventListener("click", async () => {
              const out = document.getElementById("mem-output");
              const topic = document.getElementById("mem-topic").value.trim() || "default";
              try {
                const res = await fetch("/api/v1/memory/" + encodeURIComponent(topic), { headers: authHeaders() });
                const data = await res.json();
                out.textContent = typeof data.content === "string" ? (data.content || "(empty)") : JSON.stringify(data, null, 2);
              } catch (err) { out.textContent = "Error: " + err; }
            });

            document.getElementById("mem-save-btn").addEventListener("click", async () => {
              const out = document.getElementById("mem-output");
              const topic = document.getElementById("mem-topic").value.trim();
              const entry = document.getElementById("mem-entry").value.trim();
              if (!entry) return;
              try {
                const res = await fetch("/api/v1/memory", {
                  method: "POST",
                  headers: authHeaders({ "Content-Type": "application/json" }),
                  body: JSON.stringify({ topic, entry })
                });
                const data = await res.json();
                out.textContent = JSON.stringify(data, null, 2);
                if (res.ok) document.getElementById("mem-entry").value = "";
              } catch (err) { out.textContent = "Error: " + err; }
            });

            async function pollHotStatus() {
              try {
                const res = await fetch("/api/v1/hot/status", { headers: authHeaders() });
                if (!res.ok) return;
                const data = await res.json();
                const l1 = data.level1_modules || {};
                const l2 = data.level2_upgrades || {};
                const l3 = data.level3_patches || {};
                const sanity = l3.sanity || {};
                const pill = document.getElementById("hot-sanity-pill");
                const meta = document.getElementById("hot-meta-pill");
                if (pill) {
                  pill.textContent = sanity.healthy ? "SANITY OK" : "SANITY WARN";
                  pill.style.color = sanity.healthy ? "var(--ok)" : "var(--err)";
                }
                if (meta) {
                  meta.textContent = `Schema v${data.schema_user_version || 1} · ${l1.count || 0} modules · ${l2.migrations_applied || 0} migrations · ${(l3.recent_patches || []).length} patches`;
                }
                const tbody = document.getElementById("hot-modules-body");
                if (tbody) {
                  const mods = l1.modules || [];
                  if (mods.length === 0) {
                    tbody.innerHTML = '<tr><td colspan="5" style="color:var(--muted);">No hot modules loaded yet.</td></tr>';
                  } else {
                    tbody.innerHTML = "";
                    mods.forEach((m) => {
                      const tr = document.createElement("tr");
                      const cur = m.current ? `<code>${m.current.version}</code>` : "—";
                      const old = m.old ? `<code>${m.old.version}</code>` : "—";
                      const inF = (m.current ? m.current.in_flight_calls : 0) + (m.old ? m.old.in_flight_calls : 0);
                      tr.innerHTML = `<td><strong>${m.name}</strong></td><td>${cur}</td><td>${old}</td><td><code>${inF}</code></td><td></td>`;
                      const tdAct = tr.lastElementChild;
                      const invBtn = document.createElement("button");
                      invBtn.type = "button"; invBtn.textContent = "Invoke"; invBtn.style.padding = "0.2rem 0.5rem"; invBtn.style.marginRight = "0.3rem";
                      invBtn.onclick = () => invokeHotModule(m.name);
                      tdAct.appendChild(invBtn);
                      if (m.old) {
                        const pBtn = document.createElement("button");
                        pBtn.type = "button"; pBtn.textContent = "Purge Old"; pBtn.style.padding = "0.2rem 0.5rem";
                        pBtn.onclick = () => purgeHotModule(m.name);
                        tdAct.appendChild(pBtn);
                      }
                      tbody.appendChild(tr);
                    });
                  }
                }
              } catch {}
            }
            async function invokeHotModule(modName) {
              const out = document.getElementById("hot-output");
              out.textContent = `Invoking Current version of ${modName}…`;
              const res = await fetch("/api/v1/hot/invoke", {
                method: "POST",
                headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({ module: modName, action: "ping", payload: "{}" })
              });
              out.textContent = JSON.stringify(await res.json(), null, 2);
              pollHotStatus();
            }
            async function purgeHotModule(modName) {
              const out = document.getElementById("hot-output");
              out.textContent = `Purging Old version of ${modName}…`;
              const res = await fetch("/api/v1/hot/purge", {
                method: "POST",
                headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({ module: modName, force: false })
              });
              out.textContent = JSON.stringify(await res.json(), null, 2);
              pollHotStatus();
            }
            document.getElementById("hot-load-btn").addEventListener("click", async () => {
              const out = document.getElementById("hot-output");
              const name = document.getElementById("hot-mod-name").value.trim();
              const version = document.getElementById("hot-mod-ver").value.trim();
              const swift_source = document.getElementById("hot-mod-src").value;
              out.textContent = `Compiling & hot-swapping ${name} (${version})…`;
              const res = await fetch("/api/v1/hot/load", {
                method: "POST",
                headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({ name, version, swift_source, auto_purge_old: false })
              });
              out.textContent = JSON.stringify(await res.json(), null, 2);
              pollHotStatus();
            });
            document.getElementById("hot-invoke-btn").addEventListener("click", () => {
              invokeHotModule(document.getElementById("hot-mod-name").value.trim());
            });
            document.getElementById("hot-purge-btn").addEventListener("click", () => {
              purgeHotModule(document.getElementById("hot-mod-name").value.trim());
            });
            document.getElementById("hot-sanity-btn").addEventListener("click", async () => {
              const out = document.getElementById("hot-output");
              const res = await fetch("/api/v1/hot/sanity", { headers: authHeaders() });
              out.textContent = JSON.stringify(await res.json(), null, 2);
              pollHotStatus();
            });
            document.getElementById("hot-refresh-btn").addEventListener("click", pollHotStatus);
            pollHotStatus();
            setInterval(pollHotStatus, 5000);

            async function pollJEPAStatus() {
              try {
                const res = await fetch("/api/v1/jepa/status", { headers: authHeaders() });
                if (!res.ok) return;
                const d = await res.json();
                const pill = document.getElementById("jepa-status-pill");
                const meta = document.getElementById("jepa-meta-pill");
                const diag = d.collapse_diagnostics || {};
                if (pill) {
                  pill.textContent = `${d.latent_dim || 64}-dim · EMA τ=${d.ema_decay || 0.99} · Collapse: ${diag.collapse_risk || "low"}`;
                  pill.style.color = diag.collapse_risk === "high" ? "var(--err)" : "var(--ok)";
                }
                if (meta) {
                  meta.textContent = `${d.training_steps || 0} EMA steps · avg E=${Number(d.avg_prediction_energy || 0).toFixed(3)} · ${d.memory_episodes || 0} episodes`;
                }
              } catch {}
            }
            document.getElementById("jepa-critic-btn").addEventListener("click", async () => {
              const out = document.getElementById("jepa-output");
              out.textContent = "Evaluating in JEPA embedding space…";
              const res = await fetch("/api/v1/jepa/critic", {
                method: "POST",
                headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({
                  context: document.getElementById("jepa-ctx").value,
                  candidate: document.getElementById("jepa-cand").value,
                  use_memory: true
                })
              });
              out.textContent = JSON.stringify(await res.json(), null, 2);
              pollJEPAStatus();
            });
            document.getElementById("jepa-predict-btn").addEventListener("click", async () => {
              const out = document.getElementById("jepa-output");
              out.textContent = "Predicting latent target embedding…";
              const res = await fetch("/api/v1/jepa/predict", {
                method: "POST",
                headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({
                  context: document.getElementById("jepa-ctx").value,
                  actual_target: document.getElementById("jepa-cand").value
                })
              });
              const data = await res.json();
              if (data.context_embedding) data.context_embedding = `[${data.context_embedding.length} floats]`;
              if (data.predicted_embedding) data.predicted_embedding = `[${data.predicted_embedding.length} floats]`;
              out.textContent = JSON.stringify(data, null, 2);
              pollJEPAStatus();
            });
            document.getElementById("jepa-train-btn").addEventListener("click", async () => {
              const out = document.getElementById("jepa-output");
              out.textContent = "Running stop-gradient EMA training step…";
              const res = await fetch("/api/v1/jepa/train", {
                method: "POST",
                headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({
                  pairs: [{
                    context: document.getElementById("jepa-ctx").value,
                    target: document.getElementById("jepa-cand").value
                  }],
                  epochs: 3
                })
              });
              out.textContent = JSON.stringify(await res.json(), null, 2);
              pollJEPAStatus();
            });
            document.getElementById("jepa-plan-btn").addEventListener("click", async () => {
              const out = document.getElementById("jepa-output");
              out.textContent = "Rolling out candidate plans in JEPA latent space…";
              const lines = document.getElementById("jepa-plans").value.split("\\n").map((s) => s.trim()).filter(Boolean);
              const candidate_plans = lines.map((line, idx) => ({
                id: "plan-" + (idx + 1),
                label: line,
                steps: line.split("->").map((s) => s.trim()).filter(Boolean)
              }));
              const res = await fetch("/api/v1/jepa/plan", {
                method: "POST",
                headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({
                  current_state: document.getElementById("jepa-ctx").value,
                  goal_state: document.getElementById("jepa-cand").value,
                  candidate_plans
                })
              });
              out.textContent = JSON.stringify(await res.json(), null, 2);
              pollJEPAStatus();
            });
            document.getElementById("jepa-mem-btn").addEventListener("click", async () => {
              const out = document.getElementById("jepa-output");
              const res = await fetch("/api/v1/jepa/memory", {
                method: "POST",
                headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({
                  state: document.getElementById("jepa-ctx").value,
                  outcome: document.getElementById("jepa-cand").value,
                  reward: 1.0,
                  tags: ["web-console"]
                })
              });
              out.textContent = JSON.stringify(await res.json(), null, 2);
              pollJEPAStatus();
            });
            document.getElementById("jepa-refresh-btn").addEventListener("click", pollJEPAStatus);
            pollJEPAStatus();

            let currentFeatFilter = "all";
            let cachedFeaturesData = null;

            function renderWorkspaceConfig(cfg) {
              const input = document.getElementById("ws-dir-input");
              const badge = document.getElementById("ws-status-pill");
              if (input && document.activeElement !== input && cfg.workspace_dir) {
                input.value = cfg.workspace_dir;
              }
              if (badge) {
                if (!cfg.exists) {
                  badge.textContent = "Directory not found";
                  badge.style.color = "var(--err)";
                } else {
                  const br = cfg.git_branch ? `branch: ${cfg.git_branch}` : "no git";
                  const spm = cfg.is_swift_package ? "SwiftPM Ready" : "No Package.swift";
                  badge.textContent = `${br} · ${spm}`;
                  badge.style.color = cfg.is_swift_package ? "var(--ok)" : "var(--warn)";
                }
              }
              const cBody = document.getElementById("ws-commits-body");
              if (cBody) {
                const commits = cfg.recent_commits || [];
                cBody.innerHTML = "";
                if (commits.length === 0) {
                  cBody.innerHTML = '<tr><td colspan="4" style="color:var(--muted);">No git commits found in workspace.</td></tr>';
                } else {
                  commits.forEach((c) => {
                    const tr = document.createElement("tr");
                    const td1 = document.createElement("td"); td1.innerHTML = `<code>${c.sha || ""}</code>`;
                    const td2 = document.createElement("td"); td2.style.color = "var(--muted)"; td2.textContent = c.date || "";
                    const td3 = document.createElement("td"); td3.style.color = "var(--muted)"; td3.textContent = c.author || "";
                    const td4 = document.createElement("td"); td4.textContent = c.subject || "";
                    tr.append(td1, td2, td3, td4);
                    cBody.appendChild(tr);
                  });
                }
              }
            }

            function renderFeaturesTable(data) {
              cachedFeaturesData = data;
              const counts = data.counts_by_status || {};
              const builtPill = document.getElementById("feat-built-pill");
              const reqPill = document.getElementById("feat-req-pill");
              if (builtPill) {
                builtPill.textContent = `${counts.committed || 0} built`;
                builtPill.style.color = "var(--ok)";
              }
              if (reqPill) {
                reqPill.textContent = `${(counts.requested || 0) + (counts.in_progress || 0)} queued · ${counts.proposed || 0} to approve`;
                reqPill.style.color = ((counts.requested || 0) + (counts.in_progress || 0)) > 0 ? "var(--accent)" : "var(--muted)";
              }
              const tbody = document.getElementById("feat-tracker-body");
              if (!tbody) return;
              const all = data.features || [];
              const filtered = currentFeatFilter === "all" ? all : all.filter((f) => f.status === currentFeatFilter);
              tbody.innerHTML = "";
              if (filtered.length === 0) {
                tbody.innerHTML = '<tr><td colspan="7" style="color:var(--muted);">No features in this filter yet.</td></tr>';
                return;
              }
              filtered.forEach((f) => {
                const tr = document.createElement("tr");
                const st = String(f.status || "");
                const cls = st === "committed" ? "m-get" : (st === "requested" || st === "in_progress" ? "m-post" : "");
                const col = st === "reverted" ? "color:var(--err);" : (st === "proposed" ? "color:var(--warn);" : "");
                const td1 = document.createElement("td");
                td1.innerHTML = `<span class="method ${cls}" style="${col}">${st.toUpperCase()}</span>`;
                const td2 = document.createElement("td");
                const titleEl = document.createElement("strong");
                titleEl.textContent = f.title || f.id || "";
                td2.appendChild(titleEl);
                if (f.description) {
                  const descEl = document.createElement("div");
                  descEl.className = "sub";
                  descEl.textContent = f.description;
                  td2.appendChild(descEl);
                }
                const td3 = document.createElement("td"); td3.textContent = f.category || "";
                const td4 = document.createElement("td"); td4.innerHTML = f.targetFile ? `<code>${f.targetFile}</code>` : "—";
                const td5 = document.createElement("td"); td5.innerHTML = f.commitSHA ? `<code>${f.commitSHA}</code>` : "—";
                const td6 = document.createElement("td"); td6.style.color = "var(--muted)"; td6.textContent = fmtClock(f.updatedAt || f.createdAt);
                const td7 = document.createElement("td");
                if (st === "reverted" || st === "proposed") {
                  const rBtn = document.createElement("button");
                  rBtn.type = "button"; rBtn.textContent = st === "proposed" ? "✓ Approve" : "↻ Queue"; rBtn.style.padding = "0.2rem 0.5rem"; rBtn.style.marginRight = "0.3rem";
                  rBtn.onclick = async () => {
                    await fetch("/api/v1/autoloop/features/retry", {
                      method: "POST", headers: authHeaders({ "Content-Type": "application/json" }),
                      body: JSON.stringify({ id: f.id })
                    });
                    pollAutoLoopTracker();
                  };
                  td7.appendChild(rBtn);
                }
                if (st === "proposed") {
                  const nBtn = document.createElement("button");
                  nBtn.type = "button"; nBtn.textContent = "🚫 Reject"; nBtn.style.padding = "0.2rem 0.5rem"; nBtn.style.marginRight = "0.3rem";
                  nBtn.onclick = async () => {
                    await fetch("/api/v1/autoloop/features/reject", {
                      method: "POST", headers: authHeaders({ "Content-Type": "application/json" }),
                      body: JSON.stringify({ id: f.id })
                    });
                    pollAutoLoopTracker();
                  };
                  td7.appendChild(nBtn);
                }
                const dBtn = document.createElement("button");
                dBtn.type = "button"; dBtn.textContent = "✕"; dBtn.style.padding = "0.2rem 0.45rem";
                dBtn.onclick = async () => {
                  await fetch("/api/v1/autoloop/features/delete", {
                    method: "POST", headers: authHeaders({ "Content-Type": "application/json" }),
                    body: JSON.stringify({ id: f.id })
                  });
                  pollAutoLoopTracker();
                };
                td7.appendChild(dBtn);
                tr.append(td1, td2, td3, td4, td5, td6, td7);
                tbody.appendChild(tr);
              });
            }

            async function pollAutoLoopTracker() {
              try {
                const [cRes, fRes] = await Promise.all([
                  fetch("/api/v1/autoloop/config", { headers: authHeaders() }),
                  fetch("/api/v1/autoloop/features", { headers: authHeaders() })
                ]);
                if (cRes.ok) renderWorkspaceConfig(await cRes.json());
                if (fRes.ok) renderFeaturesTable(await fRes.json());
              } catch {}
            }

            document.getElementById("ws-save-btn").addEventListener("click", async () => {
              const msg = document.getElementById("ws-save-msg");
              const dir = document.getElementById("ws-dir-input").value.trim();
              if (!dir) return;
              msg.textContent = "Saving workspace directory…";
              const res = await fetch("/api/v1/autoloop/config", {
                method: "POST", headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({ workspace_dir: dir })
              });
              const data = await res.json();
              if (!res.ok) {
                msg.textContent = (data.error && data.error.message) || "Failed to save directory";
                msg.style.color = "var(--err)";
              } else {
                msg.textContent = `Saved: ${data.workspace_dir} (branch: ${data.git_branch || "none"})`;
                msg.style.color = "var(--ok)";
                renderWorkspaceConfig(data);
              }
            });

            document.getElementById("feat-post-btn").addEventListener("click", async () => {
              const msg = document.getElementById("feat-post-msg");
              const title = document.getElementById("feat-title").value.trim();
              const category = document.getElementById("feat-cat").value;
              const target_file = document.getElementById("feat-target").value.trim();
              const description = document.getElementById("feat-desc").value.trim();
              if (!title) { msg.textContent = "Enter a feature title first."; return; }
              msg.textContent = "Saving to zigvee.db…";
              const res = await fetch("/api/v1/autoloop/features", {
                method: "POST", headers: authHeaders({ "Content-Type": "application/json" }),
                body: JSON.stringify({ title, category, target_file, description })
              });
              const data = await res.json();
              if (!res.ok) {
                msg.textContent = (data.error && data.error.message) || "Error posting feature";
                msg.style.color = "var(--err)";
              } else {
                msg.textContent = `Queued (${data.id}) — AutoLoop will pick this up next!`;
                msg.style.color = "var(--ok)";
                document.getElementById("feat-title").value = "";
                document.getElementById("feat-target").value = "";
                document.getElementById("feat-desc").value = "";
                pollAutoLoopTracker();
              }
            });

            document.querySelectorAll(".feat-filter-btn").forEach((btn) => {
              btn.addEventListener("click", () => {
                currentFeatFilter = btn.getAttribute("data-filter") || "all";
                document.querySelectorAll(".feat-filter-btn").forEach((b) => b.classList.remove("primary"));
                btn.classList.add("primary");
                if (cachedFeaturesData) renderFeaturesTable(cachedFeaturesData);
              });
            });
            document.getElementById("feat-refresh-btn").addEventListener("click", pollAutoLoopTracker);
            pollAutoLoopTracker();
            setInterval(pollAutoLoopTracker, 6000);

            document.getElementById("refresh-btn").addEventListener("click", loadStatus);
            const logoutBtn = document.getElementById("logout-btn");
            if (logoutBtn) {
              logoutBtn.addEventListener("click", async () => {
                await fetch("/api/v1/auth/logout", { method: "POST", headers: authHeaders() });
                localStorage.removeItem("zigvee-mcp-key");
                sessionStorage.removeItem("zigvee-mcp-key");
                window.location.href = "/login";
              });
            }
            loadStatus();
          </script>
        </body>
        </html>
        """
    }

    private func buildLiveCoderHTML() -> String {
        let serverTitle = Self.escapeHTML(config.serverName)
        let version = Self.escapeHTML(AppMetadata.version)
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Zigvee Live Autonomous Coder — \(serverTitle)</title>
          <style>
            :root {
              --bg: #070b14;
              --panel: #0f172a;
              --border: rgba(148, 163, 184, 0.22);
              --text: #e2e8f0;
              --muted: #94a3b8;
              --accent: #38bdf8;
              --ok: #34d399;
              --warn: #fbbf24;
            }
            * { box-sizing: border-box; margin: 0; padding: 0; }
            html, body { height: 100%; background: var(--bg); color: var(--text); font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
            .shell { display: flex; flex-direction: column; height: 100vh; padding: 0.75rem 1rem; gap: 0.65rem; }
            .bar { display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: 0.6rem; background: var(--panel); border: 1px solid var(--border); border-radius: 10px; padding: 0.6rem 0.9rem; }
            .left, .right { display: flex; align-items: center; gap: 0.55rem; flex-wrap: wrap; }
            .title { font-weight: 800; font-size: 1rem; letter-spacing: -0.01em; }
            .pill { font-size: 0.75rem; font-weight: 700; padding: 0.2rem 0.6rem; border-radius: 999px; border: 1px solid var(--border); color: var(--accent); background: rgba(56, 189, 248, 0.1); }
            .meta { font-size: 0.82rem; color: var(--muted); }
            .meta code { color: #7dd3fc; background: rgba(15, 23, 42, 0.9); padding: 0.1rem 0.35rem; border-radius: 4px; }
            button, a.btn { background: #1e293b; color: var(--text); border: 1px solid var(--border); border-radius: 8px; padding: 0.4rem 0.75rem; font-size: 0.8rem; font-weight: 600; cursor: pointer; text-decoration: none; }
            button.primary { background: #0284c7; border-color: #38bdf8; color: #fff; }
            button:disabled { opacity: 0.45; cursor: not-allowed; }
            input.keybox { background: #030712; color: var(--text); border: 1px solid var(--border); border-radius: 8px; padding: 0.38rem 0.65rem; font-size: 0.8rem; width: 210px; }
            pre#code { flex: 1; overflow: auto; background: #030712; border: 1px solid var(--border); border-radius: 10px; padding: 1rem 1.15rem; font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; font-size: 0.88rem; line-height: 1.5; color: #e2e8f0; white-space: pre-wrap; word-break: break-word; }
          </style>
        </head>
        <body>
          <div class="shell">
            <div class="bar">
              <div class="left">
                <span class="title">⚡ Zigvee Live Coder</span>
                <span class="pill" id="status-pill">Connecting…</span>
                <span class="pill" id="timer-pill" style="color:var(--ok);border-color:rgba(52,211,153,0.35);background:rgba(52,211,153,0.1);">Active: 0s</span>
                <span class="meta" id="savings-meta">0 local tok · $0.00 saved</span>
              </div>
              <div class="right">
                <span id="auth-wrap" style="display:none;align-items:center;gap:0.4rem;">
                  <input class="keybox" id="coder-key" type="password" placeholder="Bearer API key">
                  <button type="button" class="primary" id="coder-key-btn">Apply</button>
                </span>
                <button type="button" id="pause-btn">⏸ Pause</button>
                <button type="button" class="primary" id="resume-btn">▶ Resume</button>
                <button type="button" id="fs-btn">⛶ Fullscreen</button>
                <a class="btn" href="/">← Dashboard</a>
                \(loginAuthEnabled ? "<button type=\"button\" id=\"coder-logout-btn\">Sign Out</button>" : "")
              </div>
            </div>
            <div class="meta" id="task-meta">Waiting for <code>zigvee --autoloop</code> on \(serverTitle) (v\(version))…</div>
            <pre id="code">Connecting to /api/v1/autoloop/live…</pre>
          </div>
          <script>
            const urlKey = new URLSearchParams(window.location.search).get("key");
            if (urlKey) {
              localStorage.setItem("zigvee-mcp-key", urlKey.trim());
              sessionStorage.setItem("zigvee-mcp-key", urlKey.trim());
              try { history.replaceState(null, "", window.location.pathname); } catch {}
            }
            const coderKeyInput = document.getElementById("coder-key");
            const authWrap = document.getElementById("auth-wrap");
            coderKeyInput.value = localStorage.getItem("zigvee-mcp-key") || sessionStorage.getItem("zigvee-mcp-key") || "";
            function authHeaders() {
              const k = (coderKeyInput.value || localStorage.getItem("zigvee-mcp-key") || sessionStorage.getItem("zigvee-mcp-key") || "").trim();
              return k ? { "Authorization": "Bearer " + k } : {};
            }
            document.getElementById("coder-key-btn").addEventListener("click", () => {
              const v = coderKeyInput.value.trim();
              localStorage.setItem("zigvee-mcp-key", v);
              sessionStorage.setItem("zigvee-mcp-key", v);
              poll();
            });
            coderKeyInput.addEventListener("keydown", (e) => {
              if (e.key === "Enter") document.getElementById("coder-key-btn").click();
            });
            function fmtDur(sec) {
              const s = Math.max(0, Math.floor(Number(sec) || 0));
              const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), r = s % 60;
              if (h > 0) return `${h}h ${String(m).padStart(2, "0")}m ${String(r).padStart(2, "0")}s`;
              if (m > 0) return `${m}m ${String(r).padStart(2, "0")}s`;
              return `${r}s`;
            }
            let activeBase = 0, totalBase = 0, activeCount = 0, fetchedAt = Date.now();
            async function poll() {
              try {
                const [lRes, tRes] = await Promise.all([
                  fetch("/api/v1/autoloop/live", { headers: authHeaders() }),
                  fetch("/api/v1/tasks", { headers: authHeaders() })
                ]);
                if (lRes.status === 401) {
                  authWrap.style.display = "inline-flex";
                  const pill = document.getElementById("status-pill");
                  pill.textContent = "AUTH REQUIRED";
                  pill.style.color = "var(--warn)";
                  document.getElementById("code").textContent = "401 Unauthorized — paste your Bearer API key in the top bar and click Apply.";
                  return;
                }
                if (lRes.ok) {
                  authWrap.style.display = "none";
                  const data = await lRes.json();
                  const st = data.state || {};
                  const s = data.savings || {};
                  const pill = document.getElementById("status-pill");
                  const pauseBtn = document.getElementById("pause-btn");
                  const resumeBtn = document.getElementById("resume-btn");
                  document.getElementById("savings-meta").textContent = `${(s.totalTokens || 0).toLocaleString()} local tok · ~$${Number(s.estimatedUSDSaved || 0).toFixed(2)} saved · ✅ ${st.committed || 0} · ↩️ ${st.reverted || 0}`;
                  if (data.paused) {
                    pill.textContent = "PAUSED";
                    pill.style.color = "var(--warn)";
                    pauseBtn.disabled = true; resumeBtn.disabled = false;
                  } else if (st.running) {
                    pill.textContent = st.forever ? `FOREVER · Cycle ${st.cycle || 1} · #${st.iteration || 0}` : `RUNNING · #${st.iteration || 0}`;
                    pill.style.color = "var(--accent)";
                    pauseBtn.disabled = false; resumeBtn.disabled = true;
                  } else {
                    pill.textContent = "IDLE";
                    pill.style.color = "var(--muted)";
                    pauseBtn.disabled = false; resumeBtn.disabled = false;
                  }
                  if (st.taskTitle) {
                    document.getElementById("task-meta").innerHTML = `<strong>${st.mode || "AutoLoop"}</strong> · <code>${st.targetFile || ""}</code> · ${st.taskTitle} — <em>${st.stage || ""}</em>`;
                  }
                  const pre = document.getElementById("code");
                  if (typeof data.stream === "string" && data.stream.length > 0) {
                    const atBottom = (pre.scrollHeight - pre.scrollTop - pre.clientHeight) < 80;
                    if (pre.textContent !== data.stream) {
                      pre.textContent = data.stream;
                      if (atBottom) pre.scrollTop = pre.scrollHeight;
                    }
                  }
                }
                if (tRes.ok) {
                  const t = await tRes.json();
                  activeBase = Number(t.active_elapsed_seconds) || 0;
                  totalBase = Number(t.total_elapsed_seconds) || 0;
                  activeCount = (t.active || []).length;
                  fetchedAt = Date.now();
                }
              } catch {}
            }
            function tickTimer() {
              const drift = Math.max(0, Math.floor((Date.now() - fetchedAt) / 1000));
              const act = activeBase + activeCount * drift;
              const tot = totalBase + activeCount * drift;
              document.getElementById("timer-pill").textContent = activeCount > 0
                ? `Active: ${fmtDur(act)} · Total: ${fmtDur(tot)}`
                : `Total Tracked: ${fmtDur(tot)}`;
            }
            document.getElementById("pause-btn").addEventListener("click", async () => {
              await fetch("/api/v1/autoloop/pause", { method: "POST", headers: authHeaders() });
              poll();
            });
            document.getElementById("resume-btn").addEventListener("click", async () => {
              await fetch("/api/v1/autoloop/resume", { method: "POST", headers: authHeaders() });
              poll();
            });
            document.getElementById("fs-btn").addEventListener("click", () => {
              if (!document.fullscreenElement) {
                document.documentElement.requestFullscreen?.();
              } else {
                document.exitFullscreen?.();
              }
            });
            const coderLogoutBtn = document.getElementById("coder-logout-btn");
            if (coderLogoutBtn) {
              coderLogoutBtn.addEventListener("click", async () => {
                await fetch("/api/v1/auth/logout", { method: "POST", headers: authHeaders() });
                window.location.href = "/login";
              });
            }
            poll();
            setInterval(poll, 1000);
            setInterval(tickTimer, 1000);
          </script>
        </body>
        </html>
        """
    }

    // MARK: - AutoLoop Workspace Config, Feature Requests & Build Tracker Handlers

    private func inspectGitWorkspace(at dirURL: URL) -> (exists: Bool, isGit: Bool, isSwift: Bool, branch: String, commits: [[String: Any]]) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) && isDir.boolValue
        guard exists else { return (false, false, false, "", []) }
        let isGit = fm.fileExists(atPath: dirURL.appendingPathComponent(".git").path)
        let isSwift = fm.fileExists(atPath: dirURL.appendingPathComponent("Package.swift").path)
        guard isGit else { return (true, false, isSwift, "", []) }

        #if os(Windows)
        return (true, true, isSwift, "", [])
        #else
        func gitOut(_ args: [String]) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git"] + args
            p.currentDirectoryURL = dirURL
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return p.terminationStatus == 0 ? (String(data: data, encoding: .utf8) ?? "") : ""
            } catch {
                return ""
            }
        }
        let branch = gitOut(["rev-parse", "--abbrev-ref", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLog = gitOut(["log", "-n", "15", "--format=%h|%an|%cs|%s"])
        var commits: [[String: Any]] = []
        for line in rawLog.components(separatedBy: .newlines) {
            let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4, !parts[0].isEmpty else { continue }
            commits.append([
                "sha": parts[0],
                "author": parts[1],
                "date": parts[2],
                "subject": parts[3]
            ])
        }
        return (true, true, isSwift, branch, commits)
        #endif
    }

    private func buildAutoLoopConfigPayload() -> [String: Any] {
        let configured = AutoLoop.configuredWorkspaceDirectory(database: database)
        let defaultDir = expandPath("~/Code/zigvee").standardizedFileURL.path
        let activePath = configured ?? (FileManager.default.fileExists(atPath: defaultDir) ? defaultDir : FileManager.default.currentDirectoryPath)
        let info = inspectGitWorkspace(at: URL(fileURLWithPath: activePath))
        var stateObj: [String: Any] = [:]
        if let rawState = database?.getKV(namespace: "autoloop", key: "live_state"),
           let d = rawState.data(using: .utf8),
           let parsed = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
            stateObj = parsed
        }
        return [
            "ok": true,
            "workspace_dir": activePath,
            "configured_in_db": configured != nil,
            "exists": info.exists,
            "is_git_repo": info.isGit,
            "is_swift_package": info.isSwift,
            "git_branch": info.branch,
            "recent_commits": info.commits,
            "state": stateObj
        ]
    }

    private func handleAutoLoopConfigGet(fd: Int32) {
        sendJSON(fd: fd, object: buildAutoLoopConfigPayload())
    }

    private func handleAutoLoopConfigPost(fd: Int32, body: Data) {
        guard let db = database else {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["error": ["message": "Database unavailable."]])
            return
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let rawDir = (obj["workspace_dir"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawDir.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Field 'workspace_dir' is required."]])
            return
        }
        let expanded = expandPath(rawDir).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded.path, isDirectory: &isDir), isDir.boolValue else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "ok": false,
                "error": ["message": "Directory does not exist on host: \(expanded.path)"]
            ])
            return
        }
        do {
            try AutoLoop.saveWorkspaceDirectory(expanded.path, database: db)
            sendJSON(fd: fd, object: buildAutoLoopConfigPayload())
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["error": ["message": error.localizedDescription]])
        }
    }

    private func handleAutoLoopFeaturesGet(fd: Int32) {
        let features = database?.listAutoLoopFeatures(limit: 150) ?? []
        let counts = database?.autoLoopFeatureStatusCounts() ?? [:]
        let savings = database?.localTokenSavingsSummary() ?? (requests: 0, promptTokens: 0, completionTokens: 0, totalTokens: 0, estimatedUSDSaved: 0.0)
        let cfg = buildAutoLoopConfigPayload()
        sendJSON(fd: fd, object: [
            "ok": true,
            "count": features.count,
            "counts_by_status": counts,
            "features": features,
            "recent_commits": cfg["recent_commits"] ?? [],
            "workspace_dir": cfg["workspace_dir"] ?? "",
            "git_branch": cfg["git_branch"] ?? "",
            "savings": [
                "requests": savings.requests,
                "totalTokens": savings.totalTokens,
                "estimatedUSDSaved": Double(String(format: "%.4f", savings.estimatedUSDSaved)) ?? savings.estimatedUSDSaved
            ]
        ])
    }

    private func handleAutoLoopFeaturesPost(fd: Int32, body: Data) {
        guard let db = database else {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["error": ["message": "Database unavailable."]])
            return
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Invalid JSON body."]])
            return
        }
        let title = ((obj["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Field 'title' is required."]])
            return
        }
        let rawCat = ((obj["category"] as? String) ?? "feature").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let category = ["feature", "bugfix", "polish", "test", "docs"].contains(rawCat) ? rawCat : "feature"
        let targetFile = ((obj["target_file"] as? String) ?? (obj["targetFile"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let description = ((obj["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rationale = ((obj["rationale"] as? String) ?? "User-requested via MCP Web Console").trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "req-\(UUID().uuidString.prefix(8).lowercased())"
        do {
            try db.upsertAutoLoopFeature(
                id: id,
                title: title,
                category: category,
                status: "requested",
                commitSHA: "",
                targetFile: targetFile,
                description: description,
                rationale: rationale
            )
            sendJSON(fd: fd, status: 201, statusText: "Created", object: [
                "ok": true,
                "id": id,
                "title": title,
                "category": category,
                "status": "requested",
                "targetFile": targetFile,
                "description": description
            ])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["error": ["message": error.localizedDescription]])
        }
    }

    private func handleAutoLoopFeatureRetry(fd: Int32, body: Data) {
        guard let db = database,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Field 'id' is required."]])
            return
        }
        do {
            try db.updateAutoLoopFeatureStatus(id: id, status: "requested", commitSHA: "", rationale: "Re-queued by user for AutoLoop")
            sendJSON(fd: fd, object: ["ok": true, "id": id, "status": "requested"])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["error": ["message": error.localizedDescription]])
        }
    }

    /// Keeps the rejected idea on record so AutoLoop does not suggest it again.
    private func handleAutoLoopFeatureReject(fd: Int32, body: Data) {
        guard let db = database,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Field 'id' is required."]])
            return
        }
        guard db.listAutoLoopFeatures(limit: 1000, status: "proposed").contains(where: { ($0["id"] as? String) == id }) else {
            sendJSON(fd: fd, status: 409, statusText: "Conflict", object: ["error": ["message": "Only ideas waiting for approval can be rejected."]])
            return
        }
        do {
            try db.updateAutoLoopFeatureStatus(id: id, status: "rejected", rationale: "Rejected by user")
            sendJSON(fd: fd, object: ["ok": true, "id": id, "status": "rejected"])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["error": ["message": error.localizedDescription]])
        }
    }

    private func handleAutoLoopFeatureDelete(fd: Int32, body: Data) {
        guard let db = database,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: ["error": ["message": "Field 'id' is required."]])
            return
        }
        do {
            try db.deleteAutoLoopFeature(id: id)
            sendJSON(fd: fd, object: ["ok": true, "id": id, "deleted": true])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: ["error": ["message": error.localizedDescription]])
        }
    }

    // MARK: - Web Login Page & Session Auth Handlers

    private func handleAuthLogin(fd: Int32, body: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "ok": false,
                "error": ["message": "Invalid JSON body."]
            ])
            return
        }
        let username = ((obj["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = (obj["password"] as? String) ?? ""
        guard !username.isEmpty, !password.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", object: [
                "ok": false,
                "error": ["message": "Username and password are required."]
            ])
            return
        }
        guard let db = database, let verifiedUser = db.verifyMCPUser(username: username, password: password) else {
            sendJSON(fd: fd, status: 401, statusText: "Unauthorized", object: [
                "ok": false,
                "error": ["message": "Invalid username or password."]
            ])
            return
        }
        do {
            let token = try db.createMCPSession(username: verifiedUser)
            let cookie = "Set-Cookie: zigvee_mcp_session=\(token); Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000"
            sendJSON(fd: fd, object: [
                "ok": true,
                "username": verifiedUser,
                "token": token
            ], extraHeaders: [cookie])
        } catch {
            sendJSON(fd: fd, status: 500, statusText: "Internal Server Error", object: [
                "ok": false,
                "error": ["message": error.localizedDescription]
            ])
        }
    }

    private func handleAuthLogout(fd: Int32, req: HTTPRequest) {
        if let cookieTok = extractSessionCookie(req) {
            database?.deleteMCPSession(token: cookieTok)
        }
        let auth = req.headers["authorization"] ?? ""
        if auth.hasPrefix("Bearer ") {
            let tok = String(auth.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            database?.deleteMCPSession(token: tok)
        }
        let clearCookie = "Set-Cookie: zigvee_mcp_session=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0"
        sendJSON(fd: fd, object: ["ok": true], extraHeaders: [clearCookie])
    }

    private func buildLoginPageHTML() -> String {
        let serverTitle = Self.escapeHTML(config.serverName)
        let version = Self.escapeHTML(AppMetadata.version)
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Sign In — Zigvee MCP Server (\(serverTitle))</title>
          <style>
            :root {
              --bg: #070b14;
              --card: rgba(15, 23, 42, 0.94);
              --card-2: #0b1222;
              --border: rgba(148, 163, 184, 0.22);
              --border-hi: rgba(56, 189, 248, 0.55);
              --text: #f1f5f9;
              --muted: #94a3b8;
              --accent: #38bdf8;
              --err: #f87171;
            }
            * { box-sizing: border-box; margin: 0; padding: 0; }
            html, body {
              height: 100%;
              background: var(--bg);
              background-image: radial-gradient(820px 420px at 50% -60px, rgba(56,189,248,.22), rgba(129,140,248,.10) 55%, transparent 80%);
              color: var(--text);
              font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
              display: grid;
              place-items: center;
              padding: 1.25rem;
            }
            .box {
              width: 100%;
              max-width: 400px;
              background: var(--card);
              border: 1px solid var(--border);
              border-radius: 18px;
              padding: 2rem 1.75rem;
              box-shadow: 0 24px 60px rgba(0, 0, 0, 0.45);
            }
            .brand { display: flex; align-items: center; gap: 0.75rem; margin-bottom: 1.35rem; }
            .logo {
              width: 44px; height: 44px; border-radius: 12px; display: grid; place-items: center;
              background: linear-gradient(135deg, #0ea5e9, #4f46e5); color: #fff; font-weight: 800; font-size: 1.25rem;
            }
            h1 { font-size: 1.25rem; letter-spacing: -0.02em; }
            .sub { color: var(--muted); font-size: 0.84rem; margin-top: 0.1rem; }
            label { display: block; font-size: 0.8rem; font-weight: 700; color: var(--muted); margin: 0.9rem 0 0.3rem; }
            input {
              width: 100%; padding: 0.68rem 0.85rem; border-radius: 10px; border: 1px solid var(--border);
              background: var(--card-2); color: var(--text); font: inherit; font-size: 0.95rem;
            }
            input:focus { outline: none; border-color: var(--border-hi); }
            button {
              width: 100%; margin-top: 1.25rem; padding: 0.72rem 1rem; border-radius: 10px; border: none;
              background: linear-gradient(135deg, #0ea5e9, #4f46e5); color: #fff; font-weight: 700; font-size: 0.95rem; cursor: pointer;
            }
            button:disabled { opacity: 0.6; cursor: wait; }
            .err {
              margin-top: 0.9rem; padding: 0.6rem 0.75rem; border-radius: 9px;
              background: rgba(248, 113, 113, 0.14); border: 1px solid rgba(248, 113, 113, 0.35);
              color: var(--err); font-size: 0.84rem; display: none;
            }
            .foot { margin-top: 1.25rem; text-align: center; color: var(--muted); font-size: 0.78rem; }
          </style>
        </head>
        <body>
          <form class="box" id="login-form">
            <div class="brand">
              <div class="logo">Z</div>
              <div>
                <h1>Zigvee MCP Server</h1>
                <div class="sub">\(serverTitle) v\(version) · Sign in to continue</div>
              </div>
            </div>
            <label for="username">Username</label>
            <input id="username" name="username" autocomplete="username" autofocus required placeholder="Username">
            <label for="password">Password</label>
            <input id="password" name="password" type="password" autocomplete="current-password" required placeholder="Password">
            <div class="err" id="err-box"></div>
            <button type="submit" id="submit-btn">Sign In</button>
            <div class="foot">Protected by PBKDF2-HMAC-SHA256 &amp; HttpOnly session cookies</div>
          </form>
          <script>
            const form = document.getElementById("login-form");
            const errBox = document.getElementById("err-box");
            const submitBtn = document.getElementById("submit-btn");
            form.addEventListener("submit", async (e) => {
              e.preventDefault();
              errBox.style.display = "none";
              submitBtn.disabled = true;
              submitBtn.textContent = "Signing in…";
              try {
                const res = await fetch("/api/v1/auth/login", {
                  method: "POST",
                  headers: { "Content-Type": "application/json" },
                  body: JSON.stringify({
                    username: document.getElementById("username").value.trim(),
                    password: document.getElementById("password").value
                  })
                });
                const data = await res.json();
                if (!res.ok || !data.ok) {
                  errBox.textContent = (data.error && data.error.message) || "Invalid username or password.";
                  errBox.style.display = "block";
                  submitBtn.disabled = false;
                  submitBtn.textContent = "Sign In";
                  return;
                }
                const nextRaw = new URLSearchParams(window.location.search).get("next") || "/";
                const safeNext = (nextRaw.startsWith("/") && !nextRaw.startsWith("//")) ? nextRaw : "/";
                window.location.href = safeNext;
              } catch (err) {
                errBox.textContent = "Connection error: " + String(err);
                errBox.style.display = "block";
                submitBtn.disabled = false;
                submitBtn.textContent = "Sign In";
              }
            });
          </script>
        </body>
        </html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
