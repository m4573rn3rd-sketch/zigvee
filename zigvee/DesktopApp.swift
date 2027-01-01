// DesktopApp.swift — Zigvee desktop GUI for Windows & Linux (`zigvee --gui`).
//
// The macOS app (ZigveeGUI/) is SwiftUI + AppKit + Metal and cannot compile off Apple platforms.
// On PC the same `zigvee` binary instead serves a local web UI (the `desktop/` folder) on 127.0.0.1
// and opens it in a chromeless app window (Microsoft Edge / Chrome `--app=` mode).
//
//   Browser UI  <-- /desktop-api/* (this file) -->  zigvee  <-- OpenAI-compatible HTTP -->  Ollama / llama-server / cloud
//
// Chats are streamed through `/desktop-api/chat`, which relays the upstream Server-Sent-Events stream.
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(WinSDK)
import WinSDK
#endif

/// Backend for the desktop web UI: settings, conversations, Markdown memory and streamed chat.
final class DesktopApp: @unchecked Sendable {
    static let apiPrefix = "/desktop-api"

    static var defaultDataDirectory: URL {
        if let env = ProcessInfo.processInfo.environment["ZIGVEE_DESKTOP_DIR"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return expandPath(env)
        }
        return expandPath("~/Documents/Zigvee/desktop")
    }

    static let defaultSettings: [String: Any] = [
        "baseURL": "http://127.0.0.1:11434",
        "apiKey": "",
        "model": "",
        "systemPrompt": "You are a helpful, concise, and accurate local AI assistant.",
        "temperature": 0.7,
        "topP": 0.95,
        "maxTokens": 2048,
        "theme": "dark",
        "includeMemory": true,
        "showThinking": true,
        "provider": "local",          // local | gemini | openai | claude | mcp:<id> | agy  (see DesktopProviders.swift)
        "agyModel": "default",
        "agyMode": "plan",
        "agyEffort": "medium",
        "claudeCliModel": "default",
        "claudeCliFolders": [String](), // extra folders the Claude CLI may open (--add-dir)
        "claudeCliMode": "manual",
        "claudeCliEffort": "default",
        "sortOrder": "newest",
        "studioMusicModel": "",
        "studioImageModel": "",
        "studioVideoModel": "",
        "toolsEnabled": true,
        "autoApproveMemory": true,
        "libraryMode": "auto",        // look in My Papers: auto | on | off
        "webMode": "auto",            // look on the internet: auto | on | off
        "youDecide": false,
        "autoModel": false,           // use reasoningModel for analysis
        "reasoningModel": "",
        "reasoningProvider": "",
        "enableThinking": true,       // off = ask reasoning models to answer directly
        "topK": 40,                   // local servers only
        "speakReplies": false,
        "voiceName": "",
        "voiceRate": 1.0,
        "voiceAutoSend": false,
        "memoryDirectory": "",        // "" = default location (see DesktopTools.swift, StorageLocation)
        "mediaDirectory": "",
        "chatsDirectory": "",
        "modelsDirectory": "",
        "imageModelsDirectory": "",
        "musicModelsDirectory": "",
        "workingDirectory": "",
        "sdCliPath": ""
    ]
    static let sortOrders = ["newest", "oldest", "titleAZ", "titleZA", "mostMessages"]

    let dataDirectory: URL
    /// Legacy secrets directory (migrated once into `zigvee.db`).
    let secretsDirectory: URL
    /// Unified SQLite database (`zigvee.db`) storing settings, chats, folders, keys, MCP servers, media index, and logs.
    let databaseURL: URL
    let database: ZigveeDatabase?
    private let defaultMemoryStore: MemoryStore
    /// Markdown memory stored in `zigvee.db`, honouring any custom folder for legacy imports.
    var memoryStore: MemoryStore {
        customDirectory("memoryDirectory").map { MemoryStore(directory: $0, databaseURL: databaseURL) } ?? defaultMemoryStore
    }
    /// Random per launch and only present in the address the app window is opened with. Required to run local tools,
    /// so another program or user on this PC cannot use the loopback port to run commands.
    let sessionKey = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    let lock = NSRecursiveLock()
    private let directoryLock = NSLock()
    private var customDirectories: [String: URL] = [:]
    let services = DesktopServices()
    var runtime: ZigveeRuntime? { ZigveeRuntime.existing(databaseURL: databaseURL) }
    /// Newest user message, so tools the window runs afterwards can be recorded against it.
    private var latestPrompt = ""
    var lastPrompt: String {
        get { lock.lock(); defer { lock.unlock() }; return latestPrompt }
        set { lock.lock(); defer { lock.unlock() }; latestPrompt = newValue }
    }
    let studioLock = NSLock()
    var studioJobs: [String: [String: Any]] = [:]

    private var settingsURL: URL { dataDirectory.appendingPathComponent("settings.json") }
    var conversationsDirectory: URL { customDirectory("chatsDirectory") ?? dataDirectory.appendingPathComponent("conversations") }
    private var foldersURL: URL { dataDirectory.appendingPathComponent("folders.json") }

    init(dataDirectory: URL = DesktopApp.defaultDataDirectory, memoryStore: MemoryStore = .shared, secretsDirectory: URL? = nil, databaseURL: URL? = nil) {
        let stdData = dataDirectory.standardizedFileURL
        self.dataDirectory = stdData
        self.secretsDirectory = (secretsDirectory ?? stdData).standardizedFileURL
        let resolvedDB: URL
        if let databaseURL {
            resolvedDB = databaseURL.standardizedFileURL
        } else if stdData == Self.defaultDataDirectory.standardizedFileURL {
            resolvedDB = ZigveeDatabase.defaultDatabaseURL
        } else {
            resolvedDB = stdData.appendingPathComponent("zigvee.db")
        }
        self.databaseURL = resolvedDB
        self.database = try? ZigveeDatabase.shared(at: resolvedDB)
        self.defaultMemoryStore = memoryStore
        migrateLegacyDesktopFilesIfNeeded()
        reloadCustomDirectories(from: loadSettings())
    }

