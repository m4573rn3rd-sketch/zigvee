import Foundation

struct PersistedChatMessage: Codable, Identifiable, Equatable {
    enum Role: String, Codable {
        case user
        case assistant
        case tool
        case error
    }

    var id: UUID = UUID()
    var role: Role
    var content: String
    var thinking: String = ""
    var stats: String = ""
    var toolName: String? = nil
    var modelLabel: String? = nil
    var contextContent: String? = nil
    var generatedImagePaths: [String] = []
    var subMessages: [PersistedChatMessage] = []
    var sources: [ChatAssist.Source] = []

    enum CodingKeys: String, CodingKey {
        case id, role, content, thinking, stats, toolName, modelLabel, contextContent, generatedImagePaths, subMessages, sources
    }

    init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        thinking: String = "",
        stats: String = "",
        toolName: String? = nil,
        modelLabel: String? = nil,
        contextContent: String? = nil,
        generatedImagePaths: [String] = [],
        subMessages: [PersistedChatMessage] = [],
        sources: [ChatAssist.Source] = []
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.thinking = thinking
        self.stats = stats
        self.toolName = toolName
        self.modelLabel = modelLabel
        self.contextContent = contextContent
        self.generatedImagePaths = generatedImagePaths
        self.subMessages = subMessages
        self.sources = sources
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        role = try c.decode(Role.self, forKey: .role)
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        thinking = try c.decodeIfPresent(String.self, forKey: .thinking) ?? ""
        stats = try c.decodeIfPresent(String.self, forKey: .stats) ?? ""
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        modelLabel = try c.decodeIfPresent(String.self, forKey: .modelLabel)
        contextContent = try c.decodeIfPresent(String.self, forKey: .contextContent)
        generatedImagePaths = try c.decodeIfPresent([String].self, forKey: .generatedImagePaths) ?? []
        subMessages = try c.decodeIfPresent([PersistedChatMessage].self, forKey: .subMessages) ?? []
        sources = (try? c.decodeIfPresent([ChatAssist.Source].self, forKey: .sources)) ?? []
    }
}

/// Builds a provider-safe, strictly alternating `[[String: Any]]` message array from conversation items
/// so switching between Local GGUF, Gemini, ChatGPT, Claude, and External MCP never loses context
/// (including attached file text and prior tool results) or triggers provider-specific tool_call schema errors.
enum CrossModelContextBuilder {
    static func buildAPIMessages(
        systemMessage: [String: Any],
        messages: [PersistedChatMessage]
    ) -> [[String: Any]] {
        var out: [[String: Any]] = [systemMessage]
        var pendingToolNotes: [String] = []

        func appendMerged(role: String, text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let last = out.last,
               (last["role"] as? String) == role,
               let prev = last["content"] as? String {
                out[out.count - 1]["content"] = prev + "\n\n" + trimmed
            } else {
                out.append(["role": role, "content": trimmed])
            }
        }

        func flushPendingToolsAsAssistant() {
            guard !pendingToolNotes.isEmpty else { return }
            let block = pendingToolNotes.joined(separator: "\n")
            pendingToolNotes.removeAll()
            appendMerged(role: "assistant", text: block)
        }

        for msg in messages {
            switch msg.role {
            case .user:
                flushPendingToolsAsAssistant()
                let body = (msg.contextContent?.isEmpty == false ? msg.contextContent! : msg.content)
                appendMerged(role: "user", text: body)

            case .tool:
                let name = msg.toolName ?? "tool"
                let detail = (msg.contextContent?.isEmpty == false ? msg.contextContent! : msg.content)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !detail.isEmpty {
                    let clipped = detail.count > 1200 ? String(detail.prefix(1200)) + "…" : detail
                    pendingToolNotes.append("[Previous tool call — \(name): \(clipped)]")
                }

            case .assistant:
                var parts: [String] = []
                if !pendingToolNotes.isEmpty {
                    parts.append(pendingToolNotes.joined(separator: "\n"))
                    pendingToolNotes.removeAll()
                }
                let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    parts.append(text)
                }
                if !parts.isEmpty {
                    appendMerged(role: "assistant", text: parts.joined(separator: "\n\n"))
                }

            case .error:
                break
            }
        }
        flushPendingToolsAsAssistant()
        return out
    }

    /// Builds a full-context message array for a sub-conversation anchored on a specific response
    /// inside the main conversation, preserving the entire main conversation plus the sub-thread turns.
    static func buildSubConversationAPIMessages(
        systemMessage: [String: Any],
        mainMessages: [PersistedChatMessage],
        parentResponseText: String,
        subMessages: [PersistedChatMessage]
    ) -> [[String: Any]] {
        let clippedParent = parentResponseText.count > 1600
            ? String(parentResponseText.prefix(1600)) + "…"
            : parentResponseText
        let baseSys = (systemMessage["content"] as? String) ?? ""
        let focusedSystem: [String: Any] = [
            "role": "system",
            "content": """
            \(baseSys)

            ## Focused Sub-Conversation Thread
            The user double-clicked a specific response from the main conversation to open a focused sub-conversation within the context of the whole chat.
            Use the entire main conversation history for full context, and focus your answers on exploring, clarifying, or building on this anchored response:
            \"\"\"
            \(clippedParent)
            \"\"\"
            """
        ]

        var combined = buildAPIMessages(systemMessage: focusedSystem, messages: mainMessages)
        let subBuilt = buildAPIMessages(systemMessage: focusedSystem, messages: subMessages).dropFirst()

        for turn in subBuilt {
            guard let role = turn["role"] as? String,
                  let text = turn["content"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            if let last = combined.last,
               (last["role"] as? String) == role,
               let prev = last["content"] as? String {
                combined[combined.count - 1]["content"] = prev + "\n\n" + text
            } else {
                combined.append(["role": role, "content": text])
            }
        }
        return combined
    }
}

