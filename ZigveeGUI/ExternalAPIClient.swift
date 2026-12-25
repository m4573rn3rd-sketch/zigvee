import Foundation

enum ExternalAPIProvider: String, CaseIterable, Identifiable, Codable, Hashable {
    case gemini
    case openai
    case claude

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gemini: return "Google Gemini"
        case .openai: return "OpenAI ChatGPT"
        case .claude: return "Anthropic Claude"
        }
    }

    var shortName: String {
        switch self {
        case .gemini: return "Gemini"
        case .openai: return "ChatGPT"
        case .claude: return "Claude"
        }
    }

    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-2.5-flash"
        case .openai: return "gpt-4o-mini"
        case .claude: return "claude-sonnet-4-20250514"
        }
    }

    var suggestedModels: [String] {
        switch self {
        case .gemini: return ["gemini-2.5-flash", "gemini-3.8-flash", "gemini-3.7-flash", "gemini-3.1-flash-lite"]
        case .openai: return ["gpt-4o-mini", "gpt-4o", "o4-mini"]
        case .claude: return ["claude-sonnet-4-20250514", "claude-3-7-sonnet-latest", "claude-3-5-haiku-latest"]
        }
    }

    func supportsTemperature(for model: String) -> Bool {
        if self == .openai {
            let lower = model.lowercased()
            return !(lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4"))
        }
        return true
    }

    func supportsTopP(for model: String) -> Bool {
        if self == .claude { return false }
        return supportsTemperature(for: model)
    }

    func supportsThinkingControl(for model: String) -> Bool {
        switch self {
        case .gemini:
            let lower = model.lowercased()
            return lower.contains("2.5") || lower.contains("3.")
        case .openai:
            let lower = model.lowercased()
            return lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4")
        case .claude:
            return model.lowercased().contains("sonnet-4") || model.lowercased().contains("3-7")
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

enum ModelSelection: Hashable {
    case local(URL)
    case external(ExternalAPIProvider)
    case mcp(UUID)
    case agyCLI

    var displayLabel: String {
        switch self {
        case .local(let url):
            return url.lastPathComponent
        case .external(let provider):
            return "\(provider.displayName) (API)"
        case .mcp:
            return "MCP Server"
        case .agyCLI:
            return "Antigravity (agy CLI)"
        }
    }
}

struct AgyCLIModelOption: Identifiable, Equatable, Hashable {
    let id: String
    let displayName: String
}

enum AgyCLIMode: String, CaseIterable, Identifiable {
    case auto = "auto"
    case acceptEdits = "accept-edits"
    case plan = "plan"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto (Full Agent)"
        case .acceptEdits: return "Accept Edits"
        case .plan: return "Plan (Read-Only)"
        }
    }
}

enum AgyCLIEffort: String, CaseIterable, Identifiable {
    case low = "low"
    case medium = "medium"
    case high = "high"
    case xhigh = "xhigh"

    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

/// Native Swift bridge to the locally installed `agy` (Antigravity) CLI using `--output-format stream-json`.
enum AgyCLIClient {
    static let fallbackModels: [AgyCLIModelOption] = [
        AgyCLIModelOption(id: "", displayName: "Default (agy profile)"),
        AgyCLIModelOption(id: "gemini-4-neon-medium", displayName: "Gemini Neon (Medium)"),
        AgyCLIModelOption(id: "gemini-4-neon-high", displayName: "Gemini Neon (High)"),
        AgyCLIModelOption(id: "gemini-4-carbon-high", displayName: "Gemini Carbon (High)"),
        AgyCLIModelOption(id: "claude-sonnet-5-5-medium", displayName: "Claude Sonnet 5.5 (Medium)"),
        AgyCLIModelOption(id: "claude-opus-5-5-medium", displayName: "Claude Opus 5.5 (Medium)")
    ]

    static func findBinary() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates = [
            "\(home)/.local/bin/agy",
            "/usr/local/bin/agy",
            "/opt/homebrew/bin/agy"
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/agy")
            }
        }
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return URL(fileURLWithPath: c)
        }
        return nil
    }

    /// Returns true when the selected `agy` model ID already encodes its reasoning effort
    /// (e.g. `gemini-4-neon-high`, `claude-sonnet-5-5-medium`) or is an orchestrator model
    /// where passing `--effort` conflicts with `--model`.
    static func modelEmbedsEffort(_ modelID: String) -> Bool {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let suffixes = ["-none", "-low", "-medium", "-high", "-xhigh", "-max"]
        if suffixes.contains(where: { lower.hasSuffix($0) }) {
            return true
        }
        return lower.contains("orchestrator")
    }

    static func parseModelsOutput(_ raw: String) -> [AgyCLIModelOption] {
        var out: [AgyCLIModelOption] = [AgyCLIModelOption(id: "", displayName: "Default (agy profile)")]
        var seen: Set<String> = [""]
        let normalized = raw.replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  !line.lowercased().contains("fetching available models"),
                  !line.lowercased().hasPrefix("fetching"),
                  !line.lowercased().hasPrefix("usage"),
                  !line.lowercased().hasPrefix("error") else { continue }
            // `agy models` prints either tab-separated or multi-space-aligned columns:
            //   gemini-4-neon-high            Gemini Neon (High)
            var id = ""
            var name = ""
            if let tabIdx = line.firstIndex(of: "\t") {
                id = String(line[..<tabIdx]).trimmingCharacters(in: .whitespaces)
                name = String(line[line.index(after: tabIdx)...]).trimmingCharacters(in: .whitespaces)
            } else if let spaceIdx = line.firstIndex(where: { $0 == " " }) {
                id = String(line[..<spaceIdx]).trimmingCharacters(in: .whitespaces)
                name = String(line[spaceIdx...]).trimmingCharacters(in: .whitespaces)
            } else {
                id = line
                name = line
            }
            guard !id.isEmpty,
                  id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil,
                  !seen.contains(id) else { continue }
            seen.insert(id)
            out.append(AgyCLIModelOption(id: id, displayName: name.isEmpty ? id : name))
        }
        return out.count > 1 ? out : fallbackModels
    }

    static func discoverModels() async -> [AgyCLIModelOption] {
        guard let bin = findBinary() else { return fallbackModels }
        return await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = bin
            proc.arguments = ["models"]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8) ?? ""
                return parseModelsOutput(text)
            } catch {
                return fallbackModels
            }
        }.value
    }

    struct ParsedStreamEvent {
        var conversationID: String? = nil
        var textDelta: String? = nil
        var thinkingDelta: String? = nil
        var finalResponse: String? = nil
        var errorMessage: String? = nil
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var durationSeconds: Double = 0
    }

    static func parseStreamLine(_ line: String) -> ParsedStreamEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        var ev = ParsedStreamEvent()
        let eventName = (json["event"] as? String) ?? ""
        if let cid = json["conversation_id"] as? String, !cid.isEmpty {
            ev.conversationID = cid
        }

        if eventName == "step_update", let su = json["step_update"] as? [String: Any] {
            if let cid = su["conversation_id"] as? String, !cid.isEmpty {
                ev.conversationID = cid
            }
            let stepType = (su["step_type"] as? String) ?? ""
            let state = (su["state"] as? String) ?? ""
            if let td = su["text_delta"] as? String, !td.isEmpty {
                ev.textDelta = td
            }
            if let th = su["thinking_delta"] as? String, !th.isEmpty {
                ev.thinkingDelta = th
            } else if !stepType.isEmpty && stepType != "user_input" && stepType != "agent_response" && state == "ACTIVE" {
                ev.thinkingDelta = "[\(stepType)] "
            }
            if let usage = su["usage"] as? [String: Any] {
                if let i = usage["input_tokens"] as? Int { ev.inputTokens = i }
                if let o = usage["output_tokens"] as? Int { ev.outputTokens = o }
            }
            if let dur = su["duration_seconds"] as? Double {
                ev.durationSeconds = dur
            }
        } else if eventName == "result", let res = json["result"] as? [String: Any] {
            if let cid = res["conversation_id"] as? String, !cid.isEmpty {
                ev.conversationID = cid
            }
            if let status = res["status"] as? String, status.uppercased() != "SUCCESS" {
                ev.errorMessage = (res["error"] as? String) ?? (res["response"] as? String) ?? "agy CLI ended with status \(status)"
            }
            if let resp = res["response"] as? String, !resp.isEmpty {
                ev.finalResponse = resp
            }
            if let usage = res["usage"] as? [String: Any] {
                if let i = usage["input_tokens"] as? Int { ev.inputTokens = i }
                if let o = usage["output_tokens"] as? Int { ev.outputTokens = o }
            }
            if let dur = res["duration_seconds"] as? Double {
                ev.durationSeconds = dur
            }
        } else if eventName == "error" || json["error"] != nil {
            if let errDict = json["error"] as? [String: Any], let m = errDict["message"] as? String {
                ev.errorMessage = m
            } else if let m = json["error"] as? String {
                ev.errorMessage = m
            } else if let m = json["message"] as? String {
                ev.errorMessage = m
            }
        }

        return ev
    }

    static func buildArguments(
        prompt: String,
        model: String,
        effort: AgyCLIEffort,
        mode: AgyCLIMode,
        conversationID: String?,
        addDirectory: URL?
    ) -> [String] {
        var args = [
            "--output-format", "stream-json",
            "--mode", mode.rawValue
        ]
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanModel.isEmpty {
            args.append(contentsOf: ["--model", cleanModel])
        }
        // Only pass --effort when the chosen model doesn't already embed an effort level
        // (otherwise `agy` errors with: `--model <id> conflicts with --effort=...`).
        if !modelEmbedsEffort(cleanModel) {
            args.append(contentsOf: ["--effort", effort.rawValue])
        }
        if let cid = conversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
            args.append(contentsOf: ["--conversation", cid])
        }
        if let dir = addDirectory {
            args.append(contentsOf: ["--add-dir", dir.path])
        }
        args.append("--print=\(prompt)")
        return args
    }

    static func generate(
        prompt: String,
        workingDirectory: URL,
        model: String,
        effort: AgyCLIEffort,
        mode: AgyCLIMode,
        conversationID: String?,
        callbacks: StreamCallbacks
    ) async throws -> (content: String, thinking: String, conversationID: String?, timings: [String: Any], interrupted: Bool) {
        guard let bin = findBinary() else {
            throw NSError(
                domain: "AgyCLIClient",
                code: 127,
                userInfo: [NSLocalizedDescriptionKey: "Antigravity CLI (`agy`) not found in ~/.local/bin, /usr/local/bin, or /opt/homebrew/bin."]
            )
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let args = buildArguments(
            prompt: prompt,
            model: model,
            effort: effort,
            mode: mode,
            conversationID: conversationID,
            addDirectory: workingDirectory
        )

        final class ProcessBox: @unchecked Sendable {
            let lock = NSLock()
            var process: Process?
            func set(_ p: Process?) {
                lock.lock()
                process = p
                lock.unlock()
            }
            func terminate() {
                lock.lock()
                let p = process
                lock.unlock()
                if let p, p.isRunning {
                    p.terminate()
                }
            }
        }
        let procBox = ProcessBox()

        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let proc = Process()
                proc.executableURL = bin
                proc.currentDirectoryURL = workingDirectory
                proc.arguments = args

                var env = ProcessInfo.processInfo.environment
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
                env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
                proc.environment = env

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                procBox.set(proc)
                try proc.run()

                var accumulatedContent = ""
                var accumulatedThinking = ""
                var discoveredConversationID = conversationID
                var finalResponseFallback: String? = nil
                var streamError: String? = nil
                var inputTokens = 0
                var outputTokens = 0
                var interrupted = false

                var lineBuffer = Data()
                let handle = outPipe.fileHandleForReading
                while true {
                    if Task.isCancelled {
                        interrupted = true
                        procBox.terminate()
                        break
                    }
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    lineBuffer.append(chunk)
                    while let nl = lineBuffer.firstIndex(of: 0x0A) {
                        let lineData = lineBuffer.subdata(in: 0..<nl)
                        lineBuffer.removeSubrange(0...nl)
                        guard let lineStr = String(data: lineData, encoding: .utf8), !lineStr.isEmpty else { continue }
                        if let parsed = parseStreamLine(lineStr) {
                            if let cid = parsed.conversationID { discoveredConversationID = cid }
                            if let td = parsed.textDelta {
                                accumulatedContent += td
                                callbacks.onContent?(td)
                            }
                            if let th = parsed.thinkingDelta {
                                accumulatedThinking += th
                                callbacks.onThinking?(th)
                            }
                            if let fr = parsed.finalResponse { finalResponseFallback = fr }
                            if let err = parsed.errorMessage { streamError = err }
                            if parsed.inputTokens > 0 { inputTokens = parsed.inputTokens }
                            if parsed.outputTokens > 0 { outputTokens = parsed.outputTokens }
                        }
                    }
                }
                if !lineBuffer.isEmpty, let tail = String(data: lineBuffer, encoding: .utf8),
                   let parsed = parseStreamLine(tail) {
                    if let cid = parsed.conversationID { discoveredConversationID = cid }
                    if let td = parsed.textDelta {
                        accumulatedContent += td
                        callbacks.onContent?(td)
                    }
                    if let fr = parsed.finalResponse { finalResponseFallback = fr }
                    if let err = parsed.errorMessage { streamError = err }
                    if parsed.inputTokens > 0 { inputTokens = parsed.inputTokens }
                    if parsed.outputTokens > 0 { outputTokens = parsed.outputTokens }
                }

                proc.waitUntilExit()
                procBox.set(nil)

                if interrupted || Task.isCancelled {
                    return (accumulatedContent.trimmingCharacters(in: .whitespacesAndNewlines), accumulatedThinking, discoveredConversationID, [:], true)
                }

                if accumulatedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let fallback = finalResponseFallback, !fallback.isEmpty {
                    accumulatedContent = fallback
                    callbacks.onContent?(fallback)
                }

                if let err = streamError, accumulatedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw NSError(domain: "AgyCLIClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "agy CLI error: \(err)"])
                }

                if proc.terminationStatus != 0 && accumulatedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    throw NSError(
                        domain: "AgyCLIClient",
                        code: Int(proc.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "agy CLI exited with status \(proc.terminationStatus)." : "agy CLI error: \(errText)"]
                    )
                }

                let elapsedSec = max(0.001, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0)
                let finalIn = inputTokens > 0 ? inputTokens : max(1, prompt.count / 4)
                let finalOut = outputTokens > 0 ? outputTokens : max(1, accumulatedContent.count / 4)
                let timings: [String: Any] = [
                    "prompt_n": finalIn,
                    "predicted_n": finalOut,
                    "predicted_ms": elapsedSec * 1000.0,
                    "predicted_per_second": Double(finalOut) / elapsedSec
                ]
                return (
                    accumulatedContent.trimmingCharacters(in: .whitespacesAndNewlines),
                    accumulatedThinking.trimmingCharacters(in: .whitespacesAndNewlines),
                    discoveredConversationID,
                    timings,
                    false
                )
            }.value
        } onCancel: {
            procBox.terminate()
        }
    }
}

