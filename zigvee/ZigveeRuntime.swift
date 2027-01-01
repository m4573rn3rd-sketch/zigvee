import Foundation

// MARK: - Zigvee Runtime: one shared JEPA world model + Hot-Swap coordinator per zigvee.db
//
// Every surface (CLI chat, macOS app, desktop backend, MCP server, RAG, tools, AutoLoop) goes through this
// type instead of constructing its own `JEPAEngine` / `HotCodeSwapCoordinator`, so what one surface learns
// or loads is visible to the others, including across processes sharing the same `zigvee.db`.
//
// Hot module naming conventions (Swift modules exporting `zigvee_module_invoke`):
//   tool_<name>  Adds a chat tool called <name>, or replaces the built-in of that name.
//                  action "describe" -> {"description": "...", "parameters": {JSON schema}}
//                  action "execute"  -> payload is the tool arguments JSON; returns the tool result.
//   hook_chat    action "before_prompt" -> may return {"context": "..."} appended to the outgoing user turn.
//                  action "after_reply"   -> observes {"prompt", "reply"}; output is ignored.
//   hook_rag     action "rank" -> {"query", "hits": [...]} and may return {"order": [indexes]}.

final class ZigveeRuntime: @unchecked Sendable {
    static let toolPrefix = "tool_"
    static let chatHook = "hook_chat"
    static let ragHook = "hook_rag"
    static let episodeTag = "auto"
    static let maxAutoEpisodes = 2000
    private static let settingsNamespace = "runtime"

    let database: ZigveeDatabase
    let jepa: JEPAEngine
    let hotSwap: HotCodeSwapCoordinator

    private let lock = NSLock()
    private var lastSync = Date.distantPast
    private var describeCache: [String: [String: Any]] = [:] // keyed by "<module>@<sha256>"
    private var observationsSincePrune = 0

    // MARK: Registry

    private static let registryLock = NSLock()
    private static var registry: [String: ZigveeRuntime] = [:]
    private static var activeRuntime: ZigveeRuntime?
    /// Safe mode (`--no-hot-modules` / `ZIGVEE_NO_HOT_MODULES=1`): never load saved modules, so one that
    /// crashes at startup can always be removed.
    private static var safeModeFlag = false

    static var safeMode: Bool {
        get {
            registryLock.lock(); defer { registryLock.unlock() }
            let env = ProcessInfo.processInfo.environment["ZIGVEE_NO_HOT_MODULES"] ?? ""
            return safeModeFlag || env == "1"
        }
        set {
            registryLock.lock(); defer { registryLock.unlock() }
            safeModeFlag = newValue
        }
    }

    /// Returns the runtime for a database, creating it on first use. A different explicit `storageDir` replaces it.
    static func shared(database: ZigveeDatabase, storageDir: URL? = nil) -> ZigveeRuntime {
        let key = database.databaseURL.path
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = registry[key], existing.database === database,
           storageDir == nil || existing.hotSwap.storageDir.path == storageDir?.standardizedFileURL.path {
            return existing
        }
        let created = ZigveeRuntime(database: database, storageDir: storageDir)
        registry[key] = created
        return created
    }