struct FolderTabColorPreset: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let hex: String   // "#RRGGBB"

    static let presets: [FolderTabColorPreset] = [
        FolderTabColorPreset(id: "blue", name: "Blue", hex: "#2F80ED"),
        FolderTabColorPreset(id: "indigo", name: "Indigo", hex: "#5856D6"),
        FolderTabColorPreset(id: "purple", name: "Purple", hex: "#AF52DE"),
        FolderTabColorPreset(id: "pink", name: "Pink", hex: "#FF2D55"),
        FolderTabColorPreset(id: "red", name: "Red", hex: "#E5484D"),
        FolderTabColorPreset(id: "orange", name: "Orange", hex: "#FF9500"),
        FolderTabColorPreset(id: "amber", name: "Amber", hex: "#D99B00"),
        FolderTabColorPreset(id: "green", name: "Green", hex: "#30A46C"),
        FolderTabColorPreset(id: "teal", name: "Teal", hex: "#12A594"),
        FolderTabColorPreset(id: "slate", name: "Slate", hex: "#64748B")
    ]

    /// Parses a `#RRGGBB` or `RRGGBB` hex string into normalized `(r, g, b)` components (`0...1`).
    static func parseRGB(from rawHex: String?) -> (r: Double, g: Double, b: Double)? {
        guard let raw = rawHex?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let cleaned = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }

    static func hexString(r: Double, g: Double, b: Double) -> String {
        let ri = max(0, min(255, Int((r * 255.0).rounded())))
        let gi = max(0, min(255, Int((g * 255.0).rounded())))
        let bi = max(0, min(255, Int((b * 255.0).rounded())))
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}

struct ConversationFolder: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String
    var icon: String = "folder"
    var colorHex: String? = nil
    var createdAt: Date = Date()

    enum CodingKeys: String, CodingKey {
        case id, name, icon, colorHex, createdAt
    }

    init(
        id: UUID = UUID(),
        name: String,
        icon: String = "folder",
        colorHex: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.colorHex = colorHex
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? "folder"
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    static let availableIcons: [String] = [
        "folder",
        "briefcase",
        "terminal",
        "sparkles",
        "book",
        "star",
        "house",
        "cpu",
        "wrench.and.screwdriver",
        "lightbulb"
    ]
}

enum ConversationSortOrder: String, CaseIterable, Identifiable, Codable {
    case newest
    case oldest
    case titleAZ
    case titleZA
    case mostMessages

    var id: String { rawValue }

    var label: String {
        switch self {
        case .newest: return "Newest First"
        case .oldest: return "Oldest First"
        case .titleAZ: return "Title A–Z"
        case .titleZA: return "Title Z–A"
        case .mostMessages: return "Most Messages"
        }
    }
}

enum SidebarFolderFilter: Hashable {
    case all
    case unfiled
    case archived
    case folder(UUID)
}

/// Persists where the user was last working so Zigvee reopens right where they left off:
/// active conversation, open sub-conversation, selected model/backend, sidebar folder tab,
/// panel layout, working directory, and unsent draft.
struct WorkspaceSessionState: Codable, Equatable {
    var lastSessionID: UUID? = nil
    var lastSubchatParentID: UUID? = nil
    var lastModelKind: String? = nil         // "local", "external", or "mcp"
    var lastModelIdentifier: String? = nil   // GGUF file path, provider rawValue, or MCP server UUID
    var lastFolderFilterKind: String? = nil  // "all", "unfiled", or "folder"
    var lastFolderID: UUID? = nil
    var showSidebar: Bool = true
    var showInspector: Bool = true
    var workingDirectoryPath: String? = nil
    var lastDraftText: String = ""
    var updatedAt: Date = Date()