private struct ExternalAPIConfigDisk: Codable {
    var keys: [String: String] = [:]
    var models: [String: String] = [:]
}

/// Persists External API keys and model choices privately in `~/Library/Application Support/Zigvee/api_keys.json` (0600).
@MainActor
final class ExternalAPISettingsStore: ObservableObject {
    @Published var geminiKey: String = ""
    @Published var openaiKey: String = ""
    @Published var claudeKey: String = ""

    @Published var geminiModel: String = ExternalAPIProvider.gemini.defaultModel
    @Published var openaiModel: String = ExternalAPIProvider.openai.defaultModel
    @Published var claudeModel: String = ExternalAPIProvider.claude.defaultModel

    let storageURL: URL
    let databaseURL: URL
    private let database: ZigveeDatabase?

    nonisolated static var defaultStorageURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("LocalAI/api_keys.json")
    }

    init(storageURL: URL = ExternalAPISettingsStore.defaultStorageURL, databaseURL: URL? = nil) {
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

    func apiKey(for provider: ExternalAPIProvider) -> String {
        switch provider {
        case .gemini: return geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        case .openai: return openaiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        case .claude: return claudeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func hasKey(for provider: ExternalAPIProvider) -> Bool {
        !apiKey(for: provider).isEmpty
    }

    func modelName(for provider: ExternalAPIProvider) -> String {
        let raw: String
        switch provider {
        case .gemini: raw = geminiModel
        case .openai: raw = openaiModel
        case .claude: raw = claudeModel
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? provider.defaultModel : trimmed
    }

    func setModelName(_ model: String, for provider: ExternalAPIProvider) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch provider {
        case .gemini: geminiModel = trimmed
        case .openai: openaiModel = trimmed
        case .claude: claudeModel = trimmed
        }
        save()
    }

    func save() {
        if let db = database {
            try? db.upsertAPIKey(
                provider: ExternalAPIProvider.gemini.rawValue,
                apiKey: apiKey(for: .gemini),
                selectedModel: modelName(for: .gemini)
            )
            try? db.upsertAPIKey(
                provider: ExternalAPIProvider.openai.rawValue,
                apiKey: apiKey(for: .openai),
                selectedModel: modelName(for: .openai)
            )
            try? db.upsertAPIKey(
                provider: ExternalAPIProvider.claude.rawValue,
                apiKey: apiKey(for: .claude),
                selectedModel: modelName(for: .claude)
            )
            return
        }
        let config = ExternalAPIConfigDisk(
            keys: [
                ExternalAPIProvider.gemini.rawValue: apiKey(for: .gemini),
                ExternalAPIProvider.openai.rawValue: apiKey(for: .openai),
                ExternalAPIProvider.claude.rawValue: apiKey(for: .claude)
            ],
            models: [
                ExternalAPIProvider.gemini.rawValue: modelName(for: .gemini),
                ExternalAPIProvider.openai.rawValue: modelName(for: .openai),
                ExternalAPIProvider.claude.rawValue: modelName(for: .claude)
            ]
        )
        do {
            let dir = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: storageURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        } catch {
            // Non-fatal persistence error
        }
    }

    func clearKey(for provider: ExternalAPIProvider) {
        switch provider {
        case .gemini: geminiKey = ""
        case .openai: openaiKey = ""
        case .claude: claudeKey = ""
        }
        save()
    }

    private func load() {
        if let db = database {
            let rows = db.listAPIKeys()
            if !rows.isEmpty {
                geminiKey = rows[ExternalAPIProvider.gemini.rawValue]?.apiKey ?? ""
                openaiKey = rows[ExternalAPIProvider.openai.rawValue]?.apiKey ?? ""
                claudeKey = rows[ExternalAPIProvider.claude.rawValue]?.apiKey ?? ""
                if let m = rows[ExternalAPIProvider.gemini.rawValue]?.selectedModel, !m.isEmpty { geminiModel = m }
                if let m = rows[ExternalAPIProvider.openai.rawValue]?.selectedModel, !m.isEmpty { openaiModel = m }
                if let m = rows[ExternalAPIProvider.claude.rawValue]?.selectedModel, !m.isEmpty { claudeModel = m }
                return
            }
        }
        // One-time migration from legacy api_keys.json
        guard let data = try? Data(contentsOf: storageURL),
              let cfg = try? JSONDecoder().decode(ExternalAPIConfigDisk.self, from: data) else {
            return
        }
        geminiKey = cfg.keys[ExternalAPIProvider.gemini.rawValue] ?? ""
        openaiKey = cfg.keys[ExternalAPIProvider.openai.rawValue] ?? ""
        claudeKey = cfg.keys[ExternalAPIProvider.claude.rawValue] ?? ""

        if let m = cfg.models[ExternalAPIProvider.gemini.rawValue], !m.isEmpty { geminiModel = m }
        if let m = cfg.models[ExternalAPIProvider.openai.rawValue], !m.isEmpty { openaiModel = m }
        if let m = cfg.models[ExternalAPIProvider.claude.rawValue], !m.isEmpty { claudeModel = m }
        save()
    }
}

/// Streaming REST API client for Google Gemini, OpenAI ChatGPT, and Anthropic Claude (with local tool-calling support).
enum ExternalAPIClient {
    static func generate(
        provider: ExternalAPIProvider,
        apiKey: String,
        model: String,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        topP: Double = 0.95,
        enableThinking: Bool = false,
        callbacks: StreamCallbacks
    ) async throws -> (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw NSError(
                domain: "ExternalAPIClient",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Missing \(provider.displayName) API key. Open Settings (⌘,) → External APIs to add your key."]
            )
        }

        switch provider {
        case .openai:
            return try await streamOpenAI(
                apiKey: trimmedKey,
                model: model,
                messages: messages,
                tools: tools,
                temperature: temperature,
                maxTokens: maxTokens,
                topP: topP,
                callbacks: callbacks
            )
        case .gemini:
            return try await streamGemini(
                apiKey: trimmedKey,
                model: model,
                messages: messages,
                tools: tools,
                temperature: temperature,
                maxTokens: maxTokens,
                topP: topP,
                enableThinking: enableThinking,
                callbacks: callbacks
            )
        case .claude:
            return try await streamAnthropic(
                apiKey: trimmedKey,
                model: model,
                messages: messages,
                tools: tools,
                temperature: temperature,
                maxTokens: maxTokens,
                topP: topP,
                callbacks: callbacks
            )
        }
    }

    // MARK: - Payload Builders (Pure & Unit-Testable)

    static func buildOpenAIPayload(
        model: String,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        topP: Double = 0.95
    ) -> [String: Any] {
        let formattedMessages: [[String: Any]] = messages.map { msg in
            var clean = msg
            if let images = clean.removeValue(forKey: "image_attachments") as? [[String: Any]],
               !images.isEmpty,
               (clean["role"] as? String) == "user" {
                var contentParts: [[String: Any]] = []
                if let text = clean["content"] as? String, !text.isEmpty {
                    contentParts.append(["type": "text", "text": text])
                }
                for img in images {
                    if let mime = img["mime_type"] as? String, let b64 = img["base64"] as? String {
                        contentParts.append([
                            "type": "image_url",
                            "image_url": ["url": "data:\(mime);base64,\(b64)"]
                        ])
                    }
                }
                clean["content"] = contentParts
            }
            return clean
        }

        var payload: [String: Any] = [
            "model": model,
            "messages": formattedMessages,
            "stream": true,
            "stream_options": ["include_usage": true]
        ]
        let lower = model.lowercased()
        let isReasoningModel = lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4")
        if isReasoningModel {
            payload["max_completion_tokens"] = maxTokens
        } else {
            payload["max_tokens"] = maxTokens
            payload["temperature"] = temperature
            payload["top_p"] = topP
        }
        if let tools, !tools.isEmpty {
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        }
        return payload
    }

    static func buildGeminiPayload(
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        topP: Double = 0.95,
        enableThinking: Bool = true
    ) -> [String: Any] {
        var systemParts: [String] = []
        var contents: [[String: Any]] = []
        var toolNamesByCallID: [String: String] = [:]

        for msg in messages {
            let role = (msg["role"] as? String) ?? ""
            let text = (msg["content"] as? String) ?? ""

            if role == "system" {
                if !text.isEmpty { systemParts.append(text) }
                continue
            }

            if role == "user" {
                var userParts: [[String: Any]] = []
                if !text.isEmpty {
                    userParts.append(["text": text])
                }
                if let images = msg["image_attachments"] as? [[String: Any]] {
                    for img in images {
                        if let mime = img["mime_type"] as? String, let b64 = img["base64"] as? String {
                            userParts.append([
                                "inlineData": [
                                    "mimeType": mime,
                                    "data": b64
                                ]
                            ])
                        }
                    }
                }
                if userParts.isEmpty {
                    userParts.append(["text": ""])
                }
                contents.append([
                    "role": "user",
                    "parts": userParts
                ])
            } else if role == "assistant" {
                var parts: [[String: Any]] = []
                if !text.isEmpty {
                    parts.append(["text": text])
                }
                if let toolCalls = msg["tool_calls"] as? [[String: Any]] {
                    for tc in toolCalls {
                        let callID = (tc["id"] as? String) ?? ""
                        let fn = (tc["function"] as? [String: Any]) ?? [:]
                        let name = (fn["name"] as? String) ?? ""
                        let argsStr = (fn["arguments"] as? String) ?? "{}"
                        if !callID.isEmpty && !name.isEmpty {
                            toolNamesByCallID[callID] = name
                        }
                        let argsObj: [String: Any]
                        if let d = argsStr.data(using: .utf8),
                           let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                            argsObj = parsed
                        } else {
                            argsObj = [:]
                        }
                        if !name.isEmpty {
                            var fcPart: [String: Any] = [
                                "functionCall": [
                                    "name": name,
                                    "args": argsObj
                                ]
                            ]
                            if let sig = tc["thought_signature"] as? String, !sig.isEmpty {
                                fcPart["thoughtSignature"] = sig
                            }
                            parts.append(fcPart)
                        }
                    }
                }
                if !parts.isEmpty {
                    contents.append(["role": "model", "parts": parts])
                }
            } else if role == "tool" {
                let callID = (msg["tool_call_id"] as? String) ?? ""
                let name = toolNamesByCallID[callID] ?? "tool"
                let responseObj: [String: Any]
                if let d = text.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    responseObj = parsed
                } else {
                    responseObj = ["output": text]
                }
                let part: [String: Any] = [
                    "functionResponse": [
                        "name": name,
                        "response": responseObj
                    ]
                ]
                contents.append(["role": "user", "parts": [part]])
            }
        }

        var genConfig: [String: Any] = [
            "temperature": temperature,
            "topP": topP,
            "maxOutputTokens": maxTokens
        ]
        if !enableThinking {
            genConfig["thinkingConfig"] = ["thinkingBudget": 0]
        }

        var payload: [String: Any] = [
            "contents": contents,
            "generationConfig": genConfig
        ]

        if !systemParts.isEmpty {
            payload["systemInstruction"] = [
                "parts": [["text": systemParts.joined(separator: "\n\n")]]
            ]
        }

        if let tools, !tools.isEmpty {
            let declarations: [[String: Any]] = tools.compactMap { tool in
                guard let fn = tool["function"] as? [String: Any],
                      let name = fn["name"] as? String else { return nil }
                var decl: [String: Any] = [
                    "name": name,
                    "description": (fn["description"] as? String) ?? ""
                ]
                if let params = fn["parameters"] as? [String: Any] {
                    decl["parameters"] = params
                }
                return decl
            }
            if !declarations.isEmpty {
                payload["tools"] = [["functionDeclarations": declarations]]
            }
        }

        return payload
    }

    static func buildAnthropicPayload(
        model: String,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        topP: Double = 0.95
    ) -> [String: Any] {
        var systemParts: [String] = []
        var anthropicMessages: [[String: Any]] = []

        for msg in messages {
            let role = (msg["role"] as? String) ?? ""
            let text = (msg["content"] as? String) ?? ""

            if role == "system" {
                if !text.isEmpty { systemParts.append(text) }
                continue
            }

            if role == "user" {
                if let images = msg["image_attachments"] as? [[String: Any]], !images.isEmpty {
                    var blocks: [[String: Any]] = []
                    for img in images {
                        if let mime = img["mime_type"] as? String, let b64 = img["base64"] as? String {
                            blocks.append([
                                "type": "image",
                                "source": [
                                    "type": "base64",
                                    "media_type": mime,
                                    "data": b64
                                ]
                            ])
                        }
                    }
                    if !text.isEmpty {
                        blocks.append(["type": "text", "text": text])
                    }
                    anthropicMessages.append(["role": "user", "content": blocks])
                } else {
                    anthropicMessages.append([
                        "role": "user",
                        "content": text
                    ])
                }
            } else if role == "assistant" {
                var blocks: [[String: Any]] = []
                if !text.isEmpty {
                    blocks.append(["type": "text", "text": text])
                }
                if let toolCalls = msg["tool_calls"] as? [[String: Any]] {
                    for tc in toolCalls {
                        let callID = (tc["id"] as? String) ?? "tool_\(UUID().uuidString.prefix(8))"
                        let fn = (tc["function"] as? [String: Any]) ?? [:]
                        let name = (fn["name"] as? String) ?? ""
                        let argsStr = (fn["arguments"] as? String) ?? "{}"
                        let inputObj: [String: Any]
                        if let d = argsStr.data(using: .utf8),
                           let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                            inputObj = parsed
                        } else {
                            inputObj = [:]
                        }
                        if !name.isEmpty {
                            blocks.append([
                                "type": "tool_use",
                                "id": callID,
                                "name": name,
                                "input": inputObj
                            ])
                        }
                    }
                }
                if !blocks.isEmpty {
                    anthropicMessages.append(["role": "assistant", "content": blocks])
                }
            } else if role == "tool" {
                let callID = (msg["tool_call_id"] as? String) ?? ""
                let block: [String: Any] = [
                    "type": "tool_result",
                    "tool_use_id": callID,
                    "content": text
                ]
                // Merge consecutive tool_result blocks into a single user message as required by Anthropic API
                if let last = anthropicMessages.last,
                   (last["role"] as? String) == "user",
                   var existingBlocks = last["content"] as? [[String: Any]],
                   existingBlocks.first?["type"] as? String == "tool_result" {
                    existingBlocks.append(block)
                    anthropicMessages[anthropicMessages.count - 1]["content"] = existingBlocks
                } else {
                    anthropicMessages.append(["role": "user", "content": [block]])
                }
            }
        }

        var payload: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "temperature": temperature,
            "stream": true,
            "messages": anthropicMessages
        ]

        if !systemParts.isEmpty {
            payload["system"] = systemParts.joined(separator: "\n\n")
        }

        if let tools, !tools.isEmpty {
            let claudeTools: [[String: Any]] = tools.compactMap { tool in
                guard let fn = tool["function"] as? [String: Any],
                      let name = fn["name"] as? String else { return nil }
                let schema = (fn["parameters"] as? [String: Any]) ?? ["type": "object", "properties": [:]]
                return [
                    "name": name,
                    "description": (fn["description"] as? String) ?? "",
                    "input_schema": schema
                ]
            }
            if !claudeTools.isEmpty {
                payload["tools"] = claudeTools
            }
        }

        return payload
    }

    // MARK: - OpenAI ChatGPT Streaming

    private static func streamOpenAI(
        apiKey: String,
        model: String,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        topP: Double,
        callbacks: StreamCallbacks
    ) async throws -> (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let url = URL(string: "https://api.openai.com/v1/chat/completions")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let payload = buildOpenAIPayload(
            model: model,
            messages: messages,
            tools: tools,
            temperature: temperature,
            maxTokens: maxTokens,
            topP: topP
        )
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        try await validateHTTP(response: response, bytes: bytes, providerName: "OpenAI ChatGPT")

        var content = ""
        var thinking = ""
        var toolCallsByIdx: [Int: ToolCallItem] = [:]
        var promptTokens = 0
        var completionTokens = 0
        var interrupted = false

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
                        id: "call_\(idx)_\(UUID().uuidString.prefix(6))",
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

        let sortedCalls = toolCallsByIdx.keys.sorted().compactMap { toolCallsByIdx[$0] }.filter { !$0.name.isEmpty }
        let timings = makeCloudTimings(
            t0: t0,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            messages: messages,
            outputChars: content.count + thinking.count
        )
        return (content, thinking, sortedCalls, timings, interrupted)
    }

    // MARK: - Google Gemini Streaming

    private static func streamGemini(
        apiKey: String,
        model: String,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        topP: Double,
        enableThinking: Bool,
        callbacks: StreamCallbacks
    ) async throws -> (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):streamGenerateContent?alt=sse")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let canDisableThinking = model.lowercased().contains("2.5-flash")
        let payload = buildGeminiPayload(
            messages: messages,
            tools: tools,
            temperature: temperature,
            maxTokens: maxTokens,
            topP: topP,
            enableThinking: canDisableThinking ? enableThinking : true
        )
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        try await validateHTTP(response: response, bytes: bytes, providerName: "Google Gemini")

        var content = ""
        var thinking = ""
        var toolCalls: [ToolCallItem] = []
        var promptTokens = 0
        var completionTokens = 0
        var interrupted = false

        for try await line in bytes.lines {
            if Task.isCancelled {
                interrupted = true
                break
            }
            guard line.hasPrefix("data:") else { continue }
            let dataStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let data = dataStr.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            if let usage = json["usageMetadata"] as? [String: Any] {
                if let p = usage["promptTokenCount"] as? Int { promptTokens = p }
                let cand = (usage["candidatesTokenCount"] as? Int) ?? 0
                let thoughts = (usage["thoughtsTokenCount"] as? Int) ?? 0
                if cand + thoughts > 0 {
                    completionTokens = cand + thoughts
                } else if let total = usage["totalTokenCount"] as? Int, total > promptTokens {
                    completionTokens = total - promptTokens
                }
            }

            guard let candidates = json["candidates"] as? [[String: Any]],
                  let contentObj = candidates.first?["content"] as? [String: Any],
                  let parts = contentObj["parts"] as? [[String: Any]] else {
                continue
            }

            for part in parts {
                if let text = part["text"] as? String, !text.isEmpty {
                    let isThought = (part["thought"] as? Bool) ?? false
                    if isThought {
                        thinking += text
                        callbacks.onThinking?(text)
                    } else {
                        content += text
                        callbacks.onContent?(text)
                    }
                } else if let fnCall = part["functionCall"] as? [String: Any],
                          let name = fnCall["name"] as? String, !name.isEmpty {
                    let argsObj = fnCall["args"] ?? [:]
                    let argsStr: String
                    if let d = try? JSONSerialization.data(withJSONObject: argsObj),
                       let s = String(data: d, encoding: .utf8) {
                        argsStr = s
                    } else {
                        argsStr = "{}"
                    }
                    let thoughtSig = (part["thoughtSignature"] as? String) ?? (part["thought_signature"] as? String)
                    let callID = (fnCall["id"] as? String) ?? "gemini_\(UUID().uuidString.prefix(8))"
                    toolCalls.append(ToolCallItem(
                        id: callID,
                        type: "function",
                        name: name,
                        arguments: argsStr,
                        thoughtSignature: thoughtSig
                    ))
                }
            }
        }

        let timings = makeCloudTimings(
            t0: t0,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            messages: messages,
            outputChars: content.count + thinking.count
        )
        return (content, thinking, toolCalls, timings, interrupted)
    }

    // MARK: - Anthropic Claude Streaming

    private static func streamAnthropic(
        apiKey: String,
        model: String,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        topP: Double,
        callbacks: StreamCallbacks
    ) async throws -> (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let payload = buildAnthropicPayload(
            model: model,
            messages: messages,
            tools: tools,
            temperature: temperature,
            maxTokens: maxTokens,
            topP: topP
        )
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        try await validateHTTP(response: response, bytes: bytes, providerName: "Anthropic Claude")

        var content = ""
        var thinking = ""
        var toolCalls: [ToolCallItem] = []
        var activeTool: ToolCallItem?
        var promptTokens = 0
        var completionTokens = 0
        var interrupted = false

        for try await line in bytes.lines {
            if Task.isCancelled {
                interrupted = true
                break
            }
            guard line.hasPrefix("data:") else { continue }
            let dataStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let data = dataStr.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let eventType = json["type"] as? String else {
                continue
            }

            switch eventType {
            case "message_start":
                if let msgObj = json["message"] as? [String: Any],
                   let usage = msgObj["usage"] as? [String: Any],
                   let inp = usage["input_tokens"] as? Int {
                    promptTokens = inp
                }
            case "message_delta":
                if let usage = json["usage"] as? [String: Any],
                   let out = usage["output_tokens"] as? Int {
                    completionTokens = out
                }
            case "content_block_start":
                if let block = json["content_block"] as? [String: Any],
                   (block["type"] as? String) == "tool_use" {
                    let id = (block["id"] as? String) ?? "claude_\(UUID().uuidString.prefix(8))"
                    let name = (block["name"] as? String) ?? ""
                    activeTool = ToolCallItem(id: id, type: "function", name: name, arguments: "")
                }
            case "content_block_delta":
                guard let delta = json["delta"] as? [String: Any],
                      let deltaType = delta["type"] as? String else { continue }
                if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                    content += text
                    callbacks.onContent?(text)
                } else if deltaType == "thinking_delta", let t = delta["thinking"] as? String, !t.isEmpty {
                    thinking += t
                    callbacks.onThinking?(t)
                } else if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
                    activeTool?.arguments += partial
                }
            case "content_block_stop":
                if var finished = activeTool {
                    if finished.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finished.arguments = "{}"
                    }
                    if !finished.name.isEmpty {
                        toolCalls.append(finished)
                    }
                    activeTool = nil
                }
            case "error":
                let errMsg = (json["error"] as? [String: Any])?["message"] as? String ?? "Anthropic stream error."
                throw NSError(domain: "ExternalAPIClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Claude error: \(errMsg)"])
            default:
                break
            }
        }

        let timings = makeCloudTimings(
            t0: t0,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            messages: messages,
            outputChars: content.count + thinking.count
        )
        return (content, thinking, toolCalls, timings, interrupted)
    }

    // MARK: - Helpers

    private static func validateHTTP(response: URLResponse, bytes: URLSession.AsyncBytes, providerName: String) async throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            var errData = Data()
            for try await b in bytes {
                errData.append(b)
                if errData.count > 4096 { break }
            }
            let body = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = extractErrorMessage(from: errData) ?? (body.isEmpty ? "HTTP \(http.statusCode)" : body)
            throw NSError(
                domain: "ExternalAPIClient",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "\(providerName) API error (HTTP \(http.statusCode)): \(detail)"]
            )
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
            return msg
        }
        if let msg = obj["message"] as? String {
            return msg
        }
        return nil
    }

    private static func estimatePromptTokens(for messages: [[String: Any]]) -> Int {
        var chars = 0
        for m in messages {
            if let s = m["content"] as? String {
                chars += s.count
            }
        }
        return max(1, chars / 4)
    }

    private static func makeCloudTimings(
        t0: UInt64,
        promptTokens: Int,
        completionTokens: Int,
        messages: [[String: Any]],
        outputChars: Int
    ) -> [String: Any] {
        let elapsedSec = max(0.001, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0)
        let finalPrompt = promptTokens > 0 ? promptTokens : estimatePromptTokens(for: messages)
        let finalOut = completionTokens > 0 ? completionTokens : max(1, outputChars / 4)
        return [
            "prompt_n": finalPrompt,
            "predicted_n": finalOut,
            "predicted_ms": elapsedSec * 1000.0,
            "predicted_per_second": Double(finalOut) / elapsedSec
        ]
    }
}
