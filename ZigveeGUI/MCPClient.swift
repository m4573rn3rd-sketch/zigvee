import Foundation

struct MCPServerConfig: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String
    var url: String
    var apiKey: String = ""
    var modelName: String = ""
    var isEnabled: Bool = true
}

struct MCPToolDescriptor: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let description: String
    let inputSchemaJSON: String
}

struct MCPServerStatus: Equatable {
    var isOnline: Bool = false
    var serverInfo: String = ""
    var discoveredModels: [String] = []
    var discoveredTools: [MCPToolDescriptor] = []
    var supportsImageGeneration: Bool = false
    var discoveredImageModels: [String] = []
    var errorMessage: String? = nil
    var checkedAt: Date = Date()
}

private struct MCPConfigDisk: Codable {
    var servers: [MCPServerConfig] = []
}

/// Persists configured External MCP servers privately (`0600`) in `~/Library/Application Support/Zigvee/mcp_servers.json`.
@MainActor
final class MCPSettingsStore: ObservableObject {
    @Published var servers: [MCPServerConfig] = []
    @Published var statuses: [UUID: MCPServerStatus] = [:]
    @Published var testingServerID: UUID? = nil

    let storageURL: URL
    let databaseURL: URL
    private let database: ZigveeDatabase?

    nonisolated static var defaultStorageURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("LocalAI/mcp_servers.json")
    }

    init(storageURL: URL = MCPSettingsStore.defaultStorageURL, databaseURL: URL? = nil) {
        let std = storageURL.standardizedFileURL
        self.storageURL = std
        let resolvedDB: URL
        if let databaseURL {
            resolvedDB = databaseURL.standardizedFileURL
        } else if std == Self.defaultStorageURL.standardizedFileURL {
            resolvedDB = ZigveeDatabase.defaultDatabaseURL
        } else {
            resolvedDB = std.deletingLastPathComponent().appendingPathComponent("zigvee.db")
        }
        self.databaseURL = resolvedDB
        self.database = try? ZigveeDatabase.shared(at: resolvedDB)
        load()
    }

    func server(for id: UUID) -> MCPServerConfig? {
        servers.first(where: { $0.id == id })
    }

    func addServer(name: String, url: String, apiKey: String = "", modelName: String = "") -> MCPServerConfig {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let cfg = MCPServerConfig(
            name: cleanName.isEmpty ? "MCP Server" : cleanName,
            url: cleanURL,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            modelName: modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        servers.append(cfg)
        save()
        return cfg
    }

    func updateServer(_ updated: MCPServerConfig) {
        if let idx = servers.firstIndex(where: { $0.id == updated.id }) {
            servers[idx] = updated
            save()
        }
    }

    func setModelName(_ model: String, for serverID: UUID) {
        guard let idx = servers.firstIndex(where: { $0.id == serverID }) else { return }
        servers[idx].modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
        save()
    }

    func deleteServer(id: UUID) {
        servers.removeAll { $0.id == id }
        statuses.removeValue(forKey: id)
        save()
    }

    func testConnection(for serverID: UUID) async -> MCPServerStatus {
        guard let cfg = server(for: serverID) else {
            return MCPServerStatus(isOnline: false, errorMessage: "Server not found.")
        }
        testingServerID = serverID
        let status = await MCPClient.inspectServer(cfg)
        statuses[serverID] = status
        if status.isOnline,
           cfg.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let firstModel = status.discoveredModels.first {
            setModelName(firstModel, for: serverID)
        }
        if testingServerID == serverID {
            testingServerID = nil
        }
        return status
    }

    func save() {
        if let db = database {
            let dicts: [[String: Any]] = servers.map { s in
                [
                    "id": s.id.uuidString,
                    "name": s.name,
                    "url": s.url,
                    "apiKey": s.apiKey,
                    "modelName": s.modelName,
                    "isEnabled": s.isEnabled
                ]
            }
            try? db.replaceMCPServers(dicts)
            try? db.setKV(namespace: "macos", key: "mcp_servers_initialized", json: "true")
            return
        }
        let disk = MCPConfigDisk(servers: servers)
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(disk)
            try data.write(to: storageURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        } catch {
            // Non-fatal persistence failure
        }
    }

    private func load() {
        if let db = database {
            let rows = db.listMCPServers()
            if !rows.isEmpty || db.getKV(namespace: "macos", key: "mcp_servers_initialized") == "true" {
                servers = rows.compactMap { row in
                    guard let idStr = row["id"] as? String,
                          let uuid = UUID(uuidString: idStr),
                          let name = row["name"] as? String,
                          let url = row["url"] as? String else { return nil }
                    return MCPServerConfig(
                        id: uuid,
                        name: name,
                        url: url,
                        apiKey: (row["apiKey"] as? String) ?? "",
                        modelName: (row["modelName"] as? String) ?? "",
                        isEnabled: (row["isEnabled"] as? Bool) ?? true
                    )
                }
                return
            }
        }
        // One-time migration from legacy mcp_servers.json
        guard let data = try? Data(contentsOf: storageURL),
              let disk = try? JSONDecoder().decode(MCPConfigDisk.self, from: data) else {
            return
        }
        servers = disk.servers
        save()
    }
}