    /// One-time automatic migration of any pre-existing desktop JSON files into `zigvee.db`.
    /// Legacy files are left untouched on disk as a safe backup.
    private func migrateLegacyDesktopFilesIfNeeded() {
        guard let db = database else { return }
        let markerKey = "desktop_v1_\(dataDirectory.path)"
        if db.getKV(namespace: "migration", key: markerKey) != nil { return }

        // 1. settings.json
        if db.getKV(namespace: "desktop", key: "settings") == nil,
           let data = try? Data(contentsOf: settingsURL),
           let text = String(data: data, encoding: .utf8) {
            try? db.setKV(namespace: "desktop", key: "settings", json: text)
        }
        // 2. folders.json
        if db.listFolders().isEmpty,
           let data = try? Data(contentsOf: foldersURL),
           let folders = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]], !folders.isEmpty {
            try? db.replaceFolders(folders)
        }
        // 3. conversations/*.json
        if db.listConversationPayloads().isEmpty,
           let urls = try? FileManager.default.contentsOfDirectory(at: conversationsDirectory, includingPropertiesForKeys: nil) {
            for url in urls where url.pathExtension.lowercased() == "json" {
                let id = url.deletingPathExtension().lastPathComponent
                guard Self.isValidConversationID(id),
                      let data = try? Data(contentsOf: url),
                      let convo = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let jsonStr = String(data: data, encoding: .utf8) else { continue }
                let tagsData = (try? JSONSerialization.data(withJSONObject: (convo["tags"] as? [String]) ?? [])) ?? Data("[]".utf8)
                let tagsStr = String(data: tagsData, encoding: .utf8) ?? "[]"
                let updatedStr = Self.isoString(fromMillis: Self.double(convo["updatedAt"] ?? 0))
                try? db.upsertConversation(
                    id: id,
                    title: (convo["title"] as? String) ?? "New chat",
                    folderId: (convo["folderId"] as? String) ?? "",
                    provider: (convo["provider"] as? String) ?? "local",
                    model: (convo["model"] as? String) ?? "",
                    pinned: (convo["pinned"] as? Bool) ?? false,
                    tagsJSON: tagsStr,
                    payloadJSON: jsonStr,
                    createdAt: updatedStr,
                    updatedAt: updatedStr
                )
            }
        }
        // 4. secrets/api_keys.json
        let legacyKeysURL = secretsDirectory.appendingPathComponent("api_keys.json")
        if db.listAPIKeys().isEmpty,
           let data = try? Data(contentsOf: legacyKeysURL),
           let obj = DesktopHTTP.object(data) {
            let keys = (obj["keys"] as? [String: String]) ?? [:]
            let models = (obj["models"] as? [String: String]) ?? [:]
            for provider in Set(keys.keys).union(models.keys) {
                try? db.upsertAPIKey(provider: provider, apiKey: keys[provider] ?? "", selectedModel: models[provider] ?? "")
            }
        }
        // 5. secrets/mcp_servers.json
        let legacyMCPURL = secretsDirectory.appendingPathComponent("mcp_servers.json")
        if db.listMCPServers().isEmpty,
           let data = try? Data(contentsOf: legacyMCPURL),
           let obj = DesktopHTTP.object(data),
           let servers = obj["servers"] as? [[String: Any]], !servers.isEmpty {
            try? db.replaceMCPServers(servers)
        }
        // 6. media/library.json
        let legacyLibURL = dataDirectory.appendingPathComponent("media/library.json")
        if db.listMediaItems().isEmpty,
           let data = try? Data(contentsOf: legacyLibURL),
           let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], !items.isEmpty {
            try? writeLibrary(items)
        }
        // 7. small JSON stores (token_usage, tool_history, workspace_state, singer_profiles)
        let smallFiles: [(String, String)] = [
            ("token_usage.json", "token_usage"),
            ("tool_history.json", "tool_history"),
            ("workspace_state.json", "workspace_state")
        ]
        for (file, kvKey) in smallFiles {
            if db.getKV(namespace: "desktop", key: kvKey) == nil,
               let data = try? Data(contentsOf: dataDirectory.appendingPathComponent(file)),
               let text = String(data: data, encoding: .utf8) {
                try? db.setKV(namespace: "desktop", key: kvKey, json: text)
            }
        }
        let legacySingersURL = dataDirectory.appendingPathComponent("singer_profiles.json")
        if db.listSingerProfilePayloads().isEmpty,
           let data = try? Data(contentsOf: legacySingersURL),
           let singers = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], !singers.isEmpty {
            _ = try? saveSingers(singers)
        }

        try? db.setKV(namespace: "migration", key: markerKey, json: "true")
    }

    static func isoString(fromMillis ms: Double?) -> String? {
        guard let ms, ms > 0 else { return nil }
        return ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: ms / 1000.0))
    }

    /// Cached separately from settings.json so it can be read while `lock` is held.
    func customDirectory(_ key: String) -> URL? {
        directoryLock.lock()
        defer { directoryLock.unlock() }
        return customDirectories[key]
    }

    private func reloadCustomDirectories(from settings: [String: Any]) {
        directoryLock.lock()
        defer { directoryLock.unlock() }
        customDirectories = [:]
        for key in StorageLocation.keys {
            if let path = settings[key] as? String, !path.isEmpty { customDirectories[key] = expandPath(path) }
        }
    }

    // MARK: - Settings

    func loadSettings() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var merged = Self.defaultSettings
        let rawData: Data?
        if let json = database?.getKV(namespace: "desktop", key: "settings") {
            rawData = Data(json.utf8)
        } else {
            rawData = try? Data(contentsOf: settingsURL)
        }
        if let data = rawData,
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (key, value) in saved where Self.defaultSettings[key] != nil {
                merged[key] = value
            }
        }
        return merged
    }

    /// Merges validated keys into settings.json. Unknown keys and wrongly-typed values are ignored.
    @discardableResult
    func updateSettings(_ patch: [String: Any]) throws -> [String: Any] {
        var current = loadSettings()
        for (key, value) in patch {
            switch key {
            case "baseURL", "model", "reasoningModel", "reasoningProvider", "systemPrompt", "apiKey", "agyModel", "claudeCliModel", "studioMusicModel", "studioImageModel", "studioVideoModel":
                if let text = value as? String {
                    current[key] = key == "systemPrompt" ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            case "provider":
                if let text = value as? String,
                   ["local", "agy", DesktopClaudeCLI.providerID].contains(text) || DesktopProvider(rawValue: text) != nil
                    || (text.hasPrefix("mcp:") && Self.isValidConversationID(String(text.dropFirst(4)))) {
                    current[key] = text
                }
            case "agyMode":
                if let text = value as? String, DesktopAgy.modes.contains(text) { current[key] = text }
            case "claudeCliFolders":
                if let list = value as? [String] { current[key] = try DesktopClaudeCLI.validateFolders(list) }
            case "claudeCliMode":
                if let text = value as? String, DesktopClaudeCLI.modes.contains(text) { current[key] = text }
            case "claudeCliEffort":
                if let text = value as? String, DesktopClaudeCLI.efforts.contains(text) { current[key] = text }
            case "agyEffort":
                if let text = value as? String, DesktopAgy.efforts.contains(text) { current[key] = text }
            case "libraryMode", "webMode":
                if let text = value as? String, LookupMode(rawValue: text) != nil { current[key] = text }
            case "sortOrder":
                if let text = value as? String, Self.sortOrders.contains(text) { current[key] = text }
            case "theme":
                if let text = value as? String, text == "dark" || text == "light" {
                    current[key] = text
                }
            case "temperature":
                if let number = Self.double(value) { current[key] = max(0.0, min(2.0, number)) }
            case "topP":
                if let number = Self.double(value) { current[key] = max(0.0, min(1.0, number)) }
            case "maxTokens":
                if let number = Self.double(value) { current[key] = max(16, min(32_768, Int(number))) }
            case "topK":
                if let number = Self.double(value) { current[key] = max(0, min(200, Int(number))) }
            case "voiceRate":
                if let number = Self.double(value) { current[key] = max(0.5, min(2.0, number)) }
            case "voiceName", "sdCliPath":
                if let text = value as? String { current[key] = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400)) }
            case _ where StorageLocation.keys.contains(key):
                if let text = value as? String { current[key] = try StorageLocation.validate(text) }
            case "includeMemory", "youDecide", "autoModel", "showThinking", "toolsEnabled", "autoApproveMemory", "enableThinking", "speakReplies", "voiceAutoSend":
                if let flag = value as? Bool { current[key] = flag }
            default:
                continue
            }
        }
        lock.lock()
        defer { lock.unlock() }
        let data = try JSONSerialization.data(withJSONObject: current, options: [.sortedKeys])
        if let db = database, let jsonStr = String(data: data, encoding: .utf8) {
            try db.setKV(namespace: "desktop", key: "settings", json: jsonStr)
        } else {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            try data.write(to: settingsURL, options: .atomic)
        }
        reloadCustomDirectories(from: current)
        return current
    }

    /// Settings as sent to the browser: the API key itself never leaves the backend.
    func publicSettings() -> [String: Any] {
        var settings = loadSettings()
        let key = (settings["apiKey"] as? String) ?? ""
        settings["apiKey"] = nil
        settings["hasApiKey"] = !key.isEmpty
        return settings
    }

    static func double(_ value: Any) -> Double? {
        if value is Bool { return nil }
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }

    // MARK: - Conversations (one JSON file each)

    static func isValidConversationID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    private func conversationURL(_ id: String) -> URL? {
        guard Self.isValidConversationID(id) else { return nil }
        return conversationsDirectory.appendingPathComponent("\(id).json")
    }

    func listConversations() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        var summaries: [[String: Any]] = []
        if let db = database {
            for payload in db.listConversationPayloads() {
                guard let data = payload.data(using: .utf8),
                      let convo = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = convo["id"] as? String else { continue }
                let messages = (convo["messages"] as? [[String: Any]]) ?? []
                summaries.append([
                    "id": id,
                    "title": (convo["title"] as? String) ?? "New chat",
                    "model": (convo["model"] as? String) ?? "",
                    "updatedAt": Self.double(convo["updatedAt"] ?? 0) ?? 0,
                    "provider": (convo["provider"] as? String) ?? "local",
                    "pinned": (convo["pinned"] as? Bool) ?? false,
                    "archived": (convo["archived"] as? Bool) ?? false,
                    "tags": (convo["tags"] as? [String]) ?? [],
                    "folderId": (convo["folderId"] as? String) ?? "",
                    "messageCount": messages.count
                ])
            }
        } else if let urls = try? FileManager.default.contentsOfDirectory(at: conversationsDirectory, includingPropertiesForKeys: nil) {
            for url in urls where url.pathExtension.lowercased() == "json" {
                guard let data = try? Data(contentsOf: url),
                      let convo = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                let messages = (convo["messages"] as? [[String: Any]]) ?? []
                summaries.append([
                    "id": url.deletingPathExtension().lastPathComponent,
                    "title": (convo["title"] as? String) ?? "New chat",
                    "model": (convo["model"] as? String) ?? "",
                    "updatedAt": Self.double(convo["updatedAt"] ?? 0) ?? 0,
                    "provider": (convo["provider"] as? String) ?? "local",
                    "pinned": (convo["pinned"] as? Bool) ?? false,
                    "archived": (convo["archived"] as? Bool) ?? false,
                    "tags": (convo["tags"] as? [String]) ?? [],
                    "folderId": (convo["folderId"] as? String) ?? "",
                    "messageCount": messages.count
                ])
            }
        }
        return summaries.sorted {
            (Self.double($0["updatedAt"] ?? 0) ?? 0) > (Self.double($1["updatedAt"] ?? 0) ?? 0)
        }
    }

    func loadConversation(id: String) -> [String: Any]? {
        guard Self.isValidConversationID(id) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            guard let payload = db.getConversationPayload(id: id),
                  let data = payload.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        guard let url = conversationURL(id), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    func saveConversation(id: String, body: [String: Any]) throws {
        guard Self.isValidConversationID(id) else {
            throw NSError(domain: "DesktopApp", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid conversation id."])
        }
        var convo = body
        convo["id"] = id
        let tags = Self.normalizeTags((body["tags"] as? [String]) ?? [])
        convo["tags"] = tags
        let folderId: String
        if let folder = body["folderId"] as? String, Self.isValidConversationID(folder) {
            convo["folderId"] = folder
            folderId = folder
        } else {
            convo["folderId"] = nil
            folderId = ""
        }
        lock.lock()
        defer { lock.unlock() }
        let data = try JSONSerialization.data(withJSONObject: convo, options: [.sortedKeys])
        if let db = database, let payloadStr = String(data: data, encoding: .utf8) {
            let tagsData = (try? JSONSerialization.data(withJSONObject: tags)) ?? Data("[]".utf8)
            let tagsStr = String(data: tagsData, encoding: .utf8) ?? "[]"
            let updatedStr = Self.isoString(fromMillis: Self.double(convo["updatedAt"] ?? 0))
            try db.upsertConversation(
                id: id,
                title: (convo["title"] as? String) ?? "New chat",
                folderId: folderId,
                provider: (convo["provider"] as? String) ?? "local",
                model: (convo["model"] as? String) ?? "",
                pinned: (convo["pinned"] as? Bool) ?? false,
                tagsJSON: tagsStr,
                payloadJSON: payloadStr,
                createdAt: updatedStr,
                updatedAt: updatedStr
            )
            return
        }
        guard let url = conversationURL(id) else { return }
        try FileManager.default.createDirectory(at: conversationsDirectory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    func deleteConversation(id: String) {
        guard Self.isValidConversationID(id) else { return }
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            try? db.deleteConversation(id: id)
            return
        }
        guard let url = conversationURL(id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Tags & folders (same rules as the macOS app's ChatHistoryStore)

    /// Trims, strips leading/trailing `#`, and de-duplicates case-insensitively (first spelling wins).
    static func normalizeTags(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for item in raw {
            let trimmed = item
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, out.count < 16 else { continue }
            let tag = String(trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(32))
            if seen.insert(tag.lowercased()).inserted { out.append(tag) }
        }
        return out
    }

    func loadFolders() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            return db.listFolders()
        }
        guard let data = try? Data(contentsOf: foldersURL),
              let folders = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return folders
    }

    /// Replaces the folder list. Entries need a valid id and a name; colours must be `#RRGGBB`.
    @discardableResult
    func saveFolders(_ raw: [[String: Any]]) throws -> [[String: Any]] {
        var seen: Set<String> = []
        var folders: [[String: Any]] = []
        for entry in raw.prefix(64) {
            guard let id = entry["id"] as? String, Self.isValidConversationID(id), seen.insert(id).inserted,
                  let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            var folder: [String: Any] = ["id": id, "name": String(name.prefix(40))]
            if let color = entry["colorHex"] as? String, color.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil {
                folder["colorHex"] = color.uppercased()
            }
            if let icon = entry["icon"] as? String, icon.range(of: "^[a-z]{1,20}$", options: .regularExpression) != nil { folder["icon"] = icon }
            folders.append(folder)
        }
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            try db.replaceFolders(folders)
            return folders
        }
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: folders, options: [.prettyPrinted, .sortedKeys]).write(to: foldersURL, options: .atomic)
        return folders
    }

    // MARK: - Upstream (OpenAI-compatible) helpers

    /// `http://host:11434` -> `http://host:11434/v1/<path>`; a base already ending in `/v1` is kept as-is.
    static func upstreamURL(base: String, path: String) -> URL? {
        var trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }

        if !trimmed.contains("://") {
            if trimmed.lowercased().hasPrefix("localhost") || trimmed.lowercased().hasPrefix("127.") || trimmed.lowercased().hasPrefix("192.168.") || trimmed.lowercased().hasPrefix("10.") || trimmed.range(of: #"(?i)^[^/:]+\.local(:|/|$)"#, options: .regularExpression) != nil {
                trimmed = "http://" + trimmed
            } else {
                trimmed = "https://" + trimmed
            }
        }

        let root = trimmed.lowercased().hasSuffix("/v1") ? trimmed : trimmed + "/v1"
        guard let url = URL(string: root + "/" + path), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return url
    }

    private func upstreamRequest(path: String, settings: [String: Any]) -> URLRequest? {
        guard let url = Self.upstreamURL(base: (settings["baseURL"] as? String) ?? "", path: path) else { return nil }
        var request = URLRequest(url: url)
        let key = (settings["apiKey"] as? String) ?? ""
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func fetchModels() -> (models: [String], error: String?) {
        let settings = activeSettings()
        guard var request = upstreamRequest(path: "models", settings: settings) else {
            return ([], "The model server URL in Settings is not a valid http(s) URL.")
        }
        request.timeoutInterval = 6
        let done = DispatchSemaphore(value: 0)
        let result = LockedValue<(models: [String], error: String?)>(([], nil))
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error {
                result.value.error = "Could not reach the model server: \(error.localizedDescription)"
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = object["data"] as? [[String: Any]] else {
                result.value.error = "The model server answered HTTP \(status) for /v1/models."
                return
            }
            result.value.models = list.compactMap { $0["id"] as? String }.sorted { $0.lowercased() < $1.lowercased() }
        }
        task.resume()
        done.wait()
        return result.value
    }

    // MARK: - HTTP routing

    /// `BuiltInWebServer.routeHandler` entry point. Returns false for anything outside `/desktop-api`.
    func handle(request: BuiltInWebServer.ParsedHTTPRequest, fd: Int32, server: BuiltInWebServer) -> Bool {
        let path = request.target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        guard path == Self.apiPrefix || path.hasPrefix(Self.apiPrefix + "/") else { return false }

        func reply(_ status: Int, _ reason: String, _ object: [String: Any]) {
            server.sendJSON(fd: fd, status: status, reason: reason, object: object, extraHeaders: ["Cache-Control": "no-store"])
        }

        // Local-only guard: block other websites (CSRF) and DNS-rebinding from driving this API.
        guard Self.isTrustedLocalRequest(headers: request.headers) else {
            reply(403, "Forbidden", ["error": "The Zigvee desktop API only accepts requests from the local Zigvee window."])
            return true
        }

        let segments = path.dropFirst(Self.apiPrefix.count)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).removingPercentEncoding ?? String($0) }
        let method = request.method
        let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
        var query: [String: String] = [:]
        if let queryStart = request.target.firstIndex(of: "?") {
            for pair in request.target[request.target.index(after: queryStart)...].split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                if let name = parts.first { query[name] = parts.count > 1 ? parts[1] : "" }
            }
        }

        switch (method, segments.first ?? "", segments.count) {
        case ("GET", "state", 1):
            reply(200, "OK", [
                "app": AppMetadata.appName,
                "version": AppMetadata.version,
                "platform": Self.platformName,
                "greeting": ChatAssist.greeting(),
                "settings": publicSettings(),
                "memoryDirectory": DesktopLauncher.nativePath(memoryStore.directory),
                "dataDirectory": DesktopLauncher.nativePath(dataDirectory),
                "secretsDirectory": DesktopLauncher.nativePath(secretsDirectory),
                "mediaDirectory": DesktopLauncher.nativePath(mediaDirectory),
                "storage": storageState()
            ])

        case ("PUT", "settings", 1):
            guard let body else { reply(400, "Bad Request", ["error": "Expected a JSON object."]); return true }
            do {
                try updateSettings(body)
                reply(200, "OK", ["settings": publicSettings()])
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }

        case ("GET", "models", 1):
            let providerID = query["provider"] ?? (loadSettings()["provider"] as? String) ?? "local"
            reply(200, "OK", modelsPayload(providerID: providerID))

        case ("GET", "providers", 1):
            reply(200, "OK", providersState())

        case ("PUT", "providers", 2):
            // External API key / default model for gemini | openai | claude. An empty apiKey removes the saved key.
            guard let body, let provider = DesktopProvider(rawValue: segments[1]) else {
                reply(400, "Bad Request", ["error": "Unknown provider."]); return true
            }
            do {
                try updateProvider(provider, apiKey: body["apiKey"] as? String, model: body["model"] as? String)
                reply(200, "OK", providersState())
            } catch {
                reply(500, "Internal Server Error", ["error": error.localizedDescription])
            }

        case ("POST", "select-model", 1):
            guard let providerID = body?["provider"] as? String else {
                reply(400, "Bad Request", ["error": "Expected {\"provider\": \"...\", \"model\": \"...\"}."]); return true
            }
            do {
                try selectModel(providerID: providerID, model: (body?["model"] as? String) ?? "")
                reply(200, "OK", ["settings": publicSettings()])
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }

        case ("POST", "mcp-servers", 1), ("PUT", "mcp-servers", 2):
            guard let body else { reply(400, "Bad Request", ["error": "Expected a JSON object."]); return true }
            do {
                let saved = try saveMCPServer(id: segments.count == 2 ? segments[1] : nil, fields: body)
                var state = providersState()
                state["id"] = saved["id"]
                reply(200, "OK", state)
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }

        case ("DELETE", "mcp-servers", 2):
            do {
                try deleteMCPServer(id: segments[1])
                reply(200, "OK", providersState())
            } catch {
                reply(500, "Internal Server Error", ["error": error.localizedDescription])
            }

        case ("POST", "mcp-servers", 3) where segments[2] == "test":
            var result = inspectMCPServer(id: segments[1])
            result["state"] = providersState()
            reply(200, "OK", result)

        case ("GET", "folders", 1):
            reply(200, "OK", ["folders": loadFolders()])

        case ("PUT", "folders", 1):
            guard let list = body?["folders"] as? [[String: Any]] else {
                reply(400, "Bad Request", ["error": "Expected {\"folders\": [...]}."]); return true
            }
            do {
                reply(200, "OK", ["folders": try saveFolders(list)])
            } catch {
                reply(500, "Internal Server Error", ["error": error.localizedDescription])
            }

        case (_, "studio", _):
            if handleStudioExtras(method: method, segments: segments, query: query, body: body, rawBody: request.body, reply: reply) { return true }
            handleStudio(method: method, segments: segments, body: body, fd: fd, server: server, reply: reply)

        case ("GET", "conversations", 1):
            reply(200, "OK", ["conversations": listConversations()])

        case ("GET", "conversations", 2):
            if let convo = loadConversation(id: segments[1]) {
                reply(200, "OK", ["conversation": convo])
            } else {
                reply(404, "Not Found", ["error": "Conversation not found."])
            }

        case ("PUT", "conversations", 2):
            guard let body else { reply(400, "Bad Request", ["error": "Expected a JSON object."]); return true }
            do {
                try saveConversation(id: segments[1], body: body)
                reply(200, "OK", ["ok": true])
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }

        case ("DELETE", "conversations", 2):
            deleteConversation(id: segments[1])
            reply(200, "OK", ["ok": true])

        case ("GET", "memory", 1):
            let files = memoryStore.listFiles().map { file -> [String: Any] in
                ["name": file.name, "topic": file.topic, "bytes": file.bytes]
            }
            reply(200, "OK", ["files": files, "directory": memoryStore.directory.path])

        case ("GET", "memory", 2):
            do {
                reply(200, "OK", ["topic": segments[1], "content": try memoryStore.read(topic: segments[1])])
            } catch {
                reply(404, "Not Found", ["error": error.localizedDescription])
            }

        case ("PUT", "memory", 2):
            guard let content = body?["content"] as? String else {
                reply(400, "Bad Request", ["error": "Expected {\"content\": \"...\"}."]); return true
            }
            do {
                let url = try memoryStore.writeFull(topic: segments[1], content: content)
                reply(200, "OK", ["ok": true, "name": url.lastPathComponent])
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }

        case ("DELETE", "memory", 2):
            do {
                try memoryStore.deleteFile(topic: segments[1])
                reply(200, "OK", ["ok": true])
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }

        case ("POST", "memory-append", 1):
            guard let entry = body?["entry"] as? String else {
                reply(400, "Bad Request", ["error": "Expected {\"entry\": \"...\"}."]); return true
            }
            do {
                let url = try memoryStore.appendEntry(topic: body?["topic"] as? String, entry: entry)
                reply(200, "OK", ["ok": true, "name": url.lastPathComponent])
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }

        case ("POST", "open-memory-folder", 1):
            try? memoryStore.ensureDirectory()
            DesktopLauncher.revealInFileManager(memoryStore.directory)
            reply(200, "OK", ["ok": true])

        case ("POST", "chat", 1):
            guard let body else { reply(400, "Bad Request", ["error": "Expected a JSON object."]); return true }
            streamChat(body: body, fd: fd, server: server)

        default:
            if handleAssist(method: method, segments: segments, query: query, body: body, rawBody: request.body, reply: reply) { return true }
            if handleTools(method: method, segments: segments, query: query, body: body, headers: request.headers, reply: reply) { return true }
            if handleModelManager(method: method, segments: segments, query: query, body: body, reply: reply) { return true }
            if handleRuntime(method: method, segments: segments, body: body, headers: request.headers, reply: reply) { return true }
            if handleTrainer(method: method, segments: segments, query: query, body: body, reply: reply) { return true }
            if handleOptimizerAndRAG(method: method, segments: segments, query: query, body: body, reply: reply) { return true }
            reply(404, "Not Found", ["error": "Unknown desktop API route: \(method) \(path)"])
        }
        return true
    }

    static var platformName: String {
        #if os(Windows)
        return "windows"
        #elseif os(macOS)
        return "macos"
        #else
        return "linux"
        #endif
    }

    /// Requires the custom `X-Zigvee-Desktop` header (which a cross-site page cannot send without a CORS
    /// preflight this server never approves) and a loopback `Host` (defeats DNS rebinding).
    static func isTrustedLocalRequest(headers: [String: String]) -> Bool {
        guard headers["x-zigvee-desktop"] == "1" else { return false }
        func isLoopback(_ hostPort: String) -> Bool {
            let lower = hostPort.lowercased()
            let host = lower.hasPrefix("[") ? lower : (lower.split(separator: ":").first.map(String.init) ?? lower)
            return host == "127.0.0.1" || host == "localhost" || host.hasPrefix("[::1]")
        }
        guard let host = headers["host"], isLoopback(host) else { return false }
        if let origin = headers["origin"], !origin.isEmpty {
            guard let originHost = URL(string: origin)?.host, isLoopback(originHost) else { return false }
        }
        return true
    }

    // MARK: - Streamed chat (SSE relay)

    /// Builds the OpenAI-compatible request body for the local model server: system prompt (+ Markdown memory)
    /// followed by the visible turns. Other providers are built in DesktopProviders.swift (`planChat`).
    func buildChatPayload(body: [String: Any], settings: [String: Any]) -> [String: Any]? {
        let requestedModel = (body["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let model = requestedModel.isEmpty ? ((settings["model"] as? String) ?? "") : requestedModel
        guard !model.isEmpty, body["messages"] is [[String: Any]] else { return nil }
        let messages = chatMessages(body: body, settings: settings)
        guard messages.count > 1 else { return nil }
        var payload = DesktopChatPayloads.openAI(
            model: model,
            messages: messages,
            temperature: Self.double(body["temperature"] ?? settings["temperature"] ?? 0.7) ?? 0.7,
            topP: Self.double(body["top_p"] ?? settings["topP"] ?? 0.95) ?? 0.95,
            maxTokens: Int(Self.double(body["max_tokens"] ?? settings["maxTokens"] ?? 2048) ?? 2048),
            strictOpenAI: false,
            tools: requestedTools(body: body)
        )
        if let topK = Self.double(settings["topK"] ?? 40), topK > 0 { payload["top_k"] = Int(topK) }
        if (settings["enableThinking"] as? Bool) == false {
            payload["reasoning_effort"] = "none"                               // Ollama
            payload["chat_template_kwargs"] = ["enable_thinking": false]       // llama-server
        }
        return payload
    }

    /// Lets the shared runtime add context to the newest user message. The saved conversation is not changed.
    func bodyWithRuntimeContext(_ body: [String: Any], settings: [String: Any]) -> [String: Any] {
        guard var messages = body["messages"] as? [[String: Any]],
              let index = messages.lastIndex(where: { ($0["role"] as? String) == "user" }),
              let prompt = messages[index]["content"] as? String, !prompt.isEmpty else { return body }
        lastPrompt = prompt
        guard let runtime else { return body }
        let provider = (body["provider"] as? String) ?? (settings["provider"] as? String) ?? "local"
        let endpoint = (settings["baseURL"] as? String).flatMap { URL(string: $0) }
        let isRemote = provider != "local" || ZigveeRuntime.isRemoteEndpoint(endpoint)
        messages[index]["content"] = runtime.prepareTurn(prompt: prompt, isRemote: isRemote)
        var updated = body
        updated["messages"] = messages
        return updated
    }

    private func streamChat(body rawBody: [String: Any], fd: Int32, server: BuiltInWebServer) {
        let settings = activeSettings()
        let withContext = bodyWithRuntimeContext(rawBody, settings: settings)
        let prompt = lastPrompt
        let assisted = assist(withContext, original: rawBody, settings: settings)
        let body = assisted.body
        func fail(_ status: Int, _ reason: String, _ message: String) {
            server.sendJSON(fd: fd, status: status, reason: reason, object: ["error": message, "model": assisted.info["model"] ?? ""], extraHeaders: ["Cache-Control": "no-store"])
        }
        var request: URLRequest
        let translator: SSETranslator?
        let service: String
        switch planChat(body: body, settings: settings) {
        case .failure(let status, let message):
            fail(status, "Bad Request", message)
            return
        case .agy(let prompt, let model, let conversationID):
            streamAgy(prompt: prompt, model: model, conversationID: conversationID, settings: settings, fd: fd, server: server)
            return
        case .claudeCLI(let prompt, let model, let sessionID):
            streamClaudeCLI(prompt: prompt, model: model, sessionID: sessionID, settings: settings, fd: fd, server: server)
            return
        case .relay(let planned, let plannedTranslator, let plannedService):
            request = planned
            translator = plannedTranslator
            service = plannedService
        }
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 600 // a cold model load can take minutes on CPU

        let relay = UpstreamRelay(fd: fd, server: server, translator: translator, opening: assisted.event)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: configuration, delegate: relay, delegateQueue: nil)
        session.dataTask(with: request).resume()
        relay.finished.wait()
        session.invalidateAndCancel()

        if relay.headersSent, relay.transportError == nil {
            runtime?.finishTurn(prompt: prompt, reply: Self.replyText(fromSSE: relay.transcript))
        }
        if !relay.headersSent {
            if let error = relay.transportError {
                fail(502, "Bad Gateway", "Could not reach \(service): \(error.localizedDescription)")
            } else {
                let text = String(data: relay.errorBody, encoding: .utf8) ?? ""
                fail(502, "Bad Gateway", "\(service) answered HTTP \(relay.status). \(Self.upstreamErrorMessage(text))")
            }
        }
    }

    /// Joins the visible reply text out of OpenAI-style streaming chunks.
    static func replyText(fromSSE data: Data) -> String {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard line.hasPrefix("data:"), let json = line.dropFirst(5).data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
                  let choice = (object["choices"] as? [[String: Any]])?.first else { return nil }
            return (choice["delta"] as? [String: Any])?["content"] as? String
        }.joined()
    }

    static func upstreamErrorMessage(_ text: String) -> String {
        if let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let message = error["message"] as? String { return message }
            if let message = object["error"] as? String { return message }
        }
        // Gemini wraps stream errors in a one-element array: [{"error": {...}}]
        if let data = text.data(using: .utf8),
           let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let message = (list.first?["error"] as? [String: Any])?["message"] as? String { return message }

        var errorMessage = String(text.prefix(400))

        if errorMessage.contains("<html") || errorMessage.contains("<!DOCTYPE") {
            errorMessage = errorMessage.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            errorMessage = errorMessage.split(separator: " ").joined(separator: " ")
            errorMessage = String(errorMessage.prefix(400))
        }

        return errorMessage
    }
}

