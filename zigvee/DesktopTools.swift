// DesktopTools.swift — local tool calling, storage locations, token ledger, tool log and workspace state for the
// desktop GUI (`zigvee --gui`). Ported from ZigveeGUI/ChatViewModel.swift and HistoryAndTransfer.swift.
//
// Tool flow: the window sends `tools: true` with a chat request, the model answers with tool calls, the window asks the
// user (Allow Once / Always Allow / Deny) and only then posts the call to `tools/execute`, which needs the per-launch
// session key on top of the usual loopback guard. The backend never runs a tool on its own.
import Dispatch
import Foundation

/// Save folders the user can change under Settings → Storage. Empty means the default location.
enum StorageLocation {
    static let keys: Set<String> = ["memoryDirectory", "mediaDirectory", "chatsDirectory", "modelsDirectory", "imageModelsDirectory", "musicModelsDirectory", "workingDirectory"]
    static let titles: [(key: String, title: String)] = [
        ("modelsDirectory", "LLM models (.gguf)"),
        ("imageModelsDirectory", "Image models (.gguf / .safetensors)"),
        ("musicModelsDirectory", "Music models (.gguf)"),
        ("mediaDirectory", "Generated media"),
        ("memoryDirectory", "Markdown memory (.md)"),
        ("chatsDirectory", "Chat history"),
        ("workingDirectory", "Working folder (local tools)")
    ]

    static func isAbsolute(_ path: String) -> Bool {
        #if os(Windows)
        return path.range(of: #"^([A-Za-z]:[\\/]|\\\\)"#, options: .regularExpression) != nil
        #else
        return path.hasPrefix("/")
        #endif
    }

    /// Returns the cleaned path (creating the folder), "" for "use the default", or throws with a readable reason.
    static func validate(_ raw: String) throws -> String {
        let path = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'\" \t\r\n"))
        if path.isEmpty { return "" }
        guard isAbsolute(path) || path.hasPrefix("~") else {
            throw StudioError(message: "Enter a full folder path, for example \(DesktopLauncher.nativePath(FileManager.default.homeDirectoryForCurrentUser)).")
        }
        let url = expandPath(path)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw StudioError(message: "\(path) is a file, not a folder.") }
        } else {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                throw StudioError(message: "Could not create \(path): \(error.localizedDescription)")
            }
        }
        return DesktopLauncher.nativePath(url)
    }
}

extension DesktopApp {
    var workingDirectory: URL { customDirectory("workingDirectory") ?? FileManager.default.homeDirectoryForCurrentUser }

    func storageDirectory(_ key: String) -> URL {
        switch key {
        case "memoryDirectory": return memoryStore.directory
        case "mediaDirectory": return mediaDirectory
        case "chatsDirectory": return conversationsDirectory
        case "modelsDirectory": return modelsDirectory
        case "imageModelsDirectory": return imageModelsDirectory
        case "musicModelsDirectory": return musicModelsDirectory
        default: return workingDirectory
        }
    }

    func storageState() -> [[String: Any]] {
        StorageLocation.titles.map { entry in
            ["key": entry.key, "title": entry.title, "path": DesktopLauncher.nativePath(storageDirectory(entry.key)),
             "custom": customDirectory(entry.key) != nil]
        }
    }

    // MARK: - Tools

    /// Tool schemas for one chat request (empty unless the window asked for tools). `generate_image` is only offered when
    /// a picture engine is ready.
    func requestedTools(body: [String: Any]) -> [[String: Any]] {
        guard (body["tools"] as? Bool) == true else { return [] }
        let providerID = (body["provider"] as? String) ?? "local"
        guard providerID != "agy", providerID != DesktopClaudeCLI.providerID else { return [] } // they bring their own tools
        let canDraw = defaultImageEngine() != nil
        return LocalTools.activeSchema.filter { tool in
            canDraw || ((tool["function"] as? [String: Any])?["name"] as? String) != "generate_image"
        }
    }