/// Native Swift Streamable-HTTP MCP (Model Context Protocol, JSON-RPC 2.0) client + streaming chat client.
enum MCPClient {
    /// Dedicated URLSession for long-running remote MCP inference & CPU image diffusion (15-minute idle/resource timeout
    /// instead of `URLSession.shared`'s 60-second request idle timeout).
    static let longRunningSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 900
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg)
    }()

    static func normalizeEndpoints(from rawURL: String) -> (mcpURL: URL, baseURL: URL)? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        let path = url.path
        if path.hasSuffix("/mcp") || path.hasSuffix("/mcp/") {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.path = path.replacingOccurrences(of: "/mcp/", with: "").replacingOccurrences(of: "/mcp", with: "")
            let base = comps?.url ?? url.deletingLastPathComponent()
            return (url, base)
        } else {
            let mcp = url.appendingPathComponent("mcp")
            return (mcp, url)
        }
    }

    static func isLocalNetworkHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        if h == "localhost" || h == "127.0.0.1" || h == "::1" || h.hasSuffix(".local") {
            return true
        }
        if h.hasPrefix("192.168.") || h.hasPrefix("10.") {
            return true
        }
        if h.hasPrefix("172.") {
            let parts = h.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }

    static func friendlyNetworkError(_ error: Error, url: URL) -> Error {
        let nsErr = error as NSError
        let desc = "\(nsErr) \(nsErr.userInfo)"
        let isLocalDenied =
            desc.contains("Local network prohibited")
            || (nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorNotConnectedToInternet && isLocalNetworkHost(url.host))
        if isLocalDenied {
            let host = url.host ?? url.absoluteString
            return NSError(
                domain: "MCPClient",
                code: NSURLErrorNotConnectedToInternet,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "macOS blocked Local Network access to \(host). Open System Settings → Privacy & Security → Local Network, enable \"Local AI\", and try again."
                ]
            )
        }
        return error
    }

    static func buildJSONRPCRequest(id: Int, method: String, params: [String: Any] = [:]) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
    }

    /// Runs MCP `initialize`, `tools/list`, and `/v1/models` discovery against an external MCP server.
    static func inspectServer(_ server: MCPServerConfig) async -> MCPServerStatus {
        guard let endpoints = normalizeEndpoints(from: server.url) else {
            return MCPServerStatus(isOnline: false, errorMessage: "Invalid MCP URL. Use http://host:port/mcp or https://...")
        }

        var serverInfo = server.name
        var discoveredModels: [String] = []
        var discoveredTools: [MCPToolDescriptor] = []
        var supportsImageGeneration = false
        var discoveredImageModels: [String] = []

        do {
            // 1. Standard MCP JSON-RPC 2.0 `initialize` handshake
            let initPayload = buildJSONRPCRequest(
                id: 1,
                method: "initialize",
                params: [
                    "protocolVersion": "2024-11-05",
                    "capabilities": ["sampling": [:]],
                    "clientInfo": ["name": "LocalAI", "version": AppMetadata.version]
                ]
            )
            let initResult = try await sendJSONRPC(url: endpoints.mcpURL, apiKey: server.apiKey, payload: initPayload)
            if let info = initResult["serverInfo"] as? [String: Any] {
                let sName = (info["name"] as? String) ?? server.name
                let sVer = (info["version"] as? String) ?? ""
                serverInfo = sVer.isEmpty ? sName : "\(sName) v\(sVer)"
            }
            if let models = initResult["models"] as? [String] {
                discoveredModels.append(contentsOf: models)
            } else if let m = initResult["model"] as? String, !m.isEmpty {
                discoveredModels.append(m)
            }
            if let imgModels = initResult["imageModels"] as? [String] {
                discoveredImageModels.append(contentsOf: imgModels)
            }
            if let caps = initResult["capabilities"] as? [String: Any],
               let imgCap = caps["image_generation"] as? [String: Any],
               let avail = imgCap["available"] as? Bool {
                supportsImageGeneration = avail
            }

            // 2. Standard MCP `tools/list`
            if let toolsRes = try? await sendJSONRPC(
                url: endpoints.mcpURL,
                apiKey: server.apiKey,
                payload: buildJSONRPCRequest(id: 2, method: "tools/list")
            ), let rawTools = toolsRes["tools"] as? [[String: Any]] {
                for t in rawTools {
                    guard let name = t["name"] as? String, !name.isEmpty else { continue }
                    let desc = (t["description"] as? String) ?? ""
                    let schemaStr: String
                    if let schemaObj = t["inputSchema"],
                       let data = try? JSONSerialization.data(withJSONObject: schemaObj, options: [.sortedKeys]),
                       let s = String(data: data, encoding: .utf8) {
                        schemaStr = s
                    } else {
                        schemaStr = "{}"
                    }
                    discoveredTools.append(MCPToolDescriptor(name: name, description: desc, inputSchemaJSON: schemaStr))
                }
            }

            // 3. OpenAI-compatible `/v1/models` discovery (optional)
            let modelsURL = endpoints.baseURL.appendingPathComponent("v1/models")
            var mReq = URLRequest(url: modelsURL)
            mReq.timeoutInterval = 8
            if !server.apiKey.isEmpty {
                mReq.setValue("Bearer \(server.apiKey)", forHTTPHeaderField: "Authorization")
            }
            if let (mData, mResp) = try? await URLSession.shared.data(for: mReq),
               (mResp as? HTTPURLResponse)?.statusCode == 200,
               let mJson = try? JSONSerialization.jsonObject(with: mData) as? [String: Any],
               let list = mJson["data"] as? [[String: Any]] {
                for item in list {
                    if let id = item["id"] as? String, !id.isEmpty, !discoveredModels.contains(id) {
                        discoveredModels.append(id)
                    }
                }
            }

            if !supportsImageGeneration && discoveredTools.contains(where: { $0.name == "generate_image" }) && !discoveredImageModels.isEmpty {
                supportsImageGeneration = true
            }

            return MCPServerStatus(
                isOnline: true,
                serverInfo: serverInfo,
                discoveredModels: discoveredModels,
                discoveredTools: discoveredTools,
                supportsImageGeneration: supportsImageGeneration,
                discoveredImageModels: discoveredImageModels,
                errorMessage: nil,
                checkedAt: Date()
            )
        } catch {
            let friendly = friendlyNetworkError(error, url: endpoints.mcpURL)
            return MCPServerStatus(
                isOnline: false,
                serverInfo: server.name,
                discoveredModels: [],
                discoveredTools: [],
                errorMessage: friendly.localizedDescription,
                checkedAt: Date()
            )
        }
    }

    /// Invokes a remote MCP tool via JSON-RPC 2.0 `tools/call`.
    static func callTool(server: MCPServerConfig, name: String, arguments: [String: Any]) async throws -> String {
        guard let endpoints = normalizeEndpoints(from: server.url) else {
            throw NSError(domain: "MCPClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP server URL."])
        }
        let payload = buildJSONRPCRequest(
            id: Int.random(in: 100...999_999),
            method: "tools/call",
            params: [
                "name": name,
                "arguments": arguments
            ]
        )
        let res = try await sendJSONRPC(url: endpoints.mcpURL, apiKey: server.apiKey, payload: payload)
        if let contentBlocks = res["content"] as? [[String: Any]] {
            let texts = contentBlocks.compactMap { $0["text"] as? String }
            if !texts.isEmpty {
                return texts.joined(separator: "\n")
            }
        }
        if let d = try? JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted]),
           let s = String(data: d, encoding: .utf8) {
            return s
        }
        return "{}"
    }

    /// Streams chat directly from the model served by an External MCP Server (`/v1/chat/completions` SSE, with MCP `sampling/createMessage` fallback).
    static func generate(
        server: MCPServerConfig,
        modelOverride: String?,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        topP: Double,
        callbacks: StreamCallbacks
    ) async throws -> (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool) {
        guard let endpoints = normalizeEndpoints(from: server.url) else {
            throw NSError(domain: "MCPClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP server URL: \(server.url)"])
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let chosenModel = (modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (server.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : server.modelName)

        // Try streaming OpenAI-compatible `/v1/chat/completions` served by the MCP host first
        let chatURL = endpoints.baseURL.appendingPathComponent("v1/chat/completions")
        var req = URLRequest(url: chatURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !server.apiKey.isEmpty {
            req.setValue("Bearer \(server.apiKey)", forHTTPHeaderField: "Authorization")
        }

        // Flatten messages cleanly (strip image_attachments unless supported)
        let cleanMessages: [[String: Any]] = messages.map { m in
            var copy = m
            copy.removeValue(forKey: "image_attachments")
            return copy
        }

        var payload: [String: Any] = [
            "model": chosenModel,
            "messages": cleanMessages,
            "temperature": temperature,
            "top_p": topP,
            "max_tokens": maxTokens,
            "stream": true,
            "stream_options": ["include_usage": true]
        ]
        if let tools, !tools.isEmpty {
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await longRunningSession.bytes(for: req)
        } catch {
            throw friendlyNetworkError(error, url: chatURL)
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 404 || http.statusCode == 405 {
            // Fallback: standard MCP JSON-RPC `sampling/createMessage`
            return try await generateViaMCPSampling(
                mcpURL: endpoints.mcpURL,
                apiKey: server.apiKey,
                model: chosenModel,
                messages: cleanMessages,
                temperature: temperature,
                maxTokens: maxTokens,
                t0: t0,
                callbacks: callbacks
            )
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var errData = Data()
            for try await b in bytes {
                errData.append(b)
                if errData.count > 4096 { break }
            }
            let detail = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "HTTP \(http.statusCode)"
            throw NSError(
                domain: "MCPClient",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "MCP Server (\(server.name)) error (HTTP \(http.statusCode)): \(detail)"]
            )
        }

        var content = ""
        var thinking = ""
        var toolCallsByIdx: [Int: ToolCallItem] = [:]
        var promptTokens = 0
        var completionTokens = 0
        var interrupted = false

        do {
            for try await line in bytes.lines {
                if Task.isCancelled {
                    interrupted = true
                    break
                }
                guard line.hasPrefix("data:") else { continue }
                let dataStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if dataStr == "[DONE]" { break }
                guard let data = dataStr.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }

                if let errObj = json["error"] {
                    let msg: String
                    if let dict = errObj as? [String: Any], let m = dict["message"] as? String {
                        msg = m
                    } else {
                        msg = String(describing: errObj)
                    }
                    throw NSError(
                        domain: "MCPClient",
                        code: 500,
                        userInfo: [NSLocalizedDescriptionKey: "MCP Server (\(server.name)) error: \(msg)"]
                    )
                }

                if let usage = json["usage"] as? [String: Any] {
                    if let p = usage["prompt_tokens"] as? Int { promptTokens = p }
                    if let c = usage["completion_tokens"] as? Int { completionTokens = c }
                }

                guard let choices = json["choices"] as? [[String: Any]],
                      let delta = choices.first?["delta"] as? [String: Any] else {
                    continue
                }

                if let r = delta["reasoning_content"] as? String, !r.isEmpty {
                    thinking += r
                    callbacks.onThinking?(r)
                }
                if let c = delta["content"] as? String, !c.isEmpty {
                    content += c
                    callbacks.onContent?(c)
                }
                if let tcDeltas = delta["tool_calls"] as? [[String: Any]] {
                    for tc in tcDeltas {
                        let idx = (tc["index"] as? Int) ?? 0
                        var entry = toolCallsByIdx[idx] ?? ToolCallItem(
                            id: "mcp_call_\(idx)_\(UUID().uuidString.prefix(6))",
                            type: "function",
                            name: "",
                            arguments: ""
                        )
                        if let id = tc["id"] as? String, !id.isEmpty { entry.id = id }
                        if let fn = tc["function"] as? [String: Any] {
                            if let n = fn["name"] as? String { entry.name += n }
                            if let a = fn["arguments"] as? String { entry.arguments += a }
                        }
                        toolCallsByIdx[idx] = entry
                    }
                }
            }
        } catch is CancellationError {
            interrupted = true
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            interrupted = true
        }

        let sortedCalls = toolCallsByIdx.keys.sorted().compactMap { toolCallsByIdx[$0] }.filter { !$0.name.isEmpty }
        if !interrupted && content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sortedCalls.isEmpty {
            throw NSError(
                domain: "MCPClient",
                code: 502,
                userInfo: [NSLocalizedDescriptionKey: "MCP Server (\(server.name)) returned an empty response."]
            )
        }

        let elapsedSec = max(0.001, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0)
        let estPrompt = max(1, cleanMessages.compactMap { ($0["content"] as? String)?.count }.reduce(0, +) / 4)
        let finalPrompt = promptTokens > 0 ? promptTokens : estPrompt
        let finalOut = completionTokens > 0 ? completionTokens : max(1, (content.count + thinking.count) / 4)
        let timings: [String: Any] = [
            "prompt_n": finalPrompt,
            "predicted_n": finalOut,
            "predicted_ms": elapsedSec * 1000.0,
            "predicted_per_second": Double(finalOut) / elapsedSec
        ]
        return (content, thinking, sortedCalls, timings, interrupted)
    }

    private static func generateViaMCPSampling(
        mcpURL: URL,
        apiKey: String,
        model: String,
        messages: [[String: Any]],
        temperature: Double,
        maxTokens: Int,
        t0: UInt64,
        callbacks: StreamCallbacks
    ) async throws -> (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool) {
        var systemText = ""
        var mcpMsgs: [[String: Any]] = []
        for m in messages {
            let role = (m["role"] as? String) ?? ""
            let text = (m["content"] as? String) ?? ""
            if role == "system" {
                systemText += (systemText.isEmpty ? "" : "\n\n") + text
            } else if role == "user" || role == "assistant" {
                mcpMsgs.append([
                    "role": role,
                    "content": ["type": "text", "text": text]
                ])
            }
        }

        var params: [String: Any] = [
            "messages": mcpMsgs,
            "maxTokens": maxTokens,
            "temperature": temperature,
            "modelPreferences": ["hints": [["name": model]]]
        ]
        if !systemText.isEmpty {
            params["systemPrompt"] = systemText
        }

        let res = try await sendJSONRPC(
            url: mcpURL,
            apiKey: apiKey,
            payload: buildJSONRPCRequest(id: 3, method: "sampling/createMessage", params: params)
        )
        let text: String
        if let contentObj = res["content"] as? [String: Any], let t = contentObj["text"] as? String {
            text = t
        } else if let t = res["text"] as? String {
            text = t
        } else {
            text = ""
        }
        if !text.isEmpty {
            callbacks.onContent?(text)
        }

        let elapsedSec = max(0.001, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0)
        let promptToks = (res["usage"] as? [String: Any])?["prompt_tokens"] as? Int
            ?? max(1, messages.compactMap { ($0["content"] as? String)?.count }.reduce(0, +) / 4)
        let outToks = (res["usage"] as? [String: Any])?["completion_tokens"] as? Int
            ?? max(1, text.count / 4)
        let timings: [String: Any] = [
            "prompt_n": promptToks,
            "predicted_n": outToks,
            "predicted_ms": elapsedSec * 1000.0,
            "predicted_per_second": Double(outToks) / elapsedSec
        ]
        return (text, "", [], timings, false)
    }

    /// Generates an image remotely on an MCP Server via `/v1/images/generations` (with JSON-RPC `tools/call` `generate_image` fallback).
    static func generateImage(
        server: MCPServerConfig,
        prompt: String,
        negativePrompt: String = "",
        width: Int? = nil,
        height: Int? = nil,
        steps: Int? = nil,
        model: String? = nil
    ) async throws -> (imageData: Data, modelName: String, width: Int, height: Int) {
        guard let endpoints = normalizeEndpoints(from: server.url) else {
            throw NSError(domain: "MCPClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP server URL: \(server.url)"])
        }

        let genURL = endpoints.baseURL.appendingPathComponent("v1/images/generations")
        var req = URLRequest(url: genURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 900
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !server.apiKey.isEmpty {
            req.setValue("Bearer \(server.apiKey)", forHTTPHeaderField: "Authorization")
        }

        var body: [String: Any] = [
            "prompt": prompt,
            "response_format": "b64_json"
        ]
        let cleanNeg = negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanNeg.isEmpty { body["negative_prompt"] = cleanNeg }
        if let width { body["width"] = width }
        if let height { body["height"] = height }
        if let width, let height { body["size"] = "\(width)x\(height)" }
        if let steps { body["steps"] = steps }
        if let model, !model.isEmpty { body["model"] = model }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await longRunningSession.data(for: req)
        } catch {
            throw friendlyNetworkError(error, url: genURL)
        }

        if let http = response as? HTTPURLResponse, http.statusCode == 404 || http.statusCode == 405 {
            // Fallback to standard MCP JSON-RPC `tools/call` with `generate_image`
            var args: [String: Any] = ["prompt": prompt]
            if !cleanNeg.isEmpty { args["negative_prompt"] = cleanNeg }
            if let width { args["width"] = width }
            if let height { args["height"] = height }
            if let steps { args["steps"] = steps }
            if let model, !model.isEmpty { args["model"] = model }

            let rpcPayload = buildJSONRPCRequest(
                id: Int.random(in: 100...999_999),
                method: "tools/call",
                params: ["name": "generate_image", "arguments": args]
            )
            let rpcRes = try await sendJSONRPC(url: endpoints.mcpURL, apiKey: server.apiKey, payload: rpcPayload, timeout: 900)
            if let blocks = rpcRes["content"] as? [[String: Any]],
               let imgBlock = blocks.first(where: { ($0["type"] as? String) == "image" }),
               let b64 = imgBlock["data"] as? String,
               let decoded = Data(base64Encoded: b64) {
                let meta = rpcRes["meta"] as? [String: Any]
                let usedModel = (meta?["model"] as? String) ?? (model ?? server.name)
                let w = (meta?["width"] as? Int) ?? (width ?? 384)
                let h = (meta?["height"] as? Int) ?? (height ?? 384)
                return (decoded, usedModel, w, h)
            }
            throw NSError(
                domain: "MCPClient",
                code: 501,
                userInfo: [NSLocalizedDescriptionKey: "MCP Server (\(server.name)) does not support remote image generation."]
            )
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var detail = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "HTTP \(http.statusCode)"
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = json["error"] as? [String: Any],
               let msg = err["message"] as? String {
                detail = msg
            }
            throw NSError(
                domain: "MCPClient",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "MCP Server (\(server.name)) image error (HTTP \(http.statusCode)): \(detail)"]
            )
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]],
              let b64 = list.first?["b64_json"] as? String,
              let decoded = Data(base64Encoded: b64) else {
            throw NSError(
                domain: "MCPClient",
                code: 502,
                userInfo: [NSLocalizedDescriptionKey: "MCP Server (\(server.name)) returned an invalid image payload."]
            )
        }

        let usedModel = (json["model"] as? String) ?? (model ?? server.name)
        let w = (json["width"] as? Int) ?? (width ?? 384)
        let h = (json["height"] as? Int) ?? (height ?? 384)
        return (decoded, usedModel, w, h)
    }

    private static func sendJSONRPC(url: URL, apiKey: String, payload: [String: Any], timeout: TimeInterval = 30) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let session = (timeout > 60) ? longRunningSession : URLSession.shared
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw friendlyNetworkError(error, url: url)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "MCPClient", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "MCP HTTP \(http.statusCode): \(body)"])
        }

        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "MCPClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON-RPC response from MCP server."])
        }
        if let err = obj["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "MCP JSON-RPC error"
            throw NSError(domain: "MCPClient", code: (err["code"] as? Int) ?? -32000, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return (obj["result"] as? [String: Any]) ?? obj
    }
}