/// Relays an upstream `text/event-stream` response to the browser socket chunk by chunk
/// (through an `SSETranslator` when the upstream does not speak the OpenAI chunk format).
private final class UpstreamRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let fd: Int32
    let server: BuiltInWebServer
    let finished = DispatchSemaphore(value: 0)
    private(set) var status = 0
    private(set) var headersSent = false
    private(set) var errorBody = Data()
    private(set) var transportError: Error?
    /// First part of the stream sent to the window, kept for scoring the reply.
    private(set) var transcript = Data()

    private let translator: SSETranslator?
    private let opening: Data? // sent before the first words of the reply

    init(fd: Int32, server: BuiltInWebServer, translator: SSETranslator? = nil, opening: Data? = nil) {
        self.opening = opening
        self.fd = fd
        self.server = server
        self.translator = translator
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 {
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n"
            headersSent = true
            if !server.sendAll(fd: fd, data: Data(head.utf8) + (opening ?? Data())) {
                dataTask.cancel()
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if headersSent {
            // A failed write means the user pressed Stop / closed the window: cancel generation upstream.
            let out = translator?.feed(data) ?? data
            if transcript.count < 524_288 { transcript.append(out) }
            if !out.isEmpty, !server.sendAll(fd: fd, data: out) {
                dataTask.cancel()
            }
        } else if errorBody.count < 65_536 {
            errorBody.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            transportError = error
            if headersSent, (error as NSError).code != NSURLErrorCancelled {
                let message = ["error": ["message": error.localizedDescription]]
                if let data = try? JSONSerialization.data(withJSONObject: message) {
                    var event = Data("data: ".utf8)
                    event.append(data)
                    event.append(Data("\n\n".utf8))
                    server.sendAll(fd: fd, data: event)
                }
            }
        } else if headersSent, let translator {
            server.sendAll(fd: fd, data: translator.finish())
        }
        finished.signal()
    }
}

// MARK: - Launching the desktop window

enum DesktopLauncher {
    /// Finds the folder holding `index.html` for the desktop UI.
    static func locateDesktopRoot(explicit: URL?) -> URL? {
        let fm = FileManager.default
        func valid(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent("index.html").path)
        }
        if let explicit {
            return valid(explicit) ? explicit : nil
        }
        var candidates: [URL] = []
        // Next to the executable (packaged app), then up the tree (running from .build/<triple>/<config>/).
        var dir = URL(fileURLWithPath: CommandLine.arguments.first ?? "").standardizedFileURL.deletingLastPathComponent()
        if let executable = Bundle.main.executableURL {
            dir = executable.standardizedFileURL.deletingLastPathComponent()
        }
        for _ in 0..<5 {
            candidates.append(dir.appendingPathComponent("desktop"))
            dir = dir.deletingLastPathComponent()
        }
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("desktop"))
        return candidates.first(where: valid)
    }

    static func run(options: CLIOptions) async {
        guard let root = locateDesktopRoot(explicit: options.guiRoot) else {
            TerminalIO.writeErr("Error: could not find the desktop app files (a 'desktop' folder containing index.html).\nPass --gui-root <dir>.\n")
            exitProcess(1)
        }

        #if os(Windows)
        // One windowed copy at a time: a second browser start would hand its window to the first copy's browser
        // process and exit, leaving that window without a server. ZigveeApp.exe and the installer check this name too.
        if !options.guiNoOpen {
            let mutex = "Local\\ZigveeDesktopApp".withCString(encodedAs: UTF16.self) { CreateMutexW(nil, false, $0) }
            if mutex != nil, GetLastError() == DWORD(ERROR_ALREADY_EXISTS) {
                TerminalIO.writeErr("Zigvee is already open. Use its window, or press Ctrl+Shift+N there for another one.\n")
                exitProcess(1)
            }
        }
        #endif

        let app = DesktopApp(secretsDirectory: DesktopApp.defaultSecretsDirectory)
        ZigveeRuntime.activate(databaseURL: app.databaseURL, storageDir: options.hotStorageDir)
        let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: options.guiPort, rootDirectory: root, maxBodyBytes: 128 * 1024 * 1024))
        server.routeHandler = { request, fd, server in
            app.handle(request: request, fd: fd, server: server)
        }

        let signals = SignalController()
        signals.install(onTerminate: { server.stop() })
        defer { app.services.shutdown(); server.stop() }

        do {
            try server.start()
        } catch {
            TerminalIO.writeErr("Failed to start the Zigvee desktop app: \(error.localizedDescription)\n")
            exitProcess(1)
        }

        // The key travels in the fragment, which browsers never send to a server or write to a Referer header.
        let url = "http://127.0.0.1:\(server.boundPort)/#key=\(app.sessionKey)"
        TerminalIO.writeOut("Zigvee Desktop v\(AppMetadata.version) running at \(url)\n")
        TerminalIO.writeOut("  App files:   \(root.path)\n")
        TerminalIO.writeOut("  User data:   \(app.dataDirectory.path)\n")
        TerminalIO.writeOut("  Memory:      \(app.memoryStore.directory.path)\n")
        TerminalIO.writeOut("  API keys:    \(app.secretsDirectory.path)\n")

        if options.guiNoOpen {
            TerminalIO.writeOut("Press Control+C to stop.\n")
        } else if let window = openAppWindow(url: url, profileDirectory: windowProfileDirectory()) {
            TerminalIO.writeOut("Close the Zigvee window (or press Control+C) to quit.\n")
            hideOwnConsoleWindow()
            // The app's lifetime is the window's lifetime.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    window.waitUntilExit()
                    continuation.resume()
                }
            }
            return
        } else {
            openInDefaultBrowser(url)
            TerminalIO.writeOut("Opened in your default browser. Press Control+C to stop.\n")
        }

        while server.isRunning {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Browser profile for the app window. Kept out of Documents (large cache, may be cloud-synced there).
    static func windowProfileDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let custom = env["ZIGVEE_WINDOW_PROFILE_DIR"], !custom.isEmpty {
            return expandPath(custom)
        }
        #if os(Windows)
        if let local = env["LOCALAPPDATA"], !local.isEmpty {
            return URL(fileURLWithPath: local).appendingPathComponent("Zigvee").appendingPathComponent("window-profile")
        }
        #endif
        return expandPath("~/.cache/zigvee/window-profile")
    }

    /// Chromium "app mode" window (no tabs / address bar) with its own profile so the process lives as long as the window.
    static func openAppWindow(url: String, profileDirectory: URL) -> Process? {
        guard let browser = findAppModeBrowser() else { return nil }
        try? FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = browser
        process.arguments = [
            "--app=\(url)",
            "--user-data-dir=\(nativePath(profileDirectory))",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-mode",
            "--disable-sync", // dedicated app profile: never pull the user's browser sync data into it
            "--window-size=1360,880"
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return process
        } catch {
            return nil
        }
    }

    static func findAppModeBrowser() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        #if os(Windows)
        let env = ProcessInfo.processInfo.environment
        let roots = [env["ProgramFiles(x86)"], env["ProgramFiles"], env["LOCALAPPDATA"]].compactMap { $0 }
        for root in roots {
            candidates.append(root + "\\Microsoft\\Edge\\Application\\msedge.exe")
        }
        for root in roots {
            candidates.append(root + "\\Google\\Chrome\\Application\\chrome.exe")
        }
        #elseif os(macOS)
        candidates = [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"
        ]
        #else
        candidates = [
            "/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/chromium-browser",
            "/usr/bin/microsoft-edge", "/snap/bin/chromium"
        ]
        #endif
        return candidates.first(where: { fm.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }

    static func nativePath(_ url: URL) -> String {
        #if os(Windows)
        return url.path.replacingOccurrences(of: "/", with: "\\")
        #else
        return url.path
        #endif
    }

    static func openInDefaultBrowser(_ url: String) {
        let process = Process()
        #if os(Windows)
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        process.executableURL = URL(fileURLWithPath: root + "\\System32\\rundll32.exe")
        process.arguments = ["url.dll,FileProtocolHandler", url]
        #elseif os(macOS)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url]
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xdg-open")
        process.arguments = [url]
        #endif
        try? process.run()
    }

    static func revealInFileManager(_ directory: URL) {
        let process = Process()
        #if os(Windows)
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        process.executableURL = URL(fileURLWithPath: root + "\\explorer.exe")
        process.arguments = [nativePath(directory)]
        #elseif os(macOS)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [directory.path]
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xdg-open")
        process.arguments = [directory.path]
        #endif
        try? process.run()
    }

    /// When zigvee.exe was double-clicked (it owns its console), hide that console so only the app window shows.
    /// Launched from an existing terminal, the console is shared and left alone.
    static func hideOwnConsoleWindow() {
        #if os(Windows)
        var processIDs = [DWORD](repeating: 0, count: 4)
        let attached = GetConsoleProcessList(&processIDs, DWORD(processIDs.count))
        if attached == 1, let window = GetConsoleWindow() {
            ShowWindow(window, SW_HIDE)
        }
        #endif
    }
}