    /// Engine used by the `generate_image` tool: Nano Banana with a Gemini key, then local sd-cli, then an MCP server.
    func defaultImageEngine() -> String? {
        if !apiKey(for: .gemini).isEmpty { return StudioCatalog.image[0].id }
        if (sdCLIState()["ready"] as? Bool) == true { return "local-sd" }
        if loadMCPServers().contains(where: { ($0["isEnabled"] as? Bool) ?? true }) { return "mcp-server" }
        return nil
    }

    /// Port of CrossModelContextBuilder.buildSubConversationAPIMessages' focused system prompt.
    static func focusBlock(_ parentResponse: String) -> String {
        let clipped = parentResponse.count > 1600 ? String(parentResponse.prefix(1600)) + "…" : parentResponse
        return """


        ## Focused Sub-Conversation Thread
        The user opened a specific response from the main conversation to start a focused sub-conversation within the context of the whole chat.
        Use the entire main conversation history for full context, and focus your answers on exploring, clarifying, or building on this anchored response:
        \"\"\"
        \(clipped)
        \"\"\"
        """
    }

    /// CLI agents keep their own history, so they get only the newest user turn (plus the anchored reply in a sub-conversation).
    static func agentPrompt(messages: [[String: Any]], focus: String?) -> String {
        let prompt = (messages.last(where: { ($0["role"] as? String) == "user" })?["content"] as? String) ?? ""
        guard !prompt.isEmpty, let focus = focus?.trimmingCharacters(in: .whitespacesAndNewlines), !focus.isEmpty else { return prompt }
        return "About this earlier response:\n\"\"\"\n\(focus.prefix(1600))\n\"\"\"\n\n\(prompt)"
    }

