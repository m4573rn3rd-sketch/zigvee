// DesktopProviders.swift — model providers for the desktop GUI (`zigvee --gui`).
//
// Windows / Linux port of the macOS app's ExternalAPIClient.swift + MCPClient.swift + AgyCLIClient:
//   local   OpenAI-compatible server (Ollama, llama-server, ...)        -> settings.json baseURL
//   gemini  Google Gemini API            (streamGenerateContent SSE)    -> api_keys.json
//   openai  OpenAI ChatGPT API           (chat/completions SSE)         -> api_keys.json
//   claude  Anthropic Claude API         (messages SSE)                 -> api_keys.json
//   mcp:ID  External MCP server          (/v1/chat/completions SSE)     -> mcp_servers.json
//   agy     Antigravity CLI              (`agy --output-format stream-json`)
//   claudecli  Claude CLI (Claude Code)     (`claude -p --output-format stream-json`)
//
// Whatever the upstream speaks, the browser always receives OpenAI-style SSE chunks, so the UI has one parser.
// API keys are stored outside the chat data folder and are never returned to the browser.
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum DesktopProvider: String, CaseIterable {
    case gemini
    case openai
    case claude

    var displayName: String {
        switch self {
        case .gemini: return "Google Gemini"
        case .openai: return "OpenAI ChatGPT"
        case .claude: return "Anthropic Claude"
        }
    }

    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-2.5-flash"
        case .openai: return "gpt-4o-mini"
        case .claude: return "claude-sonnet-5-5"
        }
    }

    /// Shown until a key is saved; with a key the live model list from the provider is used instead.
    var suggestedModels: [String] {
        switch self {
        case .gemini: return ["gemini-2.5-flash", "gemini-3.8-flash", "gemini-3.7-flash", "gemini-3.1-flash-lite"]
        case .openai: return ["gpt-4o-mini", "gpt-4o", "o4-mini"]
        case .claude: return ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5", "claude-fable-5-2"]
        }
    }

    var keyPlaceholder: String {
        switch self {
        case .gemini: return "AIza..."
        case .openai: return "sk-..."
        case .claude: return "sk-ant-..."
        }
    }
}

// MARK: - Small synchronous HTTP helper (request handlers already run on their own queue)

enum DesktopHTTP {
    struct Response {
        var data = Data()
        var status = 0
        var error: Error?
        var ok: Bool { error == nil && (200...299).contains(status) }
    }

    /// `isCancelled` is polled while waiting; once true the connection is closed, which tells the server to stop.
    static func send(_ request: URLRequest, timeout: TimeInterval, isCancelled: (() -> Bool)? = nil) -> Response {
        var request = request
        request.timeoutInterval = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let done = DispatchSemaphore(value: 0)
        let result = LockedValue(Response())
        let task = session.dataTask(with: request) { data, response, error in
            result.value.data = data ?? Data()
            result.value.status = (response as? HTTPURLResponse)?.statusCode ?? 0
            result.value.error = error
            done.signal()
        }
        task.resume()
        if let isCancelled {
            while done.wait(timeout: .now() + 0.5) == .timedOut {
                if isCancelled() { task.cancel(); done.wait(); break }
            }
        } else {
            done.wait()
        }
        return result.value
    }

    static func jsonRequest(url: URL, body: [String: Any], headers: [String: String] = [:]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers where !value.isEmpty { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Human-readable failure text for a finished request (transport error, or the upstream's JSON error message).
    static func failureText(_ response: Response, service: String) -> String {
        if let error = response.error { return "Could not reach \(service): \(error.localizedDescription)" }
        let text = String(data: response.data.prefix(4096), encoding: .utf8) ?? ""
        let detail = DesktopApp.upstreamErrorMessage(text)
        let hint = response.status == 401 ? " Check your API key in Settings." : response.status == 429 ? " You reached a limit. Try again later." : response.status >= 500 ? " The service is having trouble. Try again in a few minutes." : ""
        return "\(service) answered HTTP \(response.status)\(detail.isEmpty ? "." : ": \(detail)")\(hint)"
    }
}

// MARK: - Upstream SSE -> OpenAI-style SSE translation (Gemini, Claude)

/// Converts a provider's native event stream into the `chat.completion.chunk` shape the desktop UI parses.
final class SSETranslator {
    enum Kind { case gemini, claude }

    let kind: Kind
    private var buffer = Data()
    private(set) var promptTokens = 0
    private(set) var completionTokens = 0
    private var toolCallCount = 0

    init(kind: Kind) { self.kind = kind }

    func feed(_ data: Data) -> Data {
        buffer.append(data)
        var out = Data()
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            if let line = String(data: lineData, encoding: .utf8) { out.append(translate(line: line)) }
        }
        return out
    }

    /// Flushes a trailing partial line, then the usage chunk and the `[DONE]` sentinel.
    func finish() -> Data {
        var out = Data()
        if !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8) { out.append(translate(line: line)) }
        buffer.removeAll()
        if promptTokens > 0 || completionTokens > 0 {
            out.append(Self.event(["choices": [[String: Any]](), "usage": ["prompt_tokens": promptTokens, "completion_tokens": completionTokens]]))
        }
        out.append(Data("data: [DONE]\n\n".utf8))
        return out
    }

    static func event(_ object: [String: Any]) -> Data {
        guard let json = try? JSONSerialization.data(withJSONObject: object) else { return Data() }
        var out = Data("data: ".utf8)
        out.append(json)
        out.append(Data("\n\n".utf8))
        return out
    }

    static func delta(content: String = "", thinking: String = "") -> Data {
        var delta: [String: Any] = [:]
        if !content.isEmpty { delta["content"] = content }
        if !thinking.isEmpty { delta["reasoning_content"] = thinking }
        return delta.isEmpty ? Data() : event(["choices": [["index": 0, "delta": delta]]])
    }

    /// One OpenAI-style `delta.tool_calls` chunk. `name` / `id` come first, `arguments` may follow in pieces.
    private static func toolCall(index: Int, id: String? = nil, name: String? = nil, arguments: String, signature: String? = nil) -> Data {
        var function: [String: Any] = ["arguments": arguments]
        if let name { function["name"] = name }
        var call: [String: Any] = ["index": index, "type": "function", "function": function]
        if let id { call["id"] = id }
        if let signature, !signature.isEmpty { call["thought_signature"] = signature }
        return event(["choices": [["index": 0, "delta": ["tool_calls": [call]]]]])
    }

    private func translate(line: String) -> Data {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return Data() }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard let data = payload.data(using: .utf8), let json = DesktopHTTP.object(data) else { return Data() }
        if let error = json["error"] as? [String: Any] {
            return Self.event(["error": ["message": (error["message"] as? String) ?? "The provider reported a stream error."]])
        }
        switch kind {
        case .gemini: return translateGemini(json)
        case .claude: return translateClaude(json)
        }
    }