    enum CodingKeys: String, CodingKey {
        case lastSessionID, lastSubchatParentID, lastModelKind, lastModelIdentifier
        case lastFolderFilterKind, lastFolderID, showSidebar, showInspector
        case workingDirectoryPath, lastDraftText, updatedAt
    }

    init(
        lastSessionID: UUID? = nil,
        lastSubchatParentID: UUID? = nil,
        lastModelKind: String? = nil,
        lastModelIdentifier: String? = nil,
        lastFolderFilterKind: String? = nil,
        lastFolderID: UUID? = nil,
        showSidebar: Bool = true,
        showInspector: Bool = true,
        workingDirectoryPath: String? = nil,
        lastDraftText: String = "",
        updatedAt: Date = Date()
    ) {
        self.lastSessionID = lastSessionID
        self.lastSubchatParentID = lastSubchatParentID
        self.lastModelKind = lastModelKind
        self.lastModelIdentifier = lastModelIdentifier
        self.lastFolderFilterKind = lastFolderFilterKind
        self.lastFolderID = lastFolderID
        self.showSidebar = showSidebar
        self.showInspector = showInspector
        self.workingDirectoryPath = workingDirectoryPath
        self.lastDraftText = lastDraftText
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastSessionID = try c.decodeIfPresent(UUID.self, forKey: .lastSessionID)
        lastSubchatParentID = try c.decodeIfPresent(UUID.self, forKey: .lastSubchatParentID)
        lastModelKind = try c.decodeIfPresent(String.self, forKey: .lastModelKind)
        lastModelIdentifier = try c.decodeIfPresent(String.self, forKey: .lastModelIdentifier)
        lastFolderFilterKind = try c.decodeIfPresent(String.self, forKey: .lastFolderFilterKind)
        lastFolderID = try c.decodeIfPresent(UUID.self, forKey: .lastFolderID)
        showSidebar = try c.decodeIfPresent(Bool.self, forKey: .showSidebar) ?? true
        showInspector = try c.decodeIfPresent(Bool.self, forKey: .showInspector) ?? true
        workingDirectoryPath = try c.decodeIfPresent(String.self, forKey: .workingDirectoryPath)
        lastDraftText = try c.decodeIfPresent(String.self, forKey: .lastDraftText) ?? ""
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

final class WorkspaceStateStore {
    let fileURL: URL
    let databaseURL: URL
    private let database: ZigveeDatabase?

    init(directory: URL, databaseURL: URL? = nil) {
        let std = directory.standardizedFileURL
        self.fileURL = std.appendingPathComponent("workspace_state.json")
        let resolvedDB: URL
        if let databaseURL {
            resolvedDB = databaseURL.standardizedFileURL
        } else if std == StorageLocations.directory(for: .chatHistory).standardizedFileURL {
            resolvedDB = ZigveeDatabase.defaultDatabaseURL
        } else {
            resolvedDB = std.appendingPathComponent("zigvee.db")
        }
        self.databaseURL = resolvedDB
        self.database = try? ZigveeDatabase.shared(at: resolvedDB)
    }

    func load() -> WorkspaceSessionState? {
        if let json = database?.getKV(namespace: "macos", key: "workspace_state"),
           let data = json.data(using: .utf8),
           let state = try? JSONDecoder().decode(WorkspaceSessionState.self, from: data) {
            return state
        }
        // One-time migration from legacy workspace_state.json
        guard let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(WorkspaceSessionState.self, from: data) else {
            return nil
        }
        save(state)
        return state
    }

    func save(_ state: WorkspaceSessionState) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(state)
            if let db = database, let json = String(data: data, encoding: .utf8) {
                try db.setKV(namespace: "macos", key: "workspace_state", json: json)
                return
            }
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Non-fatal persistence error
        }
    }
}

struct SavedChatSession: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var title: String
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var modelName: String
    var messages: [PersistedChatMessage]
    var folderID: UUID? = nil
    var isPinned: Bool = false
    var hasCustomTitle: Bool = false
    var tags: [String] = []
    var agyConversationID: String? = nil
    var isArchived: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, title, createdAt, updatedAt, modelName, messages, folderID, isPinned, hasCustomTitle, tags, agyConversationID, isArchived
    }

    init(
        id: UUID = UUID(),
        title: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        modelName: String,
        messages: [PersistedChatMessage],
        folderID: UUID? = nil,
        isPinned: Bool = false,
        hasCustomTitle: Bool = false,
        tags: [String] = [],
        agyConversationID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.modelName = modelName
        self.messages = messages
        self.folderID = folderID
        self.isPinned = isPinned
        self.hasCustomTitle = hasCustomTitle
        self.tags = ChatHistoryStore.normalizeTags(tags)
        self.agyConversationID = agyConversationID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decode(String.self, forKey: .title)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        modelName = try c.decodeIfPresent(String.self, forKey: .modelName) ?? "Zigvee"
        messages = try c.decodeIfPresent([PersistedChatMessage].self, forKey: .messages) ?? []
        folderID = try c.decodeIfPresent(UUID.self, forKey: .folderID)
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        hasCustomTitle = try c.decodeIfPresent(Bool.self, forKey: .hasCustomTitle) ?? false
        tags = ChatHistoryStore.normalizeTags(try c.decodeIfPresent([String].self, forKey: .tags) ?? [])
        agyConversationID = try c.decodeIfPresent(String.self, forKey: .agyConversationID)
        isArchived = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
    }
}

