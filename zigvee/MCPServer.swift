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
    var serverName: String = "zigvee-mcp"
    var upstreamBaseURL: URL? = nil
    var imageModelPath: URL? = nil
    var imageModelsDir: URL? = nil
}

/// Serializes on-host image diffusion runs so concurrent requests don't exhaust memory.
private actor MCPImageGenerationGate {
    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try await work()
    }
}

/// 100% Swift cross-platform (macOS + Linux) Streamable-HTTP MCP (JSON-RPC 2.0) + OpenAI-compatible SSE server.
final class BuiltInMCPServer: @unchecked Sendable {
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
        let maxBody = 16 * 1024 * 1024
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

    private func sendJSON(fd: Int32, status: Int = 200, statusText: String = "OK", object: Any) {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        let header = """
        HTTP/1.1 \(status) \(statusText)\r
        Content-Type: application/json; charset=utf-8\r
        Content-Length: \(body.count)\r
        Access-Control-Allow-Origin: *\r
        Access-Control-Allow-Headers: Content-Type, Authorization\r
        Access-Control-Allow-Methods: GET, POST, OPTIONS\r
        Connection: close\r
        \r\n
        """
        var packet = Data(header.utf8)
        packet.append(body)
        sendAll(fd: fd, data: packet)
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

    private func isAuthorized(_ req: HTTPRequest) -> Bool {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return true }
        let auth = req.headers["authorization"] ?? ""
        return auth == "Bearer \(key)"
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
            let models = await availableModelNames()
            let imgModels = availableImageModelURLs()
            let imgReady = (findSDCLIBinary() != nil) && !imgModels.isEmpty
            sendJSON(fd: fd, object: [
                "status": "ok",
                "server": config.serverName,
                "version": AppMetadata.version,
                "models": models,
                "image_generation": [
                    "available": imgReady,
                    "models": imgModels.map(\.lastPathComponent)
                ]
            ])
            return
        }

