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

        if req.method == "GET" && (req.path == "/health" || req.path == "/") {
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

        case ("POST", "/mcp"), ("POST", "/mcp/"):
            await handleMCPJSONRPC(fd: fd, body: req.body)

        case ("POST", "/v1/chat/completions"):
            await handleChatCompletions(fd: fd, body: req.body)

        case ("POST", "/v1/images/generations"):
            await handleImageGenerations(fd: fd, body: req.body)

        default:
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
}