struct ToolExecutionRecord: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var toolName: String
    var preview: String
    var status: String   // "Allowed", "Auto-approved", "Denied", "Cancelled"
    var summary: String
}

struct TokenUsageCounters: Codable, Equatable {
    var promptTokens: Int = 0
    var completionTokens: Int = 0
    var requests: Int = 0

    var totalTokens: Int {
        promptTokens + completionTokens
    }

    mutating func add(prompt: Int, completion: Int) {
        promptTokens += max(0, prompt)
        completionTokens += max(0, completion)
        requests += 1
    }
}

struct TokenUsageLedger: Codable, Equatable {
    var local = TokenUsageCounters()
    var cloudTotal = TokenUsageCounters()
    var cloudByProvider: [String: TokenUsageCounters] = [:]
    var updatedAt: Date = Date()

    var grandTotalTokens: Int {
        local.totalTokens + cloudTotal.totalTokens
    }

    mutating func record(isCloud: Bool, providerKey: String?, promptTokens: Int, completionTokens: Int) {
        let p = max(0, promptTokens)
        let c = max(0, completionTokens)
        guard p > 0 || c > 0 else { return }
        if isCloud {
            cloudTotal.add(prompt: p, completion: c)
            if let key = providerKey, !key.isEmpty {
                var entry = cloudByProvider[key] ?? TokenUsageCounters()
                entry.add(prompt: p, completion: c)
                cloudByProvider[key] = entry
            }
        } else {
            local.add(prompt: p, completion: c)
        }
        updatedAt = Date()
    }

    mutating func reset() {
        local = TokenUsageCounters()
        cloudTotal = TokenUsageCounters()
        cloudByProvider = [:]
        updatedAt = Date()
    }

    static func formatCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.2fM", Double(count) / 1_000_000.0)
        }
        if count >= 10_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.2fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }
}

struct PersistedHistoryArchive: Codable {
    var sessions: [SavedChatSession] = []
    var toolRecords: [ToolExecutionRecord] = []
    var folders: [ConversationFolder] = []
    var tokenUsage: TokenUsageLedger = TokenUsageLedger()

    enum CodingKeys: String, CodingKey {
        case sessions, toolRecords, folders, tokenUsage
    }

    init(
        sessions: [SavedChatSession] = [],
        toolRecords: [ToolExecutionRecord] = [],
        folders: [ConversationFolder] = [],
        tokenUsage: TokenUsageLedger = TokenUsageLedger()
    ) {
        self.sessions = sessions
        self.toolRecords = toolRecords
        self.folders = folders
        self.tokenUsage = tokenUsage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessions = try c.decodeIfPresent([SavedChatSession].self, forKey: .sessions) ?? []
        toolRecords = try c.decodeIfPresent([ToolExecutionRecord].self, forKey: .toolRecords) ?? []
        folders = try c.decodeIfPresent([ConversationFolder].self, forKey: .folders) ?? []
        tokenUsage = try c.decodeIfPresent(TokenUsageLedger.self, forKey: .tokenUsage) ?? TokenUsageLedger()
    }
}

extension Notification.Name {
    static let localAIStorageLocationsDidChange = Notification.Name("LocalAIStorageLocationsDidChange")
}

/// Configurable user-chosen save directories under File → Settings & Models (`⌘,`).
enum StorageLocationKind: String, CaseIterable, Identifiable {
    case llmModels
    case imageModels
    case generatedMedia
    case memoryFiles
    case chatHistory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .llmModels: return "LLM Models (.gguf)"
        case .imageModels: return "Image Models (.gguf / .safetensors)"
        case .generatedMedia: return "Generated Media (Images)"
        case .memoryFiles: return "Markdown Memory (.md)"
        case .chatHistory: return "Chat & Tool History"
        }
    }

    var systemImage: String {
        switch self {
        case .llmModels: return "cpu"
        case .imageModels: return "photo.artframe"
        case .generatedMedia: return "photo.stack"
        case .memoryFiles: return "doc.text"
        case .chatHistory: return "clock.arrow.circlepath"
        }
    }

    var userDefaultsKey: String {
        "zigvee_storage_\(rawValue)"
    }

    var defaultPathString: String {
        switch self {
        case .llmModels: return "~/Downloads/source/llm_modles"
        case .imageModels: return "~/Downloads/source/image_models"
        case .generatedMedia: return "~/Documents/Zigvee/media"
        case .memoryFiles: return "~/Documents/Zigvee/memory"
        case .chatHistory: return "~/Documents/Zigvee/history"
        }
    }

    var defaultDirectory: URL {
        expandPath(defaultPathString).standardizedFileURL
    }
}