    /// Looks up a runtime without creating one, so helpers like `LocalRAG.search` never open a database as a side effect.
    static func existing(databaseURL: URL) -> ZigveeRuntime? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return registry[databaseURL.standardizedFileURL.path]
    }

    /// The runtime of the running app/CLI (set by `activate`), used where no database is in scope.
    static var active: ZigveeRuntime? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return activeRuntime
    }

    /// Makes this process's runtime available everywhere and restores saved hot modules.
    @discardableResult
    static func activate(databaseURL: URL = ZigveeDatabase.defaultDatabaseURL, storageDir: URL? = nil) -> ZigveeRuntime? {
        guard let db = try? ZigveeDatabase.shared(at: databaseURL) else { return nil }
        let runtime = shared(database: db, storageDir: storageDir)
        registryLock.lock()
        activeRuntime = runtime
        registryLock.unlock()
        runtime.sync(force: true)
        return runtime
    }

    init(database: ZigveeDatabase, storageDir: URL? = nil) {
        self.database = database
        self.jepa = JEPAEngine(database: database)
        self.hotSwap = HotCodeSwapCoordinator(
            storageDir: storageDir ?? HotSwapRuntimeInfo.defaultStorageDir(),
            database: database
        )
    }

    // MARK: Settings & cross-process sync

    var jepaEnabled: Bool {
        get { database.getKV(namespace: Self.settingsNamespace, key: "jepa_enabled") != "false" }
        set { try? database.setKV(namespace: Self.settingsNamespace, key: "jepa_enabled", json: newValue ? "true" : "false") }
    }

    /// Picks up modules and JEPA weights changed by other Zigvee processes (at most every 2 seconds).
    func sync(force: Bool = false) {
        lock.lock()
        let due = force || Date().timeIntervalSince(lastSync) >= 2
        if due { lastSync = Date() }
        lock.unlock()
        guard due else { return }
        if !Self.safeMode { hotSwap.moduleManager.syncFromDatabase() }
        jepa.refreshIfNewer()
    }

    // MARK: Hot tools

    private func currentSHA(_ module: String) -> String? { hotSwap.moduleManager.currentVersion(name: module)?.sha256 }

    /// OpenAI-style schemas for tools contributed by `tool_*` modules (built-in names keep their built-in schema).
    func hotToolSchemas() -> [[String: Any]] {
        sync()
        let builtIn = LocalTools.builtInNames
        return hotSwap.moduleManager.loadedModuleNames().compactMap { module in
            guard module.hasPrefix(Self.toolPrefix) else { return nil }
            let name = String(module.dropFirst(Self.toolPrefix.count))
            guard !name.isEmpty, !builtIn.contains(name) else { return nil }
            let info = describe(module)
            return [
                "type": "function",
                "function": [
                    "name": name,
                    "description": (info["description"] as? String) ?? "Hot-loaded Zigvee tool '\(name)'.",
                    "parameters": (info["parameters"] as? [String: Any])
                        ?? ["type": "object", "properties": [String: Any](), "required": [String]()]
                ] as [String: Any]
            ]
        }
    }

    private func describe(_ module: String) -> [String: Any] {
        let key = "\(module)@\(currentSHA(module) ?? "")"
        lock.lock()
        let cached = describeCache[key]
        lock.unlock()
        if let cached { return cached }
        let info = invokeJSON(module: module, action: "describe", payload: [:]) ?? [:]
        lock.lock()
        describeCache[key] = info
        lock.unlock()
        return info
    }

    func hotToolVersion(_ name: String) -> String? {
        sync()
        return hotSwap.moduleManager.currentVersion(name: Self.toolPrefix + name)?.version
    }

    /// Runs `tool_<name>` when loaded; nil means "no hot version, use the built-in".
    func runHotTool(name: String, args: [String: Any]) -> (result: String, summary: String)? {
        guard let version = hotToolVersion(name) else { return nil }
        do {
            let res = try hotSwap.moduleManager.invokeModule(
                name: Self.toolPrefix + name, action: "execute", payload: LocalTools.jsonString(args)
            )
            let output = (res["output"] as? String) ?? ""
            let failed = LocalTools.isErrorResult(output, summary: "")
            return (LocalTools.truncate(output), "\(failed ? "error: " : "")\(name) via hot module v\(version)")
        } catch HotSwapError.moduleNotFound {
            return nil
        } catch {
            return (LocalTools.jsonString(["error": error.localizedDescription]), "error: hot module \(name) failed")
        }
    }

    private func invokeJSON(module: String, action: String, payload: [String: Any]) -> [String: Any]? {
        guard let res = try? hotSwap.moduleManager.invokeModule(name: module, action: action, payload: LocalTools.jsonString(payload)),
              let data = (res["output"] as? String)?.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: Chat turns

    /// Adds relevant past tool experience and `hook_chat` context to the outgoing user turn.
    /// Text goes on the user turn, not the system prompt, so llama.cpp's cached prompt prefix stays valid.
    /// Past experience is never sent to a remote model.
    func prepareTurn(prompt: String, isRemote: Bool) -> String {
        sync()
        var extra: [String] = []
        if jepaEnabled, !isRemote, let block = experienceBlock(for: prompt) { extra.append(block) }
        if currentSHA(Self.chatHook) != nil,
           let out = invokeJSON(module: Self.chatHook, action: "before_prompt", payload: ["prompt": prompt, "is_remote": isRemote]),
           let context = (out["context"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !context.isEmpty {
            extra.append(String(context.prefix(2000)))
        }
        return extra.isEmpty ? prompt : prompt + "\n\n" + extra.joined(separator: "\n\n")
    }

    func experienceBlock(for prompt: String, minimumSimilarity: Double = 0.55, limit: Int = 3) -> String? {
        guard let found = try? jepa.searchMemories(query: prompt, limit: 12),
              let memories = found["memories"] as? [[String: Any]] else { return nil }
        let lines = memories.compactMap { m -> String? in
            guard ((m["similarity"] as? Double) ?? 0) >= minimumSimilarity,
                  ((m["tags"] as? String) ?? "").split(separator: ",").contains("tool"),
                  let action = m["action"] as? String, !action.isEmpty else { return nil }
            let worked = ((m["reward"] as? Double) ?? 0) > 0
            return "- \(action) \(worked ? "worked" : "failed"): \((m["outcome"] as? String) ?? "")"
        }
        guard !lines.isEmpty else { return nil }
        return "[Past tool results for similar requests, for reference only]\n" + lines.prefix(limit).joined(separator: "\n")
    }

    /// Scores a finished reply against its prompt and notifies `hook_chat`. Returns an alignment in 0...1.
    /// This is a relatedness signal from a small text encoder, not a fact check.
    @discardableResult
    func finishTurn(prompt: String, reply: String) -> Double? {
        guard !prompt.isEmpty, !reply.isEmpty else { return nil }
        if hotSwap.moduleManager.currentVersion(name: Self.chatHook) != nil {
            _ = try? hotSwap.moduleManager.invokeModule(
                name: Self.chatHook, action: "after_reply", payload: LocalTools.jsonString(["prompt": prompt, "reply": reply])
            )
        }
        guard jepaEnabled else { return nil }
        pruneOccasionally()
        let critic = try? jepa.evaluateCritic(context: String(prompt.prefix(4000)), candidate: String(reply.prefix(4000)))
        return critic?["confidence"] as? Double
    }

    /// Records one tool call as a (state, action, outcome, reward) episode. Tool output itself is not stored.
    func recordTool(prompt: String, name: String, args: [String: Any], summary: String, isError: Bool) {
        let detail = ["command", "path", "query", "topic", "prompt"].compactMap { args[$0] as? String }.first ?? ""
        let action = detail.isEmpty ? name : "\(name) \(detail.replacingOccurrences(of: "\n", with: " ").prefix(160))"
        recordEpisode(state: prompt, action: action, outcome: summary, reward: isError ? -1 : 1, tags: ["tool", name])
    }

    func recordEpisode(state: String, action: String, outcome: String, reward: Double, tags: [String]) {
        guard jepaEnabled, !state.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        _ = try? jepa.storeMemory(
            state: String(state.prefix(1000)), action: action, outcome: String(outcome.prefix(300)),
            reward: reward, tags: [Self.episodeTag] + tags
        )
        pruneOccasionally()
    }

    private func pruneOccasionally() {
        lock.lock()
        observationsSincePrune += 1
        let due = observationsSincePrune >= 50
        if due { observationsSincePrune = 0 }
        lock.unlock()
        if due { database.pruneJEPAHistory(autoTag: Self.episodeTag, keep: Self.maxAutoEpisodes) }
    }

    /// Whether a model endpoint is off this machine and off the private network.
    static func isRemoteEndpoint(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return true }
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") { return false }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, host.split(separator: ".").count == 4 else { return true }
        switch (parts[0], parts[1]) {
        case (127, _), (10, _), (192, 168): return false
        case (172, 16...31): return false
        default: return true
        }
    }

    // MARK: RAG

    /// Blends BM25 order with JEPA similarity, then lets `hook_rag` reorder. BM25 dominates by design.
    func rerank(query: String, hits: [RAGSearchHit], limit: Int) -> [RAGSearchHit] {
        guard hits.count > 1 else { return hits }
        var ordered = hits
        if jepaEnabled, let sims = jepa.similarities(query: query, candidates: hits.map { "\($0.title) \($0.content)" }) {
            let count = Double(hits.count)
            let scored = hits.enumerated().map { i, hit in
                (hit: hit, index: i, score: 0.75 * (1 - Double(i) / count) + 0.25 * max(0, sims[i]))
            }
            ordered = scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }.map(\.hit)
        }
        if currentSHA(Self.ragHook) != nil,
           let out = invokeJSON(module: Self.ragHook, action: "rank", payload: ["query": query, "hits": ordered.map { $0.toJSON() }]),
           let order = out["order"] as? [Int] {
            var seen = Set<Int>()
            let picked = order.filter { ordered.indices.contains($0) && seen.insert($0).inserted }
            ordered = picked.map { ordered[$0] } + ordered.indices.filter { !seen.contains($0) }.map { ordered[$0] }
        }
        return Array(ordered.prefix(limit))
    }

    // MARK: Commands shared by the CLI, desktop API and MCP server

    /// Loads a `.swift` source file (compiled on the spot) or a prebuilt `.dylib`/`.so`.
    func loadModule(name: String, file: URL) throws -> [String: Any] {
        if file.pathExtension.lowercased() == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            return try hotSwap.moduleManager.compileAndLoadModule(name: name, swiftSource: source, autoPurgeOld: true)
        }
        return try hotSwap.moduleManager.loadModule(name: name, libraryPath: file.path, autoPurgeOld: true)
    }

    func summary() -> [String: Any] {
        sync()
        let status = jepa.statusSnapshot()
        return [
            "jepa_enabled": jepaEnabled,
            "safe_mode": Self.safeMode,
            "training_steps": status["training_steps"] ?? 0,
            "memory_episodes": status["memory_episodes"] ?? 0,
            "collapse_diagnostics": status["collapse_diagnostics"] ?? [String: Any](),
            "recent_evals": status["recent_evals"] ?? [Any](),
            "modules": hotSwap.moduleManager.inspectModules(),
            "module_issues": hotSwap.moduleManager.syncIssues(),
            "swiftc_available": HotSwapRuntimeInfo.findSwiftc() != nil
        ]
    }

    func summaryText() -> String {
        let info = summary()
        var lines = [
            "JEPA: \(jepaEnabled ? "on" : "off")  training steps: \(info["training_steps"] ?? 0)  episodes: \(info["memory_episodes"] ?? 0)",
            "Hot modules:\(Self.safeMode ? " not loaded (safe mode)" : "")"
        ]
        let modules = (info["modules"] as? [[String: Any]]) ?? []
        for m in modules {
            let current = (m["current"] as? [String: Any]) ?? [:]
            lines.append("  \(m["name"] ?? "")  v\(current["version"] ?? "?")  calls: \(current["total_calls"] ?? 0)")
        }
        if modules.isEmpty { lines.append("  none") }
        for issue in hotSwap.moduleManager.syncIssues() { lines.append("  not loaded: \(issue)") }
        return lines.joined(separator: "\n")
    }

    static func learnText(_ res: [String: Any]) -> String {
        if let reason = res["reason"] as? String { return "JEPA: \(reason)" }
        let outcome = (res["accepted"] as? Bool) == true ? "kept" : "no improvement, discarded"
        let ep = (res["episodes"] as? Int) ?? 0
        let before = String(format: "%.4f", (res["margin_before"] as? Double) ?? 0)
        let after = String(format: "%.4f", (res["margin_after"] as? Double) ?? 0)
        return "JEPA learned from \(ep) episodes: held-out margin \(before) -> \(after) (\(outcome))"
    }
}