    private func translateGemini(_ json: [String: Any]) -> Data {
        if let usage = json["usageMetadata"] as? [String: Any] {
            if let prompt = usage["promptTokenCount"] as? Int { promptTokens = prompt }
            let produced = ((usage["candidatesTokenCount"] as? Int) ?? 0) + ((usage["thoughtsTokenCount"] as? Int) ?? 0)
            if produced > 0 {
                completionTokens = produced
            } else if let total = usage["totalTokenCount"] as? Int, total > promptTokens {
                completionTokens = total - promptTokens
            }
        }
        guard let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return Data() }
        var out = Data()
        for part in parts {
            if let call = part["functionCall"] as? [String: Any], let name = call["name"] as? String, !name.isEmpty {
                out.append(Self.toolCall(
                    index: toolCallCount, id: (call["id"] as? String) ?? "gemini_\(UUID().uuidString.prefix(8))", name: name,
                    arguments: LocalTools.jsonString(call["args"] ?? [String: Any]()),
                    signature: (part["thoughtSignature"] as? String) ?? (part["thought_signature"] as? String)))
                toolCallCount += 1
                continue
            }
            guard let text = part["text"] as? String, !text.isEmpty else { continue }
            let isThought = (part["thought"] as? Bool) ?? false
            out.append(isThought ? Self.delta(thinking: text) : Self.delta(content: text))
        }
        return out
    }

    private func translateClaude(_ json: [String: Any]) -> Data {
        switch (json["type"] as? String) ?? "" {
        case "message_start":
            if let message = json["message"] as? [String: Any], let usage = message["usage"] as? [String: Any],
               let input = usage["input_tokens"] as? Int { promptTokens = input }
        case "message_delta":
            if let usage = json["usage"] as? [String: Any], let output = usage["output_tokens"] as? Int { completionTokens = output }
        case "content_block_start":
            if let block = json["content_block"] as? [String: Any], (block["type"] as? String) == "tool_use" {
                toolCallCount += 1
                return Self.toolCall(index: toolCallCount - 1, id: (block["id"] as? String) ?? "claude_\(UUID().uuidString.prefix(8))",
                                     name: (block["name"] as? String) ?? "", arguments: "")
            }
        case "content_block_delta":
            guard let delta = json["delta"] as? [String: Any] else { break }
            if (delta["type"] as? String) == "input_json_delta", let partial = delta["partial_json"] as? String, toolCallCount > 0 {
                return Self.toolCall(index: toolCallCount - 1, arguments: partial)
            }
            if (delta["type"] as? String) == "text_delta", let text = delta["text"] as? String { return Self.delta(content: text) }
            if (delta["type"] as? String) == "thinking_delta", let text = delta["thinking"] as? String { return Self.delta(thinking: text) }
        default:
            break
        }
        return Data()
    }
}

// MARK: - Payload builders (pure; ported from ExternalAPIClient.swift)

enum DesktopChatPayloads {
    static let allowedImageTypes: Set<String> = ["image/png", "image/jpeg", "image/webp", "image/gif"]

    /// OpenAI reasoning families take `max_completion_tokens` and reject sampling parameters.
    static func isOpenAIReasoningModel(_ model: String) -> Bool {
        let lower = model.lowercased()
        return lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.hasPrefix("gpt-5")
    }

    /// `tool_calls` of an assistant turn as (id, name, parsed arguments, Gemini thought signature).
    private static func toolCalls(_ message: [String: Any]) -> [(id: String, name: String, arguments: [String: Any], signature: String?)] {
        ((message["tool_calls"] as? [[String: Any]]) ?? []).compactMap { call in
            guard let function = call["function"] as? [String: Any], let name = function["name"] as? String, !name.isEmpty else { return nil }
            let arguments = ((function["arguments"] as? String)?.data(using: .utf8)).flatMap(DesktopHTTP.object) ?? [:]
            return ((call["id"] as? String) ?? "", name, arguments, call["thought_signature"] as? String)
        }
    }

    private static func images(_ message: [String: Any]) -> [(mime: String, base64: String)] {
        guard (message["role"] as? String) == "user", let list = message["image_attachments"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let mime = item["mime_type"] as? String, let base64 = item["base64"] as? String else { return nil }
            return (mime, base64)
        }
    }

    /// OpenAI-compatible body. `strictOpenAI` applies api.openai.com's reasoning-model rules; local servers get plain sampling params.
    static func openAI(model: String, messages: [[String: Any]], temperature: Double, topP: Double, maxTokens: Int, strictOpenAI: Bool, tools: [[String: Any]] = []) -> [String: Any] {
        let formatted: [[String: Any]] = messages.map { message in
            var clean = message
            clean["image_attachments"] = nil
            if let calls = message["tool_calls"] as? [[String: Any]] {
                clean["tool_calls"] = calls.map { call in call.filter { $0.key != "thought_signature" } } // Gemini-only field
            }
            let attached = images(message)
            if !attached.isEmpty {
                var parts: [[String: Any]] = []
                if let text = message["content"] as? String, !text.isEmpty { parts.append(["type": "text", "text": text]) }
                for image in attached {
                    parts.append(["type": "image_url", "image_url": ["url": "data:\(image.mime);base64,\(image.base64)"]])
                }
                clean["content"] = parts
            }
            return clean
        }
        var payload: [String: Any] = [
            "model": model,
            "messages": formatted,
            "stream": true,
            "stream_options": ["include_usage": true] // final SSE chunk carries token counts for the tok/s readout
        ]
        if strictOpenAI && isOpenAIReasoningModel(model) {
            payload["max_completion_tokens"] = maxTokens
        } else {
            payload["max_tokens"] = maxTokens
            payload["temperature"] = temperature
            payload["top_p"] = topP
        }
        if !tools.isEmpty { payload["tools"] = tools }
        return payload
    }

    static func gemini(messages: [[String: Any]], temperature: Double, topP: Double, maxTokens: Int,
                       tools: [[String: Any]] = [], enableThinking: Bool = true) -> [String: Any] {
        var system: [String] = []
        var contents: [[String: Any]] = []
        var toolNames: [String: String] = [:]
        for message in messages {
            let role = (message["role"] as? String) ?? ""
            let text = (message["content"] as? String) ?? ""
            if role == "system" {
                if !text.isEmpty { system.append(text) }
                continue
            }
            if role == "tool" {
                let response = text.data(using: .utf8).flatMap(DesktopHTTP.object) ?? ["output": text]
                let part: [String: Any] = ["functionResponse": ["name": toolNames[(message["tool_call_id"] as? String) ?? ""] ?? "tool", "response": response]]
                // Results of one round belong in a single user turn.
                if let last = contents.last, (last["role"] as? String) == "user",
                   var previous = last["parts"] as? [[String: Any]], previous.first?["functionResponse"] != nil {
                    previous.append(part)
                    contents[contents.count - 1]["parts"] = previous
                } else {
                    contents.append(["role": "user", "parts": [part]])
                }
                continue
            }
            var parts: [[String: Any]] = text.isEmpty ? [] : [["text": text]]
            for call in toolCalls(message) {
                toolNames[call.id] = call.name
                var part: [String: Any] = ["functionCall": ["name": call.name, "args": call.arguments]]
                if let signature = call.signature, !signature.isEmpty { part["thoughtSignature"] = signature }
                parts.append(part)
            }
            for image in images(message) {
                parts.append(["inlineData": ["mimeType": image.mime, "data": image.base64]])
            }
            if parts.isEmpty { continue }
            contents.append(["role": role == "assistant" ? "model" : "user", "parts": parts])
        }
        var generation: [String: Any] = ["temperature": temperature, "topP": topP, "maxOutputTokens": maxTokens]
        if !enableThinking { generation["thinkingConfig"] = ["thinkingBudget": 0] }
        var payload: [String: Any] = ["contents": contents, "generationConfig": generation]
        let declarations: [[String: Any]] = tools.compactMap { tool in
            guard let function = tool["function"] as? [String: Any], let name = function["name"] as? String else { return nil }
            var declaration: [String: Any] = ["name": name, "description": (function["description"] as? String) ?? ""]
            // Gemini rejects an object schema without properties, so tools that take no arguments leave it out.
            if let parameters = function["parameters"] as? [String: Any], (parameters["properties"] as? [String: Any])?.isEmpty == false {
                declaration["parameters"] = parameters
            }
            return declaration
        }
        if !declarations.isEmpty { payload["tools"] = [["functionDeclarations": declarations]] }
        if !system.isEmpty {
            payload["systemInstruction"] = ["parts": [["text": system.joined(separator: "\n\n")]]]
        }
        return payload
    }