enum StorageLocations {
    static func directory(for kind: StorageLocationKind, defaults: UserDefaults = .standard) -> URL {
        if let raw = defaults.string(forKey: kind.userDefaultsKey),
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return expandPath(raw).standardizedFileURL
        }
        return kind.defaultDirectory
    }

    static func isCustomized(_ kind: StorageLocationKind, defaults: UserDefaults = .standard) -> Bool {
        guard let raw = defaults.string(forKey: kind.userDefaultsKey),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return expandPath(raw).standardizedFileURL != kind.defaultDirectory
    }

    static func setDirectory(_ url: URL?, for kind: StorageLocationKind, defaults: UserDefaults = .standard) {
        if let url {
            let std = url.standardizedFileURL
            try? FileManager.default.createDirectory(at: std, withIntermediateDirectories: true)
            defaults.set(std.path, forKey: kind.userDefaultsKey)
        } else {
            defaults.removeObject(forKey: kind.userDefaultsKey)
        }
        NotificationCenter.default.post(name: .localAIStorageLocationsDidChange, object: kind.rawValue)
    }

    static func resetAll(defaults: UserDefaults = .standard) {
        for kind in StorageLocationKind.allCases {
            defaults.removeObject(forKey: kind.userDefaultsKey)
        }
        NotificationCenter.default.post(name: .localAIStorageLocationsDidChange, object: nil)
    }

    static func displayPath(for url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.standardizedFileURL.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}

/// Manages persistent chat session history, conversation folders, tool execution logs, and Markdown/JSON conversation import & export.
/// Persists all data inside `zigvee.db` with automatic one-time migration from legacy `history.json`.
final class ChatHistoryStore {
    static var shared: ChatHistoryStore {
        ChatHistoryStore(
            directory: StorageLocations.directory(for: .chatHistory),
            databaseURL: ZigveeDatabase.defaultDatabaseURL
        )
    }

    let directory: URL
    let databaseURL: URL
    private let archiveURL: URL
    private let database: ZigveeDatabase?

    init(directory: URL, databaseURL: URL? = nil) {
        let std = directory.standardizedFileURL
        self.directory = std
        self.archiveURL = std.appendingPathComponent("history.json")
        let resolvedDB: URL
        if let databaseURL {
            resolvedDB = databaseURL.standardizedFileURL
        } else if std == StorageLocations.directory(for: .chatHistory).standardizedFileURL {
            resolvedDB = ZigveeDatabase.defaultDatabaseURL
        } else {
            resolvedDB = std.appendingPathComponent("zigvee.db")
        }
        self.databaseURL = resolvedDB
        self.database = try? ZigveeDatabase.shared(at: resolvedDB)
    }

    func loadArchive() -> PersistedHistoryArchive {
        if let json = database?.getKV(namespace: "macos", key: "history_archive"),
           let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(PersistedHistoryArchive.self, from: data) {
            return decoded
        }
        // Automatic one-time migration from legacy history.json
        if let data = try? Data(contentsOf: archiveURL),
           let decoded = try? JSONDecoder().decode(PersistedHistoryArchive.self, from: data) {
            saveArchive(decoded)
            return decoded
        }
        return PersistedHistoryArchive()
    }