        if req.method == "GET" && (req.path == "/" || req.path == "/ui" || req.path == "/docs") {
            let accept = (req.headers["accept"] ?? "").lowercased()
            let wantsJSONOnly = req.path == "/" && accept.contains("application/json") && !accept.contains("text/html")
            if wantsJSONOnly {
                let models = await availableModelNames()
                let imgModels = availableImageModelURLs()
                let imgReady = (findSDCLIBinary() != nil) && !imgModels.isEmpty
                sendJSON(fd: fd, object: [
                    "status": "ok",
                    "server": config.serverName,
                    "version": AppMetadata.version,
                    "models": models,
                    "image_generation": [
                        "available": imgReady,
                        "models": imgModels.map(\.lastPathComponent)
                    ]
                ])
            } else {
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

        switch (req.method, req.path) {
        case ("GET", "/v1/models"):
            let models = await availableModelNames()
            let list: [[String: Any]] = models.map {
                ["id": $0, "object": "model", "owned_by": "zigvee"]
            }
            sendJSON(fd: fd, object: ["object": "list", "data": list])

        case ("GET", "/api/v1/status"):
            await handleAPIStatus(fd: fd)

        case ("GET", "/api/v1/models"):
            let models = await availableModelNames()
            let imgModels = availableImageModelURLs()
            let imgReady = (findSDCLIBinary() != nil) && !imgModels.isEmpty
            sendJSON(fd: fd, object: [
                "chat_models": models,
                "image_models": imgModels.map(\.lastPathComponent),
                "image_generation_available": imgReady
            ])

        case ("GET", "/api/v1/tools"):
            sendJSON(fd: fd, object: [
                "count": Self.builtInToolSpecs.count,
                "tools": Self.builtInToolSpecs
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
            await handleMCPJSONRPC(fd: fd, body: req.body)

        case ("POST", "/v1/chat/completions"):
            await handleChatCompletions(fd: fd, body: req.body)

        case ("POST", "/v1/images/generations"):
            await handleImageGenerations(fd: fd, body: req.body)

        default:
            if req.method == "POST" && req.path.hasPrefix("/api/v1/tools/") {
                let rawName = String(req.path.dropFirst("/api/v1/tools/".count))
                let toolName = rawName.removingPercentEncoding ?? rawName
                await handleAPIToolInvoke(fd: fd, toolName: toolName, body: req.body)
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

    private static var builtInToolSpecs: [[String: Any]] {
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
            ]
        ]
    }

    private func handleMCPJSONRPC(fd: Int32, body: Data) async {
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
            sendJSON(fd: fd, object: [
                "jsonrpc": "2.0",
                "id": idVal,
                "result": [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [
                        "tools": [:],
                        "sampling": [:],
                        "image_generation": ["available": imgReady]
                    ],
                    "serverInfo": [
                        "name": config.serverName,
                        "version": AppMetadata.version
                    ],
                    "models": models,
                    "imageModels": imgModels.map(\.lastPathComponent)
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
                "result": ["tools": Self.builtInToolSpecs]
            ])

        case "tools/call":
            let toolName = (params["name"] as? String) ?? ""
            let args = (params["arguments"] as? [String: Any]) ?? [:]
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
            do {
                let (text, modelUsed, usage) = try await callUpstreamNonStreaming(
                    baseURL: upstream,
                    requestedModel: requestedModel,
                    messages: messages,
                    temperature: temperature,
                    maxTokens: maxTokens
                )
                let completionID = "chatcmpl-\(UUID().uuidString.prefix(12))"
                let created = Int(Date().timeIntervalSince1970)
                if stream {
                    guard beginSSE(fd: fd) else { return }
                    _ = sendSSEJSON(fd: fd, object: [
                        "id": completionID,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": modelUsed,
                        "choices": [[
                            "index": 0,
                            "delta": ["content": text],
                            "finish_reason": NSNull()
                        ]]
                    ])
                    _ = sendSSEJSON(fd: fd, object: [
                        "id": completionID,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": modelUsed,
                        "choices": [[
                            "index": 0,
                            "delta": [:],
                            "finish_reason": "stop"
                        ]],
                        "usage": usage
                    ])
                    _ = sendAll(fd: fd, data: Data("data: [DONE]\n\n".utf8))
                } else {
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
                }
            } catch {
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
        guard let raw = size?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              raw.contains("x") else { return nil }
        let parts = raw.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
        return (clampDiffusionDim(w), clampDiffusionDim(h))
    }

    private func generateImageOnHost(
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

        return try await imageGenGate.run {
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
        req.timeoutInterval = 180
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
                "image_generation_available": imgReady
            ],
            "models": models,
            "image_models": imgModels.map(\.lastPathComponent),
            "tools": Self.builtInToolSpecs.compactMap { $0["name"] as? String },
            "endpoints": [
                "landing_page": "/",
                "health": "/health",
                "openapi": "/api/v1/openapi.json",
                "status": "/api/v1/status",
                "models": "/api/v1/models",
                "tools": "/api/v1/tools",
                "invoke_tool": "/api/v1/tools/{name}",
                "memory": "/api/v1/memory",
                "mcp_jsonrpc": "/mcp",
                "openai_models": "/v1/models",
                "openai_chat": "/v1/chat/completions",
                "openai_images": "/v1/images/generations"
            ]
        ])
    }

    private func handleAPIToolInvoke(fd: Int32, toolName: String, body: Data) async {
        let validNames = Set(Self.builtInToolSpecs.compactMap { $0["name"] as? String })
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
                "/api/v1/models": ["get": ["summary": "List available chat and image generation models"]],
                "/api/v1/tools": ["get": ["summary": "List MCP tools and JSON schemas"]],
                "/api/v1/tools/{name}": ["post": ["summary": "Invoke a built-in MCP tool via plain JSON REST"]],
                "/api/v1/memory": [
                    "get": ["summary": "List Markdown memory files on the MCP host"],
                    "post": ["summary": "Append a Markdown entry to MEMORY.md or a topic file"]
                ],
                "/api/v1/memory/{topic}": ["get": ["summary": "Read MEMORY.md (topic=default) or a named topic file"]],
                "/api/v1/openapi.json": ["get": ["summary": "OpenAPI 3.0 machine-readable schema"]],
                "/mcp": ["post": ["summary": "MCP JSON-RPC 2.0 endpoint (initialize, tools/list, tools/call, sampling/createMessage)"]],
                "/v1/models": ["get": ["summary": "OpenAI-compatible models list"]],
                "/v1/chat/completions": ["post": ["summary": "OpenAI-compatible chat completions (streaming SSE and non-streaming)"]],
                "/v1/images/generations": ["post": ["summary": "OpenAI-compatible image generation (base64 PNG)"]]
            ]
        ]
    }

    // MARK: - Built-in Landing Page & Interactive API Console

    private func renderLandingPageHTML() -> String {
        let serverTitle = Self.escapeHTML(config.serverName)
        let version = Self.escapeHTML(AppMetadata.version)
        let authBadge = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Open LAN (No Key)"
            : "Bearer Token Auth"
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
                <h2>Image Generation</h2>
                <div class="tag-list" id="image-models"><span class="sub">Loading…</span></div>
              </div>
              <div class="card">
                <h2>MCP Tools</h2>
                <div class="tag-list" id="tool-tags"><span class="sub">Loading…</span></div>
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
            keyInput.value = sessionStorage.getItem("zigvee-mcp-key") || "";
            function authHeaders(extra = {}) {
              const h = Object.assign({}, extra);
              const k = keyInput.value.trim();
              if (k) h["Authorization"] = "Bearer " + k;
              return h;
            }
            document.getElementById("save-key-btn").addEventListener("click", () => {
              sessionStorage.setItem("zigvee-mcp-key", keyInput.value.trim());
              loadStatus();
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
              ["GET", "/api/v1/models", "List chat models and local image generation models", `curl -s ${origin}/api/v1/models`],
              ["GET", "/api/v1/tools", "List MCP tools with JSON input schemas", `curl -s ${origin}/api/v1/tools`],
              ["POST", "/api/v1/tools/{name}", "Invoke any built-in MCP tool via plain JSON REST", `curl -s -X POST ${origin}/api/v1/tools/system_info -H "Content-Type: application/json" -d '{}'`],
              ["GET", "/api/v1/memory", "List saved Markdown (.md) memory files on the MCP host", `curl -s ${origin}/api/v1/memory`],
              ["GET", "/api/v1/memory/{topic}", "Read MEMORY.md (topic=default) or a named topic file", `curl -s ${origin}/api/v1/memory/default`],
              ["POST", "/api/v1/memory", "Append a Markdown entry to MEMORY.md or a topic", `curl -s -X POST ${origin}/api/v1/memory -H "Content-Type: application/json" -d '{"entry":"Hello from API"}'`],
              ["GET", "/api/v1/openapi.json", "OpenAPI 3.0 machine-readable schema", `curl -s ${origin}/api/v1/openapi.json`],
              ["POST", "/mcp", "Streamable-HTTP MCP JSON-RPC 2.0 (initialize, tools/list, tools/call)", `curl -s -X POST ${origin}/mcp -H "Content-Type: application/json" -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'`],
              ["GET", "/v1/models", "OpenAI-compatible model catalog", `curl -s ${origin}/v1/models`],
              ["POST", "/v1/chat/completions", "OpenAI-compatible chat completions (streaming SSE & JSON)", `curl -s -X POST ${origin}/v1/chat/completions -H "Content-Type: application/json" -d '{"model":"default","messages":[{"role":"user","content":"Hello"}],"stream":false}'`],
              ["POST", "/v1/images/generations", "OpenAI-compatible image generation (returns base64 PNG)", `curl -s -X POST ${origin}/v1/images/generations -H "Content-Type: application/json" -d '{"prompt":"a calm alpine lake at sunrise","size":"512x512"}'`]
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
                renderTags("image-models", imgInfo.available ? (imgInfo.models || []) : [], "Not configured");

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
              } catch (err) {
                document.getElementById("health-label").textContent = "Error";
                document.getElementById("host-meta").textContent = String(err);
              }
            }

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

            document.getElementById("refresh-btn").addEventListener("click", loadStatus);
            loadStatus();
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