    static func anthropic(model: String, messages: [[String: Any]], temperature: Double, maxTokens: Int, tools: [[String: Any]] = []) -> [String: Any] {
        var system: [String] = []
        var turns: [[String: Any]] = []
        for message in messages {
            let role = (message["role"] as? String) ?? ""
            let text = (message["content"] as? String) ?? ""
            if role == "system" {
                if !text.isEmpty { system.append(text) }
                continue
            }
            if role == "tool" {
                let block: [String: Any] = ["type": "tool_result", "tool_use_id": (message["tool_call_id"] as? String) ?? "", "content": text]
                // Anthropic wants all results of one round in a single user message.
                if let last = turns.last, (last["role"] as? String) == "user",
                   var previous = last["content"] as? [[String: Any]], (previous.first?["type"] as? String) == "tool_result" {
                    previous.append(block)
                    turns[turns.count - 1]["content"] = previous
                } else {
                    turns.append(["role": "user", "content": [block]])
                }
                continue
            }
            let calls = toolCalls(message)
            if !calls.isEmpty {
                var blocks: [[String: Any]] = text.isEmpty ? [] : [["type": "text", "text": text]]
                blocks += calls.map { ["type": "tool_use", "id": $0.id, "name": $0.name, "input": $0.arguments] }
                turns.append(["role": "assistant", "content": blocks])
                continue
            }
            let attached = images(message)
            if attached.isEmpty {
                if !text.isEmpty { turns.append(["role": role == "assistant" ? "assistant" : "user", "content": text]) }
                continue
            }
            var blocks: [[String: Any]] = attached.map {
                ["type": "image", "source": ["type": "base64", "media_type": $0.mime, "data": $0.base64]]
            }
            if !text.isEmpty { blocks.append(["type": "text", "text": text]) }
            turns.append(["role": "user", "content": blocks])
        }
        var payload: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "temperature": max(0.0, min(1.0, temperature)), // Anthropic's range is 0...1
            "stream": true,
            "messages": turns
        ]
        if !system.isEmpty { payload["system"] = system.joined(separator: "\n\n") }
        if !tools.isEmpty {
            payload["tools"] = tools.compactMap { tool -> [String: Any]? in
                guard let function = tool["function"] as? [String: Any], let name = function["name"] as? String else { return nil }
                return ["name": name, "description": (function["description"] as? String) ?? "",
                        "input_schema": function["parameters"] ?? ["type": "object", "properties": [String: Any]()]]
            }
        }
        return payload
    }
}

// MARK: - Antigravity CLI (`agy`) bridge

enum DesktopAgy {
    static let modes = ["plan", "accept-edits", "auto"]
    static let efforts = ["low", "medium", "high", "xhigh"]
    static let defaultModelID = "default" // "use the model from the agy profile"

    static let fallbackModels: [(id: String, name: String)] = [
        (defaultModelID, "Default (agy profile)"),
        ("gemini-4-neon-medium", "Gemini Neon (Medium)"),
        ("gemini-4-neon-high", "Gemini Neon (High)"),
        ("gemini-4-carbon-high", "Gemini Carbon (High)"),
        ("claude-sonnet-5-5-medium", "Claude Sonnet 5.5 (Medium)"),
        ("claude-opus-5-5-medium", "Claude Opus 5.5 (Medium)")
    ]

    static func findBinary() -> URL? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        #if os(Windows)
        let names = ["agy.exe", "agy.cmd"]
        if let local = env["LOCALAPPDATA"] { candidates.append(local + "\\agy\\bin\\agy.exe") }
        let separator: Character = ";"
        let slash = "\\"
        #else
        let names = ["agy"]
        candidates += ["\(home)/.local/bin/agy", "/usr/local/bin/agy", "/opt/homebrew/bin/agy"]
        let separator: Character = ":"
        let slash = "/"
        #endif
        _ = home
        for dir in (env["PATH"] ?? env["Path"] ?? "").split(separator: separator) {
            for name in names { candidates.append(String(dir) + slash + name) }
        }
        return candidates.first(where: { fm.fileExists(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }

    /// Model IDs such as `gemini-4-neon-high` already encode an effort; passing `--effort` too makes agy error.
    static func modelEmbedsEffort(_ modelID: String) -> Bool {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return ["-none", "-low", "-medium", "-high", "-xhigh", "-max"].contains(where: { lower.hasSuffix($0) }) || lower.contains("orchestrator")
    }

    static func parseModelsOutput(_ raw: String) -> [(id: String, name: String)] {
        var out = [fallbackModels[0]]
        var seen: Set<String> = [defaultModelID]
        for rawLine in raw.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = line.lowercased()
            guard !line.isEmpty, !lower.hasPrefix("fetching"), !lower.hasPrefix("usage"), !lower.hasPrefix("error") else { continue }
            let split = line.firstIndex(where: { $0 == "\t" || $0 == " " })
            let id = split.map { String(line[..<$0]) } ?? line
            let name = split.map { String(line[$0...]).trimmingCharacters(in: .whitespaces) } ?? line
            guard id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil, !seen.contains(id) else { continue }
            seen.insert(id)
            out.append((id, name.isEmpty ? id : name))
        }
        return out.count > 1 ? out : fallbackModels
    }

    static func discoverModels() -> [(id: String, name: String)] {
        guard let binary = findBinary() else { return fallbackModels }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["models"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return fallbackModels }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        return parseModelsOutput(String(data: data, encoding: .utf8) ?? "")
    }

    static func buildArguments(prompt: String, model: String, effort: String, mode: String, conversationID: String?, addDirectory: URL?) -> [String] {
        var args = ["--output-format", "stream-json", "--mode", modes.contains(mode) ? mode : "plan"]
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesDefault = cleanModel.isEmpty || cleanModel == defaultModelID
        if !usesDefault { args += ["--model", cleanModel] }
        if usesDefault || !modelEmbedsEffort(cleanModel) { args += ["--effort", efforts.contains(effort) ? effort : "medium"] }
        if let id = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty { args += ["--conversation", id] }
        if let addDirectory { args += ["--add-dir", addDirectory.path] }
        args.append("--print=\(prompt)")
        return args
    }

    struct StreamEvent {
        var conversationID: String?
        var text: String?
        var thinking: String?
        var finalResponse: String?
        var error: String?
        var inputTokens = 0
        var outputTokens = 0
        var newMessage = false // a further assistant message in the same turn (after tool use)
    }

    static func parseStreamLine(_ line: String) -> StreamEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8), let json = DesktopHTTP.object(data) else { return nil }
        var event = StreamEvent()
        func readUsage(_ object: [String: Any]) {
            guard let usage = object["usage"] as? [String: Any] else { return }
            if let input = usage["input_tokens"] as? Int { event.inputTokens = input }
            if let output = usage["output_tokens"] as? Int { event.outputTokens = output }
        }
        if let id = json["conversation_id"] as? String, !id.isEmpty { event.conversationID = id }
        let name = (json["event"] as? String) ?? ""
        if name == "step_update", let update = json["step_update"] as? [String: Any] {
            if let id = update["conversation_id"] as? String, !id.isEmpty { event.conversationID = id }
            if let text = update["text_delta"] as? String, !text.isEmpty { event.text = text }
            let stepType = (update["step_type"] as? String) ?? ""
            if let thought = update["thinking_delta"] as? String, !thought.isEmpty {
                event.thinking = thought
            } else if !stepType.isEmpty, stepType != "user_input", stepType != "agent_response", (update["state"] as? String) == "ACTIVE" {
                event.thinking = "[\(stepType)] "
            }
            readUsage(update)
        } else if name == "result", let result = json["result"] as? [String: Any] {
            if let id = result["conversation_id"] as? String, !id.isEmpty { event.conversationID = id }
            if let status = result["status"] as? String, status.uppercased() != "SUCCESS" {
                event.error = (result["error"] as? String) ?? (result["response"] as? String) ?? "agy CLI ended with status \(status)"
            }
            if let response = result["response"] as? String, !response.isEmpty { event.finalResponse = response }
            readUsage(result)
        } else if name == "error" || json["error"] != nil {
            if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
                event.error = message
            } else {
                event.error = (json["error"] as? String) ?? (json["message"] as? String)
            }
        }
        return event
    }
}