    func saveArchive(_ archive: PersistedHistoryArchive) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(archive)
            if let db = database, let json = String(data: data, encoding: .utf8) {
                try db.setKV(namespace: "macos", key: "history_archive", json: json)
                // Mirror structured folders & conversations into SQLite relational tables for querying
                let folderDicts: [[String: Any]] = archive.folders.enumerated().map { idx, f in
                    var d: [String: Any] = ["id": f.id.uuidString, "name": f.name, "icon": f.icon, "sortOrder": idx]
                    if let color = f.colorHex { d["colorHex"] = color }
                    return d
                }
                try? db.replaceFolders(folderDicts)
                let iso = ISO8601DateFormatter()
                let keepIDs = Set(archive.sessions.map { $0.id.uuidString })
                for existingPayload in db.listConversationPayloads() {
                    if let pData = existingPayload.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: pData) as? [String: Any],
                       let eid = obj["id"] as? String,
                       obj["macosSession"] as? Bool == true,
                       !keepIDs.contains(eid) {
                        try? db.deleteConversation(id: eid)
                    }
                }
                for s in archive.sessions {
                    if let sData = try? encoder.encode(s),
                       var sObj = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any] {
                        sObj["macosSession"] = true
                        if let mergedData = try? JSONSerialization.data(withJSONObject: sObj, options: [.sortedKeys]),
                           let payloadStr = String(data: mergedData, encoding: .utf8) {
                            let tagsData = (try? JSONSerialization.data(withJSONObject: s.tags)) ?? Data("[]".utf8)
                            let tagsStr = String(data: tagsData, encoding: .utf8) ?? "[]"
                            try? db.upsertConversation(
                                id: s.id.uuidString,
                                title: s.title,
                                folderId: s.folderID?.uuidString ?? "",
                                provider: "macos",
                                model: s.modelName,
                                pinned: s.isPinned,
                                tagsJSON: tagsStr,
                                payloadJSON: payloadStr,
                                createdAt: iso.string(from: s.createdAt),
                                updatedAt: iso.string(from: s.updatedAt)
                            )
                        }
                    }
                }
                return
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: archiveURL, options: .atomic)
        } catch {
            // Non-fatal persistence failure
        }
    }

    func upsertSession(_ session: SavedChatSession) -> PersistedHistoryArchive {
        var archive = loadArchive()
        var updated = session
        if let idx = archive.sessions.firstIndex(where: { $0.id == session.id }) {
            let existing = archive.sessions[idx]
            // Preserve custom title, folder assignment, and pin state if caller didn't override them
            if existing.hasCustomTitle && !updated.hasCustomTitle {
                updated.title = existing.title
                updated.hasCustomTitle = true
            }
            if updated.folderID == nil && existing.folderID != nil {
                updated.folderID = existing.folderID
            }
            if !updated.isPinned && existing.isPinned {
                updated.isPinned = true
            }
            if existing.isArchived { updated.isArchived = true }
            if updated.tags.isEmpty && !existing.tags.isEmpty {
                updated.tags = existing.tags
            }
            if (updated.agyConversationID?.isEmpty ?? true), let existingAgy = existing.agyConversationID, !existingAgy.isEmpty {
                updated.agyConversationID = existingAgy
            }
            archive.sessions[idx] = updated
        } else {
            archive.sessions.insert(updated, at: 0)
        }
        archive.sessions.sort { $0.updatedAt > $1.updatedAt }
        if archive.sessions.count > 200 {
            var kept = 0 // archived chats are kept on purpose, so they do not count
            archive.sessions = archive.sessions.filter { session in
                if session.isArchived { return true }
                kept += 1
                return kept <= 200
            }
        }
        saveArchive(archive)
        return archive
    }

    func deleteSession(id: UUID) -> PersistedHistoryArchive {
        var archive = loadArchive()
        archive.sessions.removeAll { $0.id == id }
        saveArchive(archive)
        return archive
    }

    func moveSession(id: UUID, toFolder folderID: UUID?) -> PersistedHistoryArchive {
        var archive = loadArchive()
        if let idx = archive.sessions.firstIndex(where: { $0.id == id }) {
            archive.sessions[idx].folderID = folderID
            saveArchive(archive)
        }
        return archive
    }

    func renameSession(id: UUID, title: String) -> PersistedHistoryArchive {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var archive = loadArchive()
        guard !trimmed.isEmpty else { return archive }
        if let idx = archive.sessions.firstIndex(where: { $0.id == id }) {
            archive.sessions[idx].title = trimmed
            archive.sessions[idx].hasCustomTitle = true
            saveArchive(archive)
        }
        return archive
    }

    func toggleArchiveSession(id: UUID) -> PersistedHistoryArchive {
        var archive = loadArchive()
        if let idx = archive.sessions.firstIndex(where: { $0.id == id }) {
            archive.sessions[idx].isArchived.toggle()
            saveArchive(archive)
        }
        return archive
    }

    func togglePinSession(id: UUID) -> PersistedHistoryArchive {
        var archive = loadArchive()
        if let idx = archive.sessions.firstIndex(where: { $0.id == id }) {
            archive.sessions[idx].isPinned.toggle()
            saveArchive(archive)
        }
        return archive
    }

    // MARK: - Conversation Tags

    static func normalizeTags(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for item in raw {
            let trimmed = item
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if !seen.contains(key) {
                seen.insert(key)
                out.append(trimmed)
            }
        }
        return out
    }

    func setTags(_ tags: [String], for sessionID: UUID) -> PersistedHistoryArchive {
        var archive = loadArchive()
        if let idx = archive.sessions.firstIndex(where: { $0.id == sessionID }) {
            archive.sessions[idx].tags = Self.normalizeTags(tags)
            saveArchive(archive)
        }
        return archive
    }

    func addTag(_ rawTag: String, to sessionID: UUID) -> PersistedHistoryArchive {
        let parts = rawTag.split(separator: ",").map(String.init)
        var archive = loadArchive()
        if let idx = archive.sessions.firstIndex(where: { $0.id == sessionID }) {
            var current = archive.sessions[idx].tags
            current.append(contentsOf: parts)
            archive.sessions[idx].tags = Self.normalizeTags(current)
            saveArchive(archive)
        }
        return archive
    }

    func removeTag(_ tag: String, from sessionID: UUID) -> PersistedHistoryArchive {
        let key = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var archive = loadArchive()
        if let idx = archive.sessions.firstIndex(where: { $0.id == sessionID }) {
            archive.sessions[idx].tags.removeAll { $0.lowercased() == key }
            saveArchive(archive)
        }
        return archive
    }

    // MARK: - Folders

    func createFolder(name: String, icon: String = "folder", colorHex: String? = nil) -> (folder: ConversationFolder, archive: PersistedHistoryArchive) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHex = colorHex?.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = ConversationFolder(
            name: cleanName.isEmpty ? "New Folder" : cleanName,
            icon: icon.isEmpty ? "folder" : icon,
            colorHex: (cleanHex?.isEmpty == false) ? cleanHex : nil
        )
        var archive = loadArchive()
        archive.folders.append(folder)
        saveArchive(archive)
        return (folder, archive)
    }

    func renameFolder(id: UUID, name: String, icon: String? = nil, colorHex: String?? = nil) -> PersistedHistoryArchive {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var archive = loadArchive()
        if let idx = archive.folders.firstIndex(where: { $0.id == id }) {
            if !cleanName.isEmpty {
                archive.folders[idx].name = cleanName
            }
            if let icon, !icon.isEmpty {
                archive.folders[idx].icon = icon
            }
            if let updatedColor = colorHex {
                let clean = updatedColor?.trimmingCharacters(in: .whitespacesAndNewlines)
                archive.folders[idx].colorHex = (clean?.isEmpty == false) ? clean : nil
            }
            saveArchive(archive)
        }
        return archive
    }

    func setFolderColor(id: UUID, colorHex: String?) -> PersistedHistoryArchive {
        var archive = loadArchive()
        if let idx = archive.folders.firstIndex(where: { $0.id == id }) {
            let clean = colorHex?.trimmingCharacters(in: .whitespacesAndNewlines)
            archive.folders[idx].colorHex = (clean?.isEmpty == false) ? clean : nil
            saveArchive(archive)
        }
        return archive
    }

    func deleteFolder(id: UUID) -> PersistedHistoryArchive {
        var archive = loadArchive()
        archive.folders.removeAll { $0.id == id }
        // Move any conversations in the deleted folder back to Unfiled so nothing is lost
        for i in archive.sessions.indices where archive.sessions[i].folderID == id {
            archive.sessions[i].folderID = nil
        }
        saveArchive(archive)
        return archive
    }

    // MARK: - Filtering & Sorting

    static func filteredAndSortedSessions(
        _ sessions: [SavedChatSession],
        filter: SidebarFolderFilter,
        searchQuery: String,
        sortOrder: ConversationSortOrder,
        selectedTag: String? = nil
    ) -> [SavedChatSession] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tagFilter = selectedTag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = sessions.filter { session in
            if session.isArchived != (filter == .archived) { return false }
            switch filter {
            case .all, .archived:
                break
            case .unfiled:
                if session.folderID != nil { return false }
            case .folder(let targetID):
                if session.folderID != targetID { return false }
            }

            if let tf = tagFilter, !tf.isEmpty {
                if !session.tags.contains(where: { $0.lowercased() == tf }) {
                    return false
                }
            }

            if !query.isEmpty {
                let cleanQuery = query.hasPrefix("#") ? String(query.dropFirst()) : query
                let titleMatch = session.title.lowercased().contains(query)
                let modelMatch = session.modelName.lowercased().contains(query)
                let tagMatch = session.tags.contains { $0.lowercased().contains(cleanQuery) }
                let bodyMatch = session.messages.contains { $0.content.lowercased().contains(query) }
                if !(titleMatch || modelMatch || tagMatch || bodyMatch) {
                    return false
                }
            }
            return true
        }

        return filtered.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned && !rhs.isPinned
            }
            switch sortOrder {
            case .newest:
                return lhs.updatedAt > rhs.updatedAt
            case .oldest:
                return lhs.updatedAt < rhs.updatedAt
            case .titleAZ:
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            case .titleZA:
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedDescending
            case .mostMessages:
                if lhs.messages.count != rhs.messages.count {
                    return lhs.messages.count > rhs.messages.count
                }
                return lhs.updatedAt > rhs.updatedAt
            }
        }
    }

    // MARK: - Token Usage Ledger

    func recordTokenUsage(
        isCloud: Bool,
        providerKey: String?,
        promptTokens: Int,
        completionTokens: Int
    ) -> PersistedHistoryArchive {
        var archive = loadArchive()
        archive.tokenUsage.record(
            isCloud: isCloud,
            providerKey: providerKey,
            promptTokens: promptTokens,
            completionTokens: completionTokens
        )
        saveArchive(archive)
        return archive
    }

    func resetTokenUsage() -> PersistedHistoryArchive {
        var archive = loadArchive()
        archive.tokenUsage.reset()
        saveArchive(archive)
        return archive
    }

    // MARK: - Tool Records

    func appendToolRecord(_ record: ToolExecutionRecord) -> PersistedHistoryArchive {
        var archive = loadArchive()
        archive.toolRecords.insert(record, at: 0)
        if archive.toolRecords.count > 250 {
            archive.toolRecords = Array(archive.toolRecords.prefix(250))
        }
        saveArchive(archive)
        return archive
    }

    func clearToolRecords() -> PersistedHistoryArchive {
        var archive = loadArchive()
        archive.toolRecords.removeAll()
        saveArchive(archive)
        return archive
    }

    // MARK: - Conversation Export / Import (.md & .json)

    static func exportMarkdown(messages: [PersistedChatMessage], modelName: String) -> String {
        var lines: [String] = [
            "# Zigvee Conversation",
            "",
            "- Model: `\(modelName)`",
            "- Exported: \(ISO8601DateFormatter().string(from: Date()))",
            ""
        ]
        for msg in messages {
            switch msg.role {
            case .user:
                lines.append("## User\n\n\(msg.content)\n")
            case .assistant:
                var body = msg.content
                if !msg.thinking.isEmpty {
                    body = "<details><summary>Thinking</summary>\n\n\(msg.thinking)\n</details>\n\n" + body
                }
                lines.append("## Assistant\n\n\(body)\n")
            case .tool:
                let label = msg.toolName ?? "tool"
                lines.append("## Tool (`\(label)`)\n\n\(msg.content)\n")
            case .error:
                lines.append("## Error\n\n\(msg.content)\n")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func exportJSON(messages: [PersistedChatMessage], modelName: String, title: String) throws -> Data {
        let session = SavedChatSession(title: title, modelName: modelName, messages: messages)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(session)
    }

    /// Imports a previously exported `.json` session or Markdown (`.md`) transcript (`## User` / `## Assistant`).
    static func importMessages(from url: URL) throws -> (title: String, messages: [PersistedChatMessage]) {
        let ext = url.pathExtension.lowercased()
        let fallbackTitle = url.deletingPathExtension().lastPathComponent

        if ext == "json" {
            let data = try Data(contentsOf: url)
            if let session = try? JSONDecoder().decode(SavedChatSession.self, from: data) {
                return (session.title, session.messages)
            }
            if let list = try? JSONDecoder().decode([PersistedChatMessage].self, from: data) {
                return (fallbackTitle, list)
            }
            throw NSError(
                domain: "ChatHistoryStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unrecognized JSON conversation format."]
            )
        }

        // Parse Markdown transcript (`## User`, `## Assistant`, `## Tool (...)`)
        let raw = try String(contentsOf: url, encoding: .utf8)
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var imported: [PersistedChatMessage] = []
        var currentRole: PersistedChatMessage.Role?
        var currentToolName: String?
        var buffer: [String] = []

        func flush() {
            guard let role = currentRole else { return }
            let body = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                imported.append(PersistedChatMessage(role: role, content: body, toolName: currentToolName))
            }
            buffer.removeAll()
            currentToolName = nil
        }

        for line in lines {
            if line.hasPrefix("## ") {
                let heading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                let lower = heading.lowercased()
                if lower == "user" {
                    flush()
                    currentRole = .user
                    continue
                } else if lower == "assistant" {
                    flush()
                    currentRole = .assistant
                    continue
                } else if lower.hasPrefix("tool") {
                    flush()
                    currentRole = .tool
                    if let s = heading.firstIndex(of: "`"), let e = heading[heading.index(after: s)...].firstIndex(of: "`") {
                        currentToolName = String(heading[heading.index(after: s)..<e])
                    } else {
                        currentToolName = "tool"
                    }
                    continue
                } else if lower == "system" {
                    flush()
                    currentRole = nil
                    continue
                }
            }
            if currentRole != nil {
                buffer.append(line)
            }
        }
        flush()

        if imported.isEmpty {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                imported.append(PersistedChatMessage(role: .user, content: trimmed))
            }
        }

        return (fallbackTitle, imported)
    }
}