    /// Runs one approved tool. Relative paths and the default cwd come from the working folder.
    func executeTool(name: String, args rawArgs: [String: Any]) -> (result: String, summary: String) {
        var args = rawArgs
        func resolved(_ raw: String) -> String {
            raw.hasPrefix("~") || StorageLocation.isAbsolute(raw) ? raw : workingDirectory.appendingPathComponent(raw).path
        }
        switch name {
        case "run_command":
            args["cwd"] = resolved((args["cwd"] as? String) ?? "")
        case "list_dir":
            args["path"] = resolved((args["path"] as? String) ?? "")
        case "read_file", "write_file":
            guard let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
                return (LocalTools.jsonString(["error": "Missing path."]), "error: missing path")
            }
            args["path"] = resolved(path)
        default:
            break
        }
        let outcome = LocalTools.execute(name: name, args: args, memoryStore: memoryStore)
        runtime?.recordTool(prompt: lastPrompt, name: name, args: args, summary: outcome.summary,
                            isError: LocalTools.isErrorResult(outcome.result, summary: outcome.summary))
        return outcome
    }

    // MARK: - JEPA & hot modules

    /// `/desktop-api/runtime`: GET status; POST jepa, jepa/learn, hot/load, hot/unload. Changes need the window's key.
    func handleRuntime(method: String, segments: [String], body: [String: Any]?, headers: [String: String],
                       reply: (Int, String, [String: Any]) -> Void) -> Bool {
        guard segments.first == "runtime" else { return false }
        guard let runtime else { reply(503, "Service Unavailable", ["error": "The Zigvee runtime is not available."]); return true }
        if method == "POST", headers["x-zigvee-key"] != sessionKey {
            reply(403, "Forbidden", ["error": "Runtime changes are only accepted from the Zigvee window."])
            return true
        }
        do {
            switch (method, segments.dropFirst().joined(separator: "/")) {
            case ("GET", ""):
                reply(200, "OK", runtime.summary())
            case ("POST", "jepa"):
                guard let enabled = body?["enabled"] as? Bool else { reply(400, "Bad Request", ["error": "Missing 'enabled'."]); return true }
                runtime.jepaEnabled = enabled
                reply(200, "OK", ["jepa_enabled": runtime.jepaEnabled])
            case ("POST", "jepa/learn"):
                reply(200, "OK", try runtime.jepa.learnFromEpisodes())
            case ("POST", "hot/load"):
                reply(200, "OK", try runtime.loadModule(name: (body?["name"] as? String) ?? "", file: expandPath((body?["path"] as? String) ?? "")))
            case ("POST", "hot/unload"):
                reply(200, "OK", try runtime.hotSwap.moduleManager.unloadModule(name: (body?["name"] as? String) ?? ""))
            default:
                return false
            }
        } catch {
            reply(400, "Bad Request", ["error": error.localizedDescription])
        }
        return true
    }

    // MARK: - Small stores (persisted in zigvee.db)

    private var usageURL: URL { dataDirectory.appendingPathComponent("token_usage.json") }
    private var toolLogURL: URL { dataDirectory.appendingPathComponent("tool_history.json") }
    private var workspaceURL: URL { dataDirectory.appendingPathComponent("workspace_state.json") }
    private var singersURL: URL { dataDirectory.appendingPathComponent("singer_profiles.json") }

    private func readKVJSON(_ key: String, fallbackURL: URL) -> Any? {
        if let json = database?.getKV(namespace: "desktop", key: key),
           let data = json.data(using: .utf8) {
            return try? JSONSerialization.jsonObject(with: data)
        }
        return (try? Data(contentsOf: fallbackURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    private func writeKVJSON(_ object: Any, key: String, fallbackURL: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        if let db = database, let jsonStr = String(data: data, encoding: .utf8) {
            try db.setKV(namespace: "desktop", key: key, json: jsonStr)
            return
        }
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try data.write(to: fallbackURL, options: .atomic)
    }

    // Token ledger: {"local": counters, "cloudTotal": counters, "cloudByProvider": {id: counters}} (Mac TokenUsageLedger shape).

    func loadUsage() -> [String: Any] {
        let empty: [String: Any] = ["promptTokens": 0, "completionTokens": 0, "requests": 0]
        var ledger = (readKVJSON("token_usage", fallbackURL: usageURL) as? [String: Any]) ?? [:]
        if ledger["local"] == nil { ledger["local"] = empty }
        if ledger["cloudTotal"] == nil { ledger["cloudTotal"] = empty }
        if ledger["cloudByProvider"] == nil { ledger["cloudByProvider"] = [String: Any]() }
        return ledger
    }

    @discardableResult
    func recordUsage(provider: String, prompt: Int, completion: Int) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var ledger = loadUsage()
        guard prompt > 0 || completion > 0 else { return ledger }
        func adding(_ raw: Any?) -> [String: Any] {
            let old = (raw as? [String: Any]) ?? [:]
            func value(_ key: String) -> Int { Int(Self.double(old[key] ?? 0) ?? 0) }
            return ["promptTokens": value("promptTokens") + max(0, prompt), "completionTokens": value("completionTokens") + max(0, completion),
                    "requests": value("requests") + 1]
        }
        if provider == "local" {
            ledger["local"] = adding(ledger["local"])
        } else {
            let key = provider.hasPrefix("mcp:") ? "mcp" : provider
            var byProvider = (ledger["cloudByProvider"] as? [String: Any]) ?? [:]
            byProvider[key] = adding(byProvider[key])
            ledger["cloudByProvider"] = byProvider
            ledger["cloudTotal"] = adding(ledger["cloudTotal"])
        }
        try writeKVJSON(ledger, key: "token_usage", fallbackURL: usageURL)
        try? database?.insertTokenUsage(provider: provider, promptTokens: max(0, prompt), completionTokens: max(0, completion))
        return ledger
    }

    func appendToolRecord(_ fields: [String: Any]) throws {
        lock.lock()
        defer { lock.unlock() }
        func text(_ key: String, _ limit: Int) -> String { String(((fields[key] as? String) ?? "").prefix(limit)) }
        let record: [String: Any] = [
            "id": UUID().uuidString,
            "timestamp": Date().timeIntervalSince1970 * 1000,
            "toolName": text("toolName", 80),
            "preview": text("preview", 2000),
            "status": text("status", 40),
            "summary": text("summary", 400)
        ]
        var records = (readKVJSON("tool_history", fallbackURL: toolLogURL) as? [[String: Any]]) ?? []
        records.insert(record, at: 0)
        try writeKVJSON(Array(records.prefix(250)), key: "tool_history", fallbackURL: toolLogURL)
        if let recData = try? JSONSerialization.data(withJSONObject: record),
           let recStr = String(data: recData, encoding: .utf8) {
            try? database?.insertToolLog(
                toolName: text("toolName", 80),
                status: text("status", 40),
                summary: text("summary", 400),
                payloadJSON: recStr
            )
        }
    }

    static let defaultSingers: [[String: Any]] = [
        ["id": "zigvee-female", "name": "Zigvee (Electro-Pop Female)", "vocalGender": "female", "vocalLanguage": "en",
         "styleHint": "Polished futuristic electro-pop anthem, confident female lead vocals, bright arpeggiated synthesizers, heroic tech energy"],
        ["id": "zigvee-male", "name": "Zigvee (Electro-Pop Male)", "vocalGender": "male", "vocalLanguage": "en",
         "styleHint": "Polished futuristic electro-pop anthem, confident male lead vocals, bright arpeggiated synthesizers, heroic tech energy"]
    ]

    func loadSingers() -> [[String: Any]] {
        if let db = database {
            let payloads = db.listSingerProfilePayloads()
            if !payloads.isEmpty {
                let parsed: [[String: Any]] = payloads.compactMap {
                    guard let data = $0.data(using: .utf8) else { return nil }
                    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                }
                if !parsed.isEmpty { return parsed }
            }
            if db.getKV(namespace: "desktop", key: "singer_profiles_customized") == "true" {
                return []
            }
            return Self.defaultSingers
        }
        return (readKVJSON("singer_profiles", fallbackURL: singersURL) as? [[String: Any]]) ?? Self.defaultSingers
    }

    func saveSingers(_ raw: [[String: Any]]) throws -> [[String: Any]] {
        let clean: [[String: Any]] = raw.prefix(50).compactMap { entry in
            guard let id = entry["id"] as? String, Self.isValidConversationID(id),
                  let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            let gender = (entry["vocalGender"] as? String) ?? ""
            let language = (entry["vocalLanguage"] as? String) ?? "en"
            return ["id": id, "name": String(name.prefix(60)), "styleHint": String(((entry["styleHint"] as? String) ?? "").prefix(500)),
                    "vocalGender": StudioCatalog.vocalGenders.contains(gender) ? gender : "",
                    "vocalLanguage": StudioCatalog.vocalLanguages.contains(language) ? language : "en"]
        }
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            let rows: [(id: String, name: String, payloadJSON: String)] = clean.compactMap { item in
                guard let id = item["id"] as? String,
                      let name = item["name"] as? String,
                      let data = try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]),
                      let str = String(data: data, encoding: .utf8) else { return nil }
                return (id, name, str)
            }
            try db.replaceSingerProfiles(rows)
            try db.setKV(namespace: "desktop", key: "singer_profiles_customized", json: "true")
            return clean
        }
        try writeKVJSON(clean, key: "singer_profiles", fallbackURL: singersURL)
        return clean
    }

    /// Ids of chats whose messages (or sub-conversations) contain the text.
    func searchConversations(_ query: String) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        func matches(_ messages: [[String: Any]]) -> Bool {
            messages.contains { message in
                ((message["content"] as? String) ?? "").lowercased().contains(needle)
                    || matches((message["subMessages"] as? [[String: Any]]) ?? [])
            }
        }
        if let db = database {
            return db.searchConversations(query: needle, limit: 500).compactMap { payload in
                guard let data = payload.data(using: .utf8),
                      let convo = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = convo["id"] as? String else { return nil }
                return matches((convo["messages"] as? [[String: Any]]) ?? []) ? id : nil
            }
        }
        return listConversations().compactMap { summary in
            guard let id = summary["id"] as? String, let convo = loadConversation(id: id) else { return nil }
            return matches((convo["messages"] as? [[String: Any]]) ?? []) ? id : nil
        }
    }

    /// Native folder picker (Windows only: the browser cannot reveal real paths).
    static func pickFolder(startingAt url: URL) -> String? {
        #if os(Windows)
        let script = """
        Add-Type -AssemblyName System.Windows.Forms
        [Console]::OutputEncoding = [Text.Encoding]::UTF8
        $owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false; Opacity = 0 }
        $owner.Show(); $owner.Activate()
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog -Property @{ Description = 'Choose a folder for Zigvee'; SelectedPath = $env:ZIGVEE_PICK_START }
        if ($dialog.ShowDialog($owner) -eq 'OK') { [Console]::Out.Write($dialog.SelectedPath) }
        $owner.Close()
        """
        let process = Process()
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        process.executableURL = URL(fileURLWithPath: root + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe")
        process.arguments = ["-NoProfile", "-STA", "-WindowStyle", "Hidden", "-Command", script]
        var environment = ProcessInfo.processInfo.environment
        environment["ZIGVEE_PICK_START"] = DesktopLauncher.nativePath(url)
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
        #else
        return nil
        #endif
    }

    // MARK: - Routes

    /// Returns false when the route is not one of these.
    func handleTools(method: String, segments: [String], query: [String: String], body: [String: Any]?, headers: [String: String],
                     reply: (Int, String, [String: Any]) -> Void) -> Bool {
        func attempt(_ work: () throws -> [String: Any]) {
            do { reply(200, "OK", try work()) } catch { reply(400, "Bad Request", ["error": error.localizedDescription]) }
        }
        switch (method, segments.first ?? "", segments.count) {
        case ("POST", "tools", 2) where segments[1] == "execute":
            guard headers["x-zigvee-key"] == sessionKey else {
                reply(403, "Forbidden", ["error": "Local tools only run from the Zigvee window. Close it and start Zigvee again."])
                return true
            }
            guard let name = body?["name"] as? String else { reply(400, "Bad Request", ["error": "Missing tool name."]); return true }
            let outcome = executeTool(name: name, args: (body?["args"] as? [String: Any]) ?? [:])
            reply(200, "OK", ["result": outcome.result, "summary": outcome.summary,
                              "isError": LocalTools.isErrorResult(outcome.result, summary: outcome.summary)])

        case ("GET", "tools", 1):
            reply(200, "OK", ["memoryTools": Array(LocalTools.memoryToolNames), "maxRounds": LocalTools.maxToolRounds,
                              "imageEngine": defaultImageEngine() ?? "", "workingDirectory": DesktopLauncher.nativePath(workingDirectory)])

        case ("GET", "mcp-servers", 3) where segments[2] == "tools", ("POST", "mcp-servers", 3) where segments[2] == "call":
            guard let entry = mcpServer(id: segments[1]), let endpoints = Self.mcpEndpoints(from: (entry["url"] as? String) ?? "") else {
                reply(404, "Not Found", ["error": "That MCP server is no longer configured."])
                return true
            }
            let apiKey = (entry["apiKey"] as? String) ?? ""
            attempt {
                if method == "GET" { return ["tools": try Self.mcpRPC(url: endpoints.mcpURL, apiKey: apiKey, method: "tools/list")["tools"] ?? [Any]()] }
                return ["result": try Self.mcpRPC(url: endpoints.mcpURL, apiKey: apiKey, method: "tools/call",
                                                  params: ["name": (body?["name"] as? String) ?? "", "arguments": body?["args"] ?? [String: Any]()], timeout: 300)]
            }

        case ("GET", "tool-log", 1):
            reply(200, "OK", ["records": (readKVJSON("tool_history", fallbackURL: toolLogURL) as? [[String: Any]]) ?? []])
        case ("POST", "tool-log", 1):
            attempt { try appendToolRecord(body ?? [:]); return ["ok": true] }
        case ("DELETE", "tool-log", 1):
            attempt { lock.lock(); defer { lock.unlock() }; try writeKVJSON([Any](), key: "tool_history", fallbackURL: toolLogURL); return ["ok": true] }

        case ("GET", "usage", 1):
            reply(200, "OK", ["usage": loadUsage()])
        case ("POST", "usage", 1):
            attempt {
                func count(_ key: String) -> Int { Int(max(0, min(1e9, Self.double(body?[key] ?? 0) ?? 0))) }
                return ["usage": try recordUsage(provider: (body?["provider"] as? String) ?? "local", prompt: count("prompt"), completion: count("completion"))]
            }
        case ("DELETE", "usage", 1):
            attempt { lock.lock(); defer { lock.unlock() }; try writeKVJSON([String: Any](), key: "token_usage", fallbackURL: usageURL); return ["usage": loadUsage()] }

        case ("GET", "workspace", 1):
            reply(200, "OK", ["workspace": (readKVJSON("workspace_state", fallbackURL: workspaceURL) as? [String: Any]) ?? [:]])
        case ("PUT", "workspace", 1):
            attempt { lock.lock(); defer { lock.unlock() }; try writeKVJSON(body ?? [:], key: "workspace_state", fallbackURL: workspaceURL); return ["ok": true] }

        case ("GET", "singers", 1):
            reply(200, "OK", ["singers": loadSingers()])
        case ("PUT", "singers", 1):
            attempt { ["singers": try saveSingers((body?["singers"] as? [[String: Any]]) ?? [])] }

        case ("GET", "search", 1):
            reply(200, "OK", ["ids": searchConversations(query["q"] ?? "")])

        case ("POST", "storage", 2) where StorageLocation.keys.contains(segments[1]):
            // {"action": "reveal" | "pick"}
            let directory = storageDirectory(segments[1])
            if (body?["action"] as? String) == "pick" {
                attempt {
                    if let path = Self.pickFolder(startingAt: directory) { try updateSettings([segments[1]: path]) }
                    return ["storage": storageState(), "settings": publicSettings()]
                }
            } else {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                DesktopLauncher.revealInFileManager(directory)
                reply(200, "OK", ["ok": true])
            }
        case ("POST", "pick-folder", 1):
            reply(200, "OK", ["path": Self.pickFolder(startingAt: workingDirectory) ?? ""])
        case ("GET", "storage", 1):
            reply(200, "OK", ["storage": storageState()])

        default:
            return false
        }
        return true
    }

    /// Studio additions: uploads (rendered storyboards, imported pictures / audio) and library edits.
    func handleStudioExtras(method: String, segments: [String], query: [String: String], body: [String: Any]?, rawBody: Data,
                            reply: (Int, String, [String: Any]) -> Void) -> Bool {
        guard segments.count >= 2 else { return false }
        switch (method, segments[1], segments.count) {
        case ("POST", "upload", 2):
            let allowed = ["music": ["mp3", "wav", "m4a", "ogg", "flac"], "image": ["png", "jpg", "jpeg", "webp", "gif"], "video": ["mp4", "webm"]]
            let kind = query["kind"] ?? ""
            let ext = (query["ext"] ?? "").lowercased()
            guard allowed[kind]?.contains(ext) == true, !rawBody.isEmpty else {
                reply(400, "Bad Request", ["error": "That file type cannot be added to this studio."])
                return true
            }
            var fields = (query["fields"]?.data(using: .utf8)).flatMap(DesktopHTTP.object) ?? [:]
            for key in ["id", "kind", "file", "mime", "bytes", "createdAt"] { fields[key] = nil }
            do {
                reply(200, "OK", ["item": try addLibraryItem(kind: kind, data: rawBody, ext: ext, title: query["title"] ?? "", fields: fields)])
            } catch {
                reply(500, "Internal Server Error", ["error": error.localizedDescription])
            }

        case ("PUT", "library", 3):
            // {"title"?, "favorite"?, "coverId"?}
            // Read and write under one lock, so a studio job finishing right now cannot lose its new item.
            lock.lock()
            defer { lock.unlock() }
            var items = loadLibrary()
            guard let body, let index = items.firstIndex(where: { ($0["id"] as? String) == segments[2] }) else {
                reply(404, "Not Found", ["error": "That item is no longer in the library."])
                return true
            }
            if let title = (body["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                items[index]["title"] = String(title.prefix(120))
            }
            if let favorite = body["favorite"] as? Bool { items[index]["favorite"] = favorite }
            if let cover = body["coverId"] as? String {
                items[index]["coverId"] = items.contains { ($0["id"] as? String) == cover && ($0["kind"] as? String) == "image" } ? cover : nil
            }
            do {
                try writeLibrary(items)
                reply(200, "OK", ["item": items[index]])
            } catch {
                reply(500, "Internal Server Error", ["error": error.localizedDescription])
            }

        default:
            return false
        }
        return true
    }
}