// MARK: - Provider settings, model discovery and chat routing

extension DesktopApp {
    static var defaultSecretsDirectory: URL {
        let env = ProcessInfo.processInfo.environment
        if let custom = env["ZIGVEE_DESKTOP_DIR"], !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return expandPath(custom)
        }
        #if os(Windows)
        if let local = env["LOCALAPPDATA"], !local.isEmpty {
            return URL(fileURLWithPath: local).appendingPathComponent("Zigvee")
        }
        #endif
        return expandPath("~/.config/zigvee")
    }

    private var apiKeysURL: URL { secretsDirectory.appendingPathComponent("api_keys.json") }
    private var mcpServersURL: URL { secretsDirectory.appendingPathComponent("mcp_servers.json") }

    func writePrivate(_ object: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: secretsDirectory, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        #if !os(Windows)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #endif
    }

    // --- External API keys (stored inside zigvee.db `api_keys` table) ---

    func loadKeyConfig() -> (keys: [String: String], models: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            let rows = db.listAPIKeys()
            var keys: [String: String] = [:]
            var models: [String: String] = [:]
            for (provider, entry) in rows {
                if !entry.apiKey.isEmpty { keys[provider] = entry.apiKey }
                if !entry.selectedModel.isEmpty { models[provider] = entry.selectedModel }
            }
            return (keys, models)
        }
        guard let data = try? Data(contentsOf: apiKeysURL), let object = DesktopHTTP.object(data) else { return ([:], [:]) }
        return ((object["keys"] as? [String: String]) ?? [:], (object["models"] as? [String: String]) ?? [:])
    }

    func apiKey(for provider: DesktopProvider) -> String {
        (loadKeyConfig().keys[provider.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func providerModel(for provider: DesktopProvider) -> String {
        let saved = (loadKeyConfig().models[provider.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? provider.defaultModel : saved
    }

    func updateProvider(_ provider: DesktopProvider, apiKey: String? = nil, model: String? = nil) throws {
        var config = loadKeyConfig()
        if let apiKey { config.keys[provider.rawValue] = apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty, model.count <= 120 {
            config.models[provider.rawValue] = model
        }
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            try db.upsertAPIKey(
                provider: provider.rawValue,
                apiKey: config.keys[provider.rawValue] ?? "",
                selectedModel: config.models[provider.rawValue] ?? ""
            )
            return
        }
        try writePrivate(["keys": config.keys, "models": config.models], to: apiKeysURL)
    }

    // --- External MCP servers (stored inside zigvee.db `mcp_servers` table) ---

    func loadMCPServers() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            return db.listMCPServers().filter { Self.isValidConversationID(($0["id"] as? String) ?? "") }
        }
        guard let data = try? Data(contentsOf: mcpServersURL), let object = DesktopHTTP.object(data) else { return [] }
        return ((object["servers"] as? [[String: Any]]) ?? []).filter { Self.isValidConversationID(($0["id"] as? String) ?? "") }
    }

    func mcpServer(id: String) -> [String: Any]? {
        loadMCPServers().first(where: { ($0["id"] as? String) == id })
    }

    /// Creates (id == nil) or updates an MCP server entry. An omitted `apiKey` keeps the saved one.
    @discardableResult
    func saveMCPServer(id: String?, fields: [String: Any]) throws -> [String: Any] {
        var servers = loadMCPServers()
        let index = id.flatMap { wanted in servers.firstIndex(where: { ($0["id"] as? String) == wanted }) }
        if id != nil, index == nil {
            throw NSError(domain: "DesktopApp", code: 404, userInfo: [NSLocalizedDescriptionKey: "MCP server not found."])
        }
        var server: [String: Any] = index.map { servers[$0] } ?? ["id": UUID().uuidString, "apiKey": "", "modelName": "", "isEnabled": true]
        func clean(_ key: String, limit: Int) -> String? {
            (fields[key] as? String).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit)) }
        }
        if let name = clean("name", limit: 60) { server["name"] = name.isEmpty ? "MCP Server" : name }
        if let url = clean("url", limit: 400) { server["url"] = url }
        if let key = clean("apiKey", limit: 400) { server["apiKey"] = key }
        if let model = clean("modelName", limit: 120) { server["modelName"] = model }
        if let enabled = fields["isEnabled"] as? Bool { server["isEnabled"] = enabled }
        if server["name"] == nil { server["name"] = "MCP Server" }
        guard Self.mcpEndpoints(from: (server["url"] as? String) ?? "") != nil else {
            throw NSError(domain: "DesktopApp", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP URL. Use http://host:port/mcp or https://..."])
        }
        if let index { servers[index] = server } else { servers.append(server) }
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            try db.upsertMCPServer(
                id: (server["id"] as? String) ?? UUID().uuidString,
                name: (server["name"] as? String) ?? "MCP Server",
                url: (server["url"] as? String) ?? "",
                apiKey: (server["apiKey"] as? String) ?? "",
                modelName: (server["modelName"] as? String) ?? "",
                enabled: (server["isEnabled"] as? Bool) ?? true
            )
            return server
        }
        try writePrivate(["servers": servers], to: mcpServersURL)
        return server
    }

    func deleteMCPServer(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            try db.deleteMCPServer(id: id)
            return
        }
        let servers = loadMCPServers().filter { ($0["id"] as? String) != id }
        try writePrivate(["servers": servers], to: mcpServersURL)
    }

    /// `http://host:8765/mcp` -> (JSON-RPC endpoint, REST base). A URL without `/mcp` gets it appended for JSON-RPC.
    static func mcpEndpoints(from raw: String) -> (mcpURL: URL, baseURL: URL)? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else { return nil }
        if trimmed.lowercased().hasSuffix("/mcp") {
            guard let base = URL(string: String(trimmed.dropLast(4))) else { return nil }
            return (url, base)
        }
        guard let mcp = URL(string: trimmed + "/mcp") else { return nil }
        return (mcp, url)
    }

    /// JSON-RPC 2.0 call against an MCP endpoint (plain JSON or a single-event SSE reply).
    static func mcpRPC(url: URL, apiKey: String, method: String, params: [String: Any] = [:], timeout: TimeInterval = 15) throws -> [String: Any] {
        var request = DesktopHTTP.jsonRequest(
            url: url,
            body: ["jsonrpc": "2.0", "id": Int.random(in: 1...999_999), "method": method, "params": params],
            headers: ["Authorization": apiKey.isEmpty ? "" : "Bearer \(apiKey)"]
        )
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let response = DesktopHTTP.send(request, timeout: timeout)
        guard response.ok else {
            throw NSError(domain: "DesktopApp", code: response.status, userInfo: [NSLocalizedDescriptionKey: DesktopHTTP.failureText(response, service: "the MCP server")])
        }
        var reply = DesktopHTTP.object(response.data)
        if reply == nil, let text = String(data: response.data, encoding: .utf8) {
            for line in text.components(separatedBy: "\n") where line.hasPrefix("data:") {
                if let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces).data(using: .utf8), let object = DesktopHTTP.object(data) {
                    reply = object
                }
            }
        }
        guard let reply else {
            throw NSError(domain: "DesktopApp", code: 502, userInfo: [NSLocalizedDescriptionKey: "The MCP server sent a reply that is not JSON-RPC."])
        }
        if let error = reply["error"] as? [String: Any] {
            throw NSError(domain: "DesktopApp", code: 502, userInfo: [NSLocalizedDescriptionKey: (error["message"] as? String) ?? "The MCP server returned an error."])
        }
        return (reply["result"] as? [String: Any]) ?? [:]
    }

    static func mcpModels(server: [String: Any]) -> [String] {
        guard let endpoints = mcpEndpoints(from: (server["url"] as? String) ?? "") else { return [] }
        var request = URLRequest(url: endpoints.baseURL.appendingPathComponent("v1/models"))
        let key = (server["apiKey"] as? String) ?? ""
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let response = DesktopHTTP.send(request, timeout: 8)
        guard response.ok, let list = DesktopHTTP.object(response.data)?["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }
    }

    /// MCP `initialize` + `tools/list` + `/v1/models` discovery ("Test connection").
    func inspectMCPServer(id: String) -> [String: Any] {
        guard let server = mcpServer(id: id), let endpoints = Self.mcpEndpoints(from: (server["url"] as? String) ?? "") else {
            return ["online": false, "error": "MCP server not found or its URL is invalid."]
        }
        let key = (server["apiKey"] as? String) ?? ""
        do {
            let initialized = try Self.mcpRPC(url: endpoints.mcpURL, apiKey: key, method: "initialize", params: [
                "protocolVersion": "2024-11-05",
                "capabilities": ["sampling": [String: Any]()],
                "clientInfo": ["name": AppMetadata.appName, "version": AppMetadata.version]
            ])
            var info = (server["name"] as? String) ?? "MCP Server"
            if let serverInfo = initialized["serverInfo"] as? [String: Any], let name = serverInfo["name"] as? String {
                let version = (serverInfo["version"] as? String) ?? ""
                info = version.isEmpty ? name : "\(name) v\(version)"
            }
            var models = (initialized["models"] as? [String]) ?? []
            if let single = initialized["model"] as? String, !single.isEmpty, !models.contains(single) { models.append(single) }
            let tools = ((try? Self.mcpRPC(url: endpoints.mcpURL, apiKey: key, method: "tools/list"))?["tools"] as? [[String: Any]]) ?? []
            for model in Self.mcpModels(server: server) where !models.contains(model) { models.append(model) }
            if ((server["modelName"] as? String) ?? "").isEmpty, let first = models.first {
                _ = try? saveMCPServer(id: id, fields: ["modelName": first])
            }
            return ["online": true, "serverInfo": info, "models": models, "tools": tools.compactMap { $0["name"] as? String }]
        } catch {
            return ["online": false, "error": error.localizedDescription]
        }
    }

    // --- What the browser sees ---

    /// Provider list for the model picker and Settings. Keys are reported only as `hasKey`.
    func providersState() -> [String: Any] {
        let config = loadKeyConfig()
        let settings = loadSettings()
        var providers: [[String: Any]] = [[
            "id": "local", "kind": "local", "name": "Local model server",
            "ready": true, "model": (settings["model"] as? String) ?? ""
        ]]
        for provider in DesktopProvider.allCases {
            let hasKey = !(config.keys[provider.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            providers.append([
                "id": provider.rawValue, "kind": "api", "name": "\(provider.displayName) (API)",
                "ready": hasKey, "hasKey": hasKey, "model": providerModel(for: provider),
                "keyPlaceholder": provider.keyPlaceholder
            ])
        }
        var servers: [[String: Any]] = []
        for server in loadMCPServers() {
            let id = (server["id"] as? String) ?? ""
            let name = (server["name"] as? String) ?? "MCP Server"
            let enabled = (server["isEnabled"] as? Bool) ?? true
            let model = (server["modelName"] as? String) ?? ""
            servers.append([
                "id": id, "name": name, "url": (server["url"] as? String) ?? "", "modelName": model,
                "isEnabled": enabled, "hasKey": !((server["apiKey"] as? String) ?? "").isEmpty
            ])
            if enabled {
                providers.append(["id": "mcp:\(id)", "kind": "mcp", "name": "MCP Server: \(name)", "ready": true, "model": model])
            }
        }
        let agyBinary = DesktopAgy.findBinary()
        if agyBinary != nil {
            providers.append([
                "id": "agy", "kind": "agy", "name": "Antigravity (agy CLI)", "ready": true,
                "model": (settings["agyModel"] as? String) ?? DesktopAgy.defaultModelID
            ])
        }
        let claudeBinary = DesktopClaudeCLI.findBinary()
        if claudeBinary != nil {
            providers.append([
                "id": DesktopClaudeCLI.providerID, "kind": "cli", "name": "Claude (claude CLI)", "ready": true,
                "model": (settings["claudeCliModel"] as? String) ?? DesktopClaudeCLI.defaultModelID
            ])
        }
        return [
            "sdCli": sdCLIState(),
            "music": musicState(),
            "providers": providers,
            "mcpServers": servers,
            "claudeCli": ["found": claudeBinary != nil, "path": claudeBinary.map(DesktopLauncher.nativePath) ?? "",
                          "modes": DesktopClaudeCLI.modes, "efforts": DesktopClaudeCLI.efforts],
            "agy": ["found": agyBinary != nil, "path": agyBinary.map(DesktopLauncher.nativePath) ?? "", "modes": DesktopAgy.modes, "efforts": DesktopAgy.efforts],
            "selected": (settings["provider"] as? String) ?? "local"
        ]
    }

    private func liveModels(for provider: DesktopProvider, key: String) -> (models: [String], error: String?) {
        var request: URLRequest
        switch provider {
        case .gemini:
            request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200")!)
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        case .openai:
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .claude:
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=100")!)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        let response = DesktopHTTP.send(request, timeout: 10)
        guard response.ok, let object = DesktopHTTP.object(response.data) else {
            return ([], DesktopHTTP.failureText(response, service: provider.displayName))
        }
        switch provider {
        case .gemini:
            let list = (object["models"] as? [[String: Any]]) ?? []
            let names = list.compactMap { item -> String? in
                guard let name = item["name"] as? String,
                      ((item["supportedGenerationMethods"] as? [String]) ?? []).contains("generateContent") else { return nil }
                return name.hasPrefix("models/") ? String(name.dropFirst(7)) : name
            }
            return (names.filter { $0.hasPrefix("gemini") }.sorted(by: >), nil)
        case .openai:
            let ids = ((object["data"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
            let chatPrefixes = ["gpt-", "o1", "o3", "o4", "chatgpt"]
            let skipped = ["embedding", "audio", "realtime", "tts", "transcribe", "image", "instruct", "search", "moderation"]
            return (ids.filter { id in chatPrefixes.contains(where: id.hasPrefix) && !skipped.contains(where: id.contains) }.sorted(), nil)
        case .claude:
            return (((object["data"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }, nil)
        }
    }

    /// Models offered for one provider id (`local`, `gemini`, `openai`, `claude`, `mcp:<id>`, `agy`).
    func modelsPayload(providerID: String) -> [String: Any] {
        func payload(_ models: [String], selected: String, error: String? = nil, labels: [String: String] = [:]) -> [String: Any] {
            var list = models
            if !selected.isEmpty, !list.contains(selected) { list.insert(selected, at: 0) }
            var out: [String: Any] = ["provider": providerID, "models": list, "selected": selected, "labels": labels]
            if let error { out["error"] = error }
            return out
        }
        if providerID == "local" {
            let result = fetchModels()
            var out: [String: Any] = ["provider": providerID, "models": result.models, "selected": (loadSettings()["model"] as? String) ?? "", "labels": [String: String]()]
            if let error = result.error { out["error"] = error }
            return out
        }
        if let provider = DesktopProvider(rawValue: providerID) {
            let key = apiKey(for: provider)
            let selected = providerModel(for: provider)
            guard !key.isEmpty else {
                return payload(provider.suggestedModels, selected: selected, error: "Add your \(provider.displayName) API key in Settings → External APIs.")
            }
            let live = liveModels(for: provider, key: key)
            return payload(live.models.isEmpty ? provider.suggestedModels : live.models, selected: selected, error: live.error)
        }
        if providerID.hasPrefix("mcp:"), let server = mcpServer(id: String(providerID.dropFirst(4))) {
            let models = Self.mcpModels(server: server)
            let selected = (server["modelName"] as? String) ?? ""
            let error = models.isEmpty && selected.isEmpty ? "This MCP server did not list any models. Use Settings → MCP Servers → Test." : nil
            return payload(models, selected: selected.isEmpty ? (models.first ?? "") : selected, error: error)
        }
        if providerID == "agy" {
            guard DesktopAgy.findBinary() != nil else {
                return payload([], selected: "", error: "The Antigravity CLI (agy) is not installed on this PC.")
            }
            let models = DesktopAgy.discoverModels()
            let saved = (loadSettings()["agyModel"] as? String) ?? DesktopAgy.defaultModelID
            return payload(models.map { $0.id }, selected: saved.isEmpty ? DesktopAgy.defaultModelID : saved,
                           labels: Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0.name) }))
        }
        if providerID == DesktopClaudeCLI.providerID {
            guard DesktopClaudeCLI.findBinary() != nil else {
                return payload([], selected: "", error: "The Claude CLI (claude) is not installed on this PC.")
            }
            let saved = (loadSettings()["claudeCliModel"] as? String) ?? DesktopClaudeCLI.defaultModelID
            return payload(DesktopClaudeCLI.models.map { $0.id }, selected: saved.isEmpty ? DesktopClaudeCLI.defaultModelID : saved,
                           labels: Dictionary(uniqueKeysWithValues: DesktopClaudeCLI.models.map { ($0.id, $0.name) }))
        }
        return payload([], selected: "", error: "Unknown model provider.")
    }

    /// Remembers the provider + model the user picked in the header.
    func selectModel(providerID: String, model: String) throws {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if providerID == "local" {
            try updateSettings(["provider": providerID, "model": model])
        } else if let provider = DesktopProvider(rawValue: providerID) {
            try updateProvider(provider, model: model)
            try updateSettings(["provider": providerID])
        } else if providerID.hasPrefix("mcp:") {
            if !model.isEmpty { try saveMCPServer(id: String(providerID.dropFirst(4)), fields: ["modelName": model]) }
            try updateSettings(["provider": providerID])
        } else if providerID == "agy" {
            try updateSettings(["provider": providerID, "agyModel": model.isEmpty ? DesktopAgy.defaultModelID : model])
        } else if providerID == DesktopClaudeCLI.providerID {
            try updateSettings(["provider": providerID, "claudeCliModel": model.isEmpty ? DesktopClaudeCLI.defaultModelID : model])
        }
    }

    // --- Chat routing ---

    enum ChatPlan {
        case relay(request: URLRequest, translator: SSETranslator?, service: String)
        case agy(prompt: String, model: String, conversationID: String?)
        case claudeCLI(prompt: String, model: String, sessionID: String?)
        case failure(status: Int, message: String)
    }

    /// System prompt (+ Markdown memory) followed by the visible user/assistant turns (with validated image attachments).
    func chatMessages(body: [String: Any], settings: [String: Any]) -> [[String: Any]] {
        let includeMemory = (settings["includeMemory"] as? Bool) ?? true
        let toolsEnabled = !requestedTools(body: body).isEmpty
        var system = ConversationStore.buildSystemMessage(
            base: (settings["systemPrompt"] as? String) ?? "",
            toolsEnabled: toolsEnabled,
            memoryStore: includeMemory ? memoryStore : nil,
            youDecide: (settings["youDecide"] as? Bool) ?? false
        )
        var systemText = (system["content"] as? String) ?? ""
        if toolsEnabled {
            systemText += "\n\nWorking folder for the local tools: \(DesktopLauncher.nativePath(workingDirectory)). Relative paths are resolved from there."
        }
        if let focus = (body["focus"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !focus.isEmpty {
            systemText += Self.focusBlock(focus)
        }
        system["content"] = systemText
        var messages: [[String: Any]] = [system]
        for message in (body["messages"] as? [[String: Any]]) ?? [] {
            guard let role = message["role"] as? String else { continue }
            let content = (message["content"] as? String) ?? ""
            if role == "tool", let callID = message["tool_call_id"] as? String, !callID.isEmpty {
                messages.append(["role": "tool", "tool_call_id": callID, "content": content])
                continue
            }
            guard role == "user" || role == "assistant" else { continue }
            var entry: [String: Any] = ["role": role, "content": content]
            if role == "assistant", let calls = message["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                entry["tool_calls"] = calls
                messages.append(entry)
                continue
            }
            if role == "user", let images = message["images"] as? [[String: Any]] {
                let valid: [[String: Any]] = images.prefix(4).compactMap { image in
                    guard let mime = image["mime"] as? String, DesktopChatPayloads.allowedImageTypes.contains(mime),
                          let base64 = image["base64"] as? String, !base64.isEmpty else { return nil }
                    return ["mime_type": mime, "base64": base64]
                }
                if !valid.isEmpty { entry["image_attachments"] = valid }
            }
            if content.isEmpty && entry["image_attachments"] == nil { continue }
            messages.append(entry)
        }
        return messages
    }

    func planChat(body: [String: Any], settings: [String: Any]) -> ChatPlan {
        let providerID = (body["provider"] as? String) ?? (settings["provider"] as? String) ?? "local"
        let requested = (body["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let temperature = Self.double(body["temperature"] ?? settings["temperature"] ?? 0.7) ?? 0.7
        let topP = Self.double(body["top_p"] ?? settings["topP"] ?? 0.95) ?? 0.95
        let maxTokens = Int(Self.double(body["max_tokens"] ?? settings["maxTokens"] ?? 2048) ?? 2048)
        let messages = chatMessages(body: body, settings: settings)
        guard messages.count > 1 else { return .failure(status: 400, message: "Type a message first.") }
        let tools = requestedTools(body: body)
        let enableThinking = (settings["enableThinking"] as? Bool) ?? true

        if providerID == "local" {
            guard let payload = buildChatPayload(body: body, settings: settings) else {
                return .failure(status: 400, message: "Pick a model and type a message first.")
            }
            guard let url = Self.upstreamURL(base: (settings["baseURL"] as? String) ?? "", path: "chat/completions") else {
                return .failure(status: 400, message: "The model server URL in Settings is not a valid http(s) URL.")
            }
            let key = (settings["apiKey"] as? String) ?? ""
            let request = DesktopHTTP.jsonRequest(url: url, body: payload, headers: ["Authorization": key.isEmpty ? "" : "Bearer \(key)"])
            return .relay(request: request, translator: nil, service: "the model server at \((settings["baseURL"] as? String) ?? "")")
        }

        if let provider = DesktopProvider(rawValue: providerID) {
            let key = apiKey(for: provider)
            guard !key.isEmpty else {
                return .failure(status: 400, message: "Missing \(provider.displayName) API key. Open Settings (Ctrl+,) → External APIs to add your key.")
            }
            let model = requested.isEmpty ? providerModel(for: provider) : requested
            switch provider {
            case .openai:
                let payload = DesktopChatPayloads.openAI(model: model, messages: messages, temperature: temperature, topP: topP, maxTokens: maxTokens, strictOpenAI: true, tools: tools)
                let request = DesktopHTTP.jsonRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!, body: payload, headers: ["Authorization": "Bearer \(key)"])
                return .relay(request: request, translator: nil, service: provider.displayName)
            case .gemini:
                let encoded = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
                guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encoded):streamGenerateContent?alt=sse") else {
                    return .failure(status: 400, message: "Invalid Gemini model name.")
                }
                let payload = DesktopChatPayloads.gemini(messages: messages, temperature: temperature, topP: topP, maxTokens: maxTokens, tools: tools, enableThinking: enableThinking)
                return .relay(request: DesktopHTTP.jsonRequest(url: url, body: payload, headers: ["x-goog-api-key": key]),
                              translator: SSETranslator(kind: .gemini), service: provider.displayName)
            case .claude:
                let payload = DesktopChatPayloads.anthropic(model: model, messages: messages, temperature: temperature, maxTokens: maxTokens, tools: tools)
                let request = DesktopHTTP.jsonRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, body: payload,
                                                      headers: ["x-api-key": key, "anthropic-version": "2023-06-01"])
                return .relay(request: request, translator: SSETranslator(kind: .claude), service: provider.displayName)
            }
        }

        if providerID.hasPrefix("mcp:") {
            guard let server = mcpServer(id: String(providerID.dropFirst(4))),
                  let endpoints = Self.mcpEndpoints(from: (server["url"] as? String) ?? "") else {
                return .failure(status: 400, message: "That MCP server is no longer configured. Pick another model provider.")
            }
            let model = requested.isEmpty ? ((server["modelName"] as? String) ?? "") : requested
            guard !model.isEmpty else {
                return .failure(status: 400, message: "No model is set for this MCP server. Use Settings → MCP Servers → Test to discover its models.")
            }
            let key = (server["apiKey"] as? String) ?? ""
            let payload = DesktopChatPayloads.openAI(model: model, messages: messages, temperature: temperature, topP: topP, maxTokens: maxTokens, strictOpenAI: false, tools: tools)
            let request = DesktopHTTP.jsonRequest(url: endpoints.baseURL.appendingPathComponent("v1/chat/completions"), body: payload,
                                                  headers: ["Authorization": key.isEmpty ? "" : "Bearer \(key)"])
            return .relay(request: request, translator: nil, service: "MCP server \((server["name"] as? String) ?? "")")
        }

        if providerID == "agy" {
            // agy keeps its own conversation state, so only the newest user turn is sent (plus --conversation <id>).
            let prompt = Self.agentPrompt(messages: messages, focus: body["focus"] as? String)
            guard !prompt.isEmpty else { return .failure(status: 400, message: "Type a message first.") }
            let conversationID = (body["agyConversationId"] as? String).flatMap { Self.isValidConversationID($0) ? $0 : nil }
            return .agy(prompt: prompt, model: requested.isEmpty ? ((settings["agyModel"] as? String) ?? "") : requested, conversationID: conversationID)
        }

        if providerID == DesktopClaudeCLI.providerID {
            // Like agy, the Claude CLI keeps its own session: send the newest user turn and --resume <session id>.
            let prompt = Self.agentPrompt(messages: messages, focus: body["focus"] as? String)
            guard !prompt.isEmpty else { return .failure(status: 400, message: "Type a message first.") }
            let sessionID = (body["claudeSessionId"] as? String).flatMap { Self.isValidConversationID($0) ? $0 : nil }
            return .claudeCLI(prompt: prompt, model: requested.isEmpty ? ((settings["claudeCliModel"] as? String) ?? "") : requested, sessionID: sessionID)
        }

        return .failure(status: 400, message: "Unknown model provider. Pick one from the list at the top of the chat.")
    }

    /// Runs the Antigravity CLI and streams its stream-json output to the browser as OpenAI-style SSE.
    func streamAgy(prompt: String, model: String, conversationID: String?, settings: [String: Any], fd: Int32, server: BuiltInWebServer) {
        guard let binary = DesktopAgy.findBinary() else {
            server.sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "The Antigravity CLI (agy) is not installed on this PC."], extraHeaders: ["Cache-Control": "no-store"])
            return
        }
        let workspace = dataDirectory.appendingPathComponent("agy-workspace")
        let arguments = DesktopAgy.buildArguments(
            prompt: prompt, model: model,
            effort: (settings["agyEffort"] as? String) ?? "medium",
            mode: (settings["agyMode"] as? String) ?? "plan",
            conversationID: conversationID, addDirectory: workspace
        )
        streamCLIAgent(name: "agy CLI", binary: binary, arguments: arguments, stdin: nil, workspace: workspace,
                       sessionKey: "agyConversationId", knownSession: conversationID,
                       parse: DesktopAgy.parseStreamLine, fd: fd, server: server)
    }

    /// Runs the Claude CLI (`claude -p --output-format stream-json`) and streams it the same way. The prompt goes in on stdin.
    func streamClaudeCLI(prompt: String, model: String, sessionID: String?, settings: [String: Any], fd: Int32, server: BuiltInWebServer) {
        guard let binary = DesktopClaudeCLI.findBinary() else {
            server.sendJSON(fd: fd, status: 400, reason: "Bad Request", object: ["error": "The Claude CLI (claude) is not installed on this PC."], extraHeaders: ["Cache-Control": "no-store"])
            return
        }
        let arguments = DesktopClaudeCLI.buildArguments(
            model: model,
            effort: (settings["claudeCliEffort"] as? String) ?? "default",
            mode: (settings["claudeCliMode"] as? String) ?? DesktopClaudeCLI.modes[0],
            sessionID: sessionID,
            folders: (settings["claudeCliFolders"] as? [String]) ?? []
        )
        streamCLIAgent(name: "Claude CLI", binary: binary, arguments: arguments, stdin: prompt,
                       workspace: dataDirectory.appendingPathComponent("claude-workspace"),
                       sessionKey: "claudeSessionId", knownSession: sessionID,
                       parse: DesktopClaudeCLI.parseStreamLine, fd: fd, server: server)
    }

    /// Shared runner for local agent CLIs that print one JSON event per line.
    /// Pressing Stop (or closing the window) makes the next write to the browser fail, which terminates the CLI.
    private func streamCLIAgent(name: String, binary: URL, arguments: [String], stdin: String?, workspace: URL,
                                sessionKey: String, knownSession: String?,
                                parse: (String) -> DesktopAgy.StreamEvent?, fd: Int32, server: BuiltInWebServer) {
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = binary
        process.currentDirectoryURL = workspace
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        for key in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"] { environment[key] = nil } // never look like a nested session
        process.environment = environment
        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        if stdin != nil { process.standardInput = inPipe } else { process.standardInput = FileHandle.nullDevice }
        do {
            try process.run()
        } catch {
            server.sendJSON(fd: fd, status: 502, reason: "Bad Gateway", object: ["error": "Could not start the \(name): \(error.localizedDescription)"], extraHeaders: ["Cache-Control": "no-store"])
            return
        }
        if let stdin {
            DispatchQueue.global().async {
                inPipe.fileHandleForWriting.write(Data(stdin.utf8))
                try? inPipe.fileHandleForWriting.close()
            }
        }

        let stderrDone = DispatchSemaphore(value: 0)
        let stderrData = LockedValue(Data())
        DispatchQueue.global().async {
            stderrData.value = errPipe.fileHandleForReading.readDataToEndOfFile()
            stderrDone.signal()
        }

        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n"
        var clientGone = !server.sendAll(fd: fd, data: Data(head.utf8))
        func emit(_ data: Data) {
            guard !clientGone, !data.isEmpty else { return }
            if !server.sendAll(fd: fd, data: data) {
                clientGone = true
                if process.isRunning { process.terminate() }
            }
        }

        var produced = ""
        var fallback: String?
        var streamError: String?
        var inputTokens = 0
        var outputTokens = 0
        var sentSession = knownSession
        func consume(line: String) {
            guard let event = parse(line) else { return }
            if let id = event.conversationID, id != sentSession, Self.isValidConversationID(id) {
                sentSession = id
                emit(SSETranslator.event(["zigvee": [sessionKey: id]]))
            }
            if event.newMessage, !produced.isEmpty, !produced.hasSuffix("\n\n") {
                produced += "\n\n"
                emit(SSETranslator.delta(content: "\n\n"))
            }
            if let text = event.text { produced += text; emit(SSETranslator.delta(content: text)) }
            if let thought = event.thinking { emit(SSETranslator.delta(thinking: thought)) }
            if let final = event.finalResponse { fallback = final }
            if let error = event.error { streamError = error }
            if event.inputTokens > 0 { inputTokens = event.inputTokens }
            if event.outputTokens > 0 { outputTokens = event.outputTokens }
        }

        var buffer = Data()
        let reader = outPipe.fileHandleForReading
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                if let line = String(data: lineData, encoding: .utf8) { consume(line: line) }
            }
        }
        if !buffer.isEmpty, let tail = String(data: buffer, encoding: .utf8) { consume(line: tail) }
        process.waitUntilExit()
        stderrDone.wait()

        if produced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if streamError == nil, let fallback, !fallback.isEmpty {
                emit(SSETranslator.delta(content: fallback))
            } else {
                let stderrText = (String(data: stderrData.value, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let message = streamError ?? (stderrText.isEmpty ? "exited with status \(process.terminationStatus)." : String(stderrText.suffix(600)))
                emit(SSETranslator.event(["error": ["message": "\(name) error: \(message)"]]))
            }
        }
        if inputTokens > 0 || outputTokens > 0 {
            emit(SSETranslator.event(["choices": [[String: Any]](), "usage": ["prompt_tokens": inputTokens, "completion_tokens": outputTokens]]))
        }
        emit(Data("data: [DONE]\n\n".utf8))
    }
}

// MARK: - Claude CLI (`claude`, Claude Code) bridge

enum DesktopClaudeCLI {
    static let providerID = "claudecli"
    /// "manual" = Claude asks before using tools; with no one to ask in print mode those tools are refused,
    /// so it behaves as a read-only chat. bypassPermissions is deliberately not offered.
    static let modes = ["manual", "plan", "acceptEdits", "auto"]
    static let efforts = ["default", "low", "medium", "high", "xhigh", "max"]
    static let defaultModelID = "default" // "use the model from the Claude CLI settings"
    static let models: [(id: String, name: String)] = [
        (defaultModelID, "Default (Claude CLI setting)"),
        ("fable", "Claude Fable (latest)"),
        ("opus", "Claude Opus (latest)"),
        ("sonnet", "Claude Sonnet (latest)"),
        ("haiku", "Claude Haiku (latest)")
    ]

    static func findBinary() -> URL? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        #if os(Windows)
        let names = ["claude.exe", "claude.cmd"]
        candidates.append(home.replacingOccurrences(of: "/", with: "\\") + "\\.local\\bin\\claude.exe")
        let separator: Character = ";"
        let slash = "\\"
        #else
        let names = ["claude"]
        candidates += ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/usr/local/bin/claude", "/opt/homebrew/bin/claude"]
        let separator: Character = ":"
        let slash = "/"
        #endif
        for dir in (env["PATH"] ?? env["Path"] ?? "").split(separator: separator) {
            for name in names { candidates.append(String(dir) + slash + name) }
        }
        return candidates.first(where: { fm.fileExists(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }

    /// The prompt is not an argument: it is written to the CLI's stdin, so quoting and length never matter.
    static func buildArguments(model: String, effort: String, mode: String, sessionID: String?, folders: [String] = []) -> [String] {
        var args = ["--print", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                    "--permission-mode", modes.contains(mode) ? mode : modes[0]]
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanModel.isEmpty, cleanModel != defaultModelID,
           cleanModel.range(of: #"^[A-Za-z0-9][A-Za-z0-9._\[\]-]*$"#, options: .regularExpression) != nil {
            args += ["--model", cleanModel]
        }
        if effort != "default", efforts.contains(effort) { args += ["--effort", effort] }
        if let id = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty { args += ["--resume", id] }
        for folder in folders { args += ["--add-dir", folder] }
        return args
    }

    /// Cleans the list of folders the user opened to the CLI. They must exist: nothing is created here.
    static func validateFolders(_ raw: [String]) throws -> [String] {
        var out: [String] = []
        for entry in raw.prefix(20) {
            let path = entry.trimmingCharacters(in: CharacterSet(charactersIn: "\" \t\r\n"))
            if path.isEmpty { continue }
            let full = path.range(of: "^[A-Za-z]:$", options: .regularExpression) != nil ? path + "\\" : path // "D:" means the whole drive
            var isDirectory: ObjCBool = false
            guard StorageLocation.isAbsolute(full), FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw StudioError(message: "\(path) is not a folder on this PC.")
            }
            if !out.contains(where: { $0.lowercased() == full.lowercased() }) { out.append(full) }
        }
        return out
    }

    /// One line of `claude -p --output-format stream-json --verbose --include-partial-messages`.
    static func parseStreamLine(_ line: String) -> DesktopAgy.StreamEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8), let json = DesktopHTTP.object(data) else { return nil }
        var event = DesktopAgy.StreamEvent()
        if let id = json["session_id"] as? String, !id.isEmpty { event.conversationID = id }
        switch (json["type"] as? String) ?? "" {
        case "stream_event":
            guard let inner = json["event"] as? [String: Any] else { break }
            switch (inner["type"] as? String) ?? "" {
            case "message_start":
                event.newMessage = true
            case "content_block_start":
                if let block = inner["content_block"] as? [String: Any], (block["type"] as? String)?.hasSuffix("tool_use") == true,
                   let tool = block["name"] as? String {
                    event.thinking = "[\(tool)] "
                }
            case "content_block_delta":
                guard let delta = inner["delta"] as? [String: Any] else { break }
                if (delta["type"] as? String) == "text_delta", let text = delta["text"] as? String, !text.isEmpty { event.text = text }
                if (delta["type"] as? String) == "thinking_delta", let text = delta["thinking"] as? String, !text.isEmpty { event.thinking = text }
            default:
                break
            }
        case "result":
            let text = (json["result"] as? String) ?? ""
            if (json["is_error"] as? Bool) == true {
                event.error = text.isEmpty ? "the run ended with \((json["subtype"] as? String) ?? "an error")." : text
            } else if !text.isEmpty {
                event.finalResponse = text
            }
            if let usage = json["usage"] as? [String: Any] {
                func count(_ key: String) -> Int { (usage[key] as? Int) ?? 0 }
                event.inputTokens = count("input_tokens") + count("cache_read_input_tokens") + count("cache_creation_input_tokens")
                event.outputTokens = count("output_tokens")
            }
        default:
            break
        }
        return event
    }
}
