import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

struct ChatMessageItem: Identifiable {
    enum Role {
        case user
        case assistant
        case tool
        case error
    }

    var id = UUID()
    let role: Role
    var content: String
    var thinking: String = ""
    var stats: String = ""
    var toolName: String?
    var modelLabel: String? = nil
    var contextContent: String? = nil
    var attachmentLabels: [String] = []
    var generatedImagePaths: [String] = []
    var subMessages: [ChatMessageItem] = []
    var sources: [ChatAssist.Source] = []
    // Runtime-only progress state for live "Creating image…" ETA display
    var imageGenStartedAt: Date? = nil
    var imageGenEstimatedSeconds: Double? = nil
    var imageGenProgressLabel: String? = nil
}

struct PendingToolApproval: Identifiable {
    let id = UUID()
    let name: String
    let preview: String
    let continuation: CheckedContinuation<LocalTools.ConfirmationDecision, Never>
}

/// Coordinates local Apple Silicon Metal `NativeLlamaActor` residency across multiple open macOS windows.
/// - Windows selecting the same `.gguf` safely share the loaded Metal actor (0 duplicate RAM).
/// - Switching one window to Cloud/MCP/Media never unloads a local Metal model still in use by another window.
/// - Loading a different local `.gguf` unloads the old one first so 8 GB unified-memory Macs never OOM.
@MainActor
final class SharedLocalMetalPool {
    static let shared = SharedLocalMetalPool()

    private(set) var currentEngine: NativeLlamaActor?
    private(set) var currentURL: URL?
    private(set) var currentCtxSize: Int = 0
    private(set) var currentDesc: String = ""
    private var activeWindowIDs: Set<UUID> = []

    func acquire(url: URL, ctxSize: Int, windowID: UUID) async throws -> (engine: NativeLlamaActor, desc: String) {
        if let existing = currentEngine, currentURL == url, currentCtxSize == ctxSize {
            activeWindowIDs.insert(windowID)
            return (existing, currentDesc)
        }

        // Unload prior local model off the main thread before allocating another GGUF in unified memory
        if let previous = currentEngine {
            currentEngine = nil
            currentURL = nil
            currentCtxSize = 0
            currentDesc = ""
            activeWindowIDs.removeAll()
            previous.requestAbort()
            await Task.detached(priority: .userInitiated) {
                previous.releaseResourcesSync()
            }.value
            try? await Task.sleep(nanoseconds: 80_000_000)
        }

        let (loaded, desc) = try await Task.detached(priority: .userInitiated) {
            let actor = try NativeLlamaActor(modelPath: url, ctxSize: ctxSize, gpuLayers: 99, verbose: false)
            let d = await actor.modelDescription()
            return (actor, d)
        }.value

        currentEngine = loaded
        currentURL = url
        currentCtxSize = ctxSize
        currentDesc = desc
        activeWindowIDs = [windowID]
        return (loaded, desc)
    }

    func releaseReference(windowID: UUID) async {
        activeWindowIDs.remove(windowID)
        guard activeWindowIDs.isEmpty, let old = currentEngine else { return }
        currentEngine = nil
        currentURL = nil
        currentCtxSize = 0
        currentDesc = ""
        await Task.detached(priority: .userInitiated) {
            old.releaseResourcesSync()
        }.value
    }

    func shutdownAll() {
        activeWindowIDs.removeAll()
        if let old = currentEngine {
            currentEngine = nil
            currentURL = nil
            currentCtxSize = 0
            currentDesc = ""
            old.requestAbort()
            old.releaseResourcesSync()
        }
        NativeLlamaActor.shutdownBackend()
    }
}

@MainActor
final class ChatViewModel: ObservableObject {
    let windowID = UUID()
    let isSecondaryWindow: Bool
    @Published var messages: [ChatMessageItem] = []
    @Published var inputText: String = ""
    @Published var pendingAttachments: [ChatAttachment] = []
    @Published var availableModels: [URL] = []
    @Published var selectedModelURL: URL?
    @Published var activeSelection: ModelSelection?
    @Published var modelStatus: String = "Loading model…"
    @Published var isLoadingModel: Bool = false
    @Published var isGenerating: Bool = false
    @Published var enableThinking: Bool = false
    @Published var enableTools: Bool = true
    @Published var libraryMode = LookupMode(rawValue: UserDefaults.standard.string(forKey: "zigvee_library_mode") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(libraryMode.rawValue, forKey: "zigvee_library_mode") }
    }
    @Published var webMode = LookupMode(rawValue: UserDefaults.standard.string(forKey: "zigvee_web_mode") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(webMode.rawValue, forKey: "zigvee_web_mode") }
    }
    @Published var youDecide = UserDefaults.standard.bool(forKey: "zigvee_you_decide") {
        didSet { UserDefaults.standard.set(youDecide, forKey: "zigvee_you_decide") }
    }
    @Published var autoModel = UserDefaults.standard.bool(forKey: "zigvee_auto_model") {
        didSet { UserDefaults.standard.set(autoModel, forKey: "zigvee_auto_model") }
    }
    @Published var reasoningModelKey = UserDefaults.standard.string(forKey: "zigvee_reasoning_model") ?? "" {
        didSet { UserDefaults.standard.set(reasoningModelKey, forKey: "zigvee_reasoning_model") }
    }
    /// The model to go back to after the reasoning model answered.
    private var everydaySelection: ModelSelection?
    @Published var isMediaMode: Bool = false
    @Published var autoApproveMemory: Bool = UserDefaults.standard.object(forKey: "zigvee_auto_approve_memory") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoApproveMemory, forKey: "zigvee_auto_approve_memory")
        }
    }
    @Published var appearance: AppAppearance = {
        if let raw = UserDefaults.standard.string(forKey: "zigvee_appearance"),
           let parsed = AppAppearance(rawValue: raw) {
            return parsed
        }
        return .system
    }() {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "zigvee_appearance")
            applyAppearance()
        }
    }
    @Published var memoryFiles: [MemoryFileInfo] = []
    @Published var savedSessions: [SavedChatSession] = []
    @Published var folders: [ConversationFolder] = []
    @Published var toolHistory: [ToolExecutionRecord] = []
    @Published var tokenUsage: TokenUsageLedger = TokenUsageLedger()
    @Published var sessionTokenUsage: TokenUsageLedger = TokenUsageLedger()
    @Published var selectedFolderFilter: SidebarFolderFilter = .all {
        didSet { saveWorkspaceState() }
    }
    @Published var conversationSortOrder: ConversationSortOrder = {
        if let raw = UserDefaults.standard.string(forKey: "zigvee_sort_order"),
           let parsed = ConversationSortOrder(rawValue: raw) {
            return parsed
        }
        return .newest
    }() {
        didSet {
            UserDefaults.standard.set(conversationSortOrder.rawValue, forKey: "zigvee_sort_order")
        }
    }
    @Published var sidebarSearchText: String = ""
    @Published var selectedTagFilter: String? = nil
    @Published var agyModels: [AgyCLIModelOption] = AgyCLIClient.fallbackModels
    @Published var agySelectedModel: String = UserDefaults.standard.string(forKey: "zigvee_agy_model") ?? "" {
        didSet {
            UserDefaults.standard.set(agySelectedModel, forKey: "zigvee_agy_model")
            if activeSelection == .agyCLI { refreshAgyStatus() }
        }
    }
    @Published var agyEffort: AgyCLIEffort = {
        if let raw = UserDefaults.standard.string(forKey: "zigvee_agy_effort"),
           let parsed = AgyCLIEffort(rawValue: raw) {
            return parsed
        }
        return .medium
    }() {
        didSet {
            UserDefaults.standard.set(agyEffort.rawValue, forKey: "zigvee_agy_effort")
        }
    }
    @Published var agyMode: AgyCLIMode = {
        if let raw = UserDefaults.standard.string(forKey: "zigvee_agy_mode"),
           let parsed = AgyCLIMode(rawValue: raw) {
            return parsed
        }
        return .auto
    }() {
        didSet {
            UserDefaults.standard.set(agyMode.rawValue, forKey: "zigvee_agy_mode")
        }
    }
    @Published var currentAgyConversationID: String = ""
    @Published var agyBinaryAvailable: Bool = AgyCLIClient.findBinary() != nil
    @Published var showSidebar: Bool = true {
        didSet { saveWorkspaceState() }
    }
    @Published var showInspector: Bool = true {
        didSet { saveWorkspaceState() }
    }
    @Published var workingDirectory: URL = {
        let defaultRepo = expandPath("~/Code/zigvee")
        if FileManager.default.fileExists(atPath: defaultRepo.path) {
            return defaultRepo
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }() {
        didSet {
            refreshSystemMessage()
            saveWorkspaceState()
        }
    }
    @Published var showNewFolderSheet: Bool = false
    @Published private(set) var currentSessionID = UUID()
    @Published var showMemorySheet: Bool = false
    @Published var showSettingsSheet: Bool = false
    @Published var showHistorySheet: Bool = false
    @Published var showHelpSheet: Bool = false
    @Published var temperature: Double = 0.7
    @Published var topP: Double = 0.95
    @Published var topK: Int = 40
    @Published var maxOutputTokens: Int = 2048
    @Published var localContextSizeOverride: Int = 0   // 0 = Auto (2048 for >3.6 GB on 8 GB Mac, else 4096)
    @Published private(set) var loadedContextSize: Int = 4096
    @Published private(set) var loadedModelDesc: String = ""
    @Published var customSystemPrompt: String = ChatViewModel.defaultSystemPrompt
    @Published var pendingApproval: PendingToolApproval?
    @Published var activeSubchatParentID: UUID? = nil
    @Published var runningSubchatParentID: UUID? = nil
    @Published var subchatInputText: String = ""
    @Published var isSubchatGenerating: Bool = false
    @Published var mcpServerRunning: Bool = false
    @Published var mcpServerHost: String = "0.0.0.0"
    @Published var mcpServerPortText: String = "8090"
    @Published var mcpServerAPIKey: String = ""
    @Published var mcpServerStatusMessage: String = ""

    static let defaultSystemPrompt = "You are a helpful, concise, and accurate local AI assistant."

    private var baseSystemPrompt: String {
        let trimmed = customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let core = trimmed.isEmpty ? Self.defaultSystemPrompt : trimmed
        return "\(core)\nCurrent working directory: \(workingDirectory.path)"
    }

    @Published var storageRevision: Int = 0
    var memoryStore: MemoryStore
    var historyStore: ChatHistoryStore
    var workspaceStore: WorkspaceStateStore
    private var isRestoringWorkspace: Bool = false
    private var storageChangeObserver: NSObjectProtocol?
    private let usesDefaultStorageLocations: Bool
    let voice = VoiceController()
    let externalAPIs: ExternalAPISettingsStore
    let mcpStore: MCPSettingsStore
    var modelsDir: URL = StorageLocations.directory(for: .llmModels)
    lazy var downloader: ModelDownloadManager = {
        let mgr = ModelDownloadManager(modelsDir: modelsDir)
        mgr.onModelsChanged = { [weak self] in
            self?.refreshModels()
        }
        return mgr
    }()
    lazy var mediaManager: MediaManagerViewModel = {
        let mgr = MediaManagerViewModel(externalAPIs: externalAPIs, mcpStore: mcpStore)
        mgr.onAttachImageToChat = { [weak self] url in
            self?.addAttachments(urls: [url])
        }
        return mgr
    }()
    private final class ThreadSafeEngineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: (engine: NativeLlamaActor, modelName: String)?
        func set(_ value: (engine: NativeLlamaActor, modelName: String)?) {
            lock.lock()
            current = value
            lock.unlock()
        }
        func get() -> (engine: NativeLlamaActor, modelName: String)? {
            lock.lock()
            defer { lock.unlock() }
            return current
        }
    }

    private let mcpEngineBox = ThreadSafeEngineBox()
    private var builtInMCPServer: BuiltInMCPServer?
    private var engine: NativeLlamaActor? {
        didSet {
            if let eng = engine {
                mcpEngineBox.set((eng, selectedModelURL?.lastPathComponent ?? "local-gguf"))
            } else {
                mcpEngineBox.set(nil)
            }
        }
    }
    private var apiMessages: [[String: Any]] = []
    private var approvedTools: Set<String> = []
    private var activeTask: Task<Void, Never>?
    private var subchatTask: Task<Void, Never>?
    private var modelSwitchTask: Task<Void, Never>?
    private var modelSwitchGeneration: UInt64 = 0
    private var currentSessionCreatedAt = Date()
    private var currentSessionFolderID: UUID? = nil

    init(
        memoryStore: MemoryStore? = nil,
        historyStore: ChatHistoryStore? = nil,
        externalAPIs: ExternalAPISettingsStore? = nil,
        mcpStore: MCPSettingsStore? = nil,
        autoLoadModel: Bool = true,
        isSecondaryWindow: Bool = false
    ) {
        self.isSecondaryWindow = isSecondaryWindow
        self.usesDefaultStorageLocations = (memoryStore == nil && historyStore == nil)
        let resolvedMem = memoryStore ?? MemoryStore.shared
        let resolvedHist = historyStore ?? ChatHistoryStore.shared
        self.memoryStore = resolvedMem
        self.historyStore = resolvedHist
        self.workspaceStore = WorkspaceStateStore(directory: resolvedHist.directory)
        self.modelsDir = StorageLocations.directory(for: .llmModels)
        self.externalAPIs = externalAPIs ?? ExternalAPISettingsStore()
        self.mcpStore = mcpStore ?? MCPSettingsStore()
        voice.onTranscriptUpdate = { [weak self] transcript in
            self?.inputText = transcript
        }
        voice.onAutoSend = { [weak self] transcript in
            guard let self else { return }
            self.inputText = transcript
            self.sendMessage()
        }
        if usesDefaultStorageLocations {
            storageChangeObserver = NotificationCenter.default.addObserver(
                forName: .localAIStorageLocationsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadStorageLocations()
                }
            }
        }
        if usesDefaultStorageLocations {
            let databaseURL = resolvedMem.databaseURL
            Task.detached(priority: .utility) { ZigveeRuntime.activate(databaseURL: databaseURL) }
        }
        refreshMemoryFiles()
        refreshHistory()
        applyAppearance()
        refreshModels()

        // Only the primary window restores the last active conversation & workspace state;
        // secondary windows (File → New Window / ⌘N) start fresh and completely independent!
        let restoredSelection: ModelSelection? = isSecondaryWindow ? nil : restoreLastWorkspaceState()
        if apiMessages.isEmpty {
            apiMessages = [ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: enableTools, memoryStore: memoryStore, youDecide: youDecide)]
        }

        if autoLoadModel {
            if let restored = restoredSelection {
                selectModel(restored)
            } else if isSecondaryWindow, let sharedURL = SharedLocalMetalPool.shared.currentURL {
                // Instantly share the already-loaded local Metal model without reloading or interrupting Window 1
                selectModel(.local(sharedURL))
            } else if let initial = selectedModelURL {
                selectModel(.local(initial))
            } else if let firstCloud = ExternalAPIProvider.allCases.first(where: { self.externalAPIs.hasKey(for: $0) }) {
                selectModel(.external(firstCloud))
            } else {
                modelStatus = "No .gguf model found — click Open GGUF or select an External API"
            }
        }
    }

    deinit {
        if let obs = storageChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func storageDirectory(for kind: StorageLocationKind) -> URL {
        StorageLocations.directory(for: kind)
    }

    func chooseStorageLocation(for kind: StorageLocationKind) {
        let panel = NSOpenPanel()
        panel.title = "Choose \(kind.title) Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = StorageLocations.directory(for: kind)
        if panel.runModal() == .OK, let url = panel.url {
            StorageLocations.setDirectory(url, for: kind)
        }
    }

    func resetStorageLocation(for kind: StorageLocationKind) {
        StorageLocations.setDirectory(nil, for: kind)
    }

    func resetAllStorageLocations() {
        StorageLocations.resetAll()
    }

    func openStorageLocationInFinder(for kind: StorageLocationKind) {
        let dir = StorageLocations.directory(for: kind)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    func reloadStorageLocations() {
        modelsDir = StorageLocations.directory(for: .llmModels)
        downloader.modelsDir = modelsDir
        memoryStore = MemoryStore.shared
        historyStore = ChatHistoryStore.shared
        workspaceStore = WorkspaceStateStore(directory: historyStore.directory)
        mediaManager.reloadStorageLocations()
        refreshModels()
        refreshMemoryFiles()
        refreshHistory()
        refreshSystemMessage()
        storageRevision &+= 1
    }

    func chooseWorkingDirectoryPanel() {
        let panel = NSOpenPanel()
        panel.title = "Select Working Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = workingDirectory
        if panel.runModal() == .OK, let url = panel.url {
            workingDirectory = url.standardizedFileURL
        }
    }

    func openWorkingDirectoryInFinder() {
        NSWorkspace.shared.open(workingDirectory)
    }

    func saveWorkspaceState() {
        guard !isRestoringWorkspace, !isSecondaryWindow else { return }
        let modelKind: String?
        let modelID: String?
        switch activeSelection {
        case .local(let url):
            modelKind = "local"
            modelID = url.path
        case .external(let provider):
            modelKind = "external"
            modelID = provider.rawValue
        case .mcp(let serverID):
            modelKind = "mcp"
            modelID = serverID.uuidString
        case .agyCLI:
            modelKind = "agy"
            modelID = agySelectedModel.isEmpty ? "default" : agySelectedModel
        case nil:
            modelKind = nil
            modelID = nil
        }

        let folderKind: String
        let folderID: UUID?
        switch selectedFolderFilter {
        case .all:
            folderKind = "all"
            folderID = nil
        case .unfiled:
            folderKind = "unfiled"
            folderID = nil
        case .archived:
            folderKind = "archived"
            folderID = nil
        case .folder(let fid):
            folderKind = "folder"
            folderID = fid
        }

        let state = WorkspaceSessionState(
            lastSessionID: messages.isEmpty ? nil : currentSessionID,
            lastSubchatParentID: activeSubchatParentID,
            lastModelKind: modelKind,
            lastModelIdentifier: modelID,
            lastFolderFilterKind: folderKind,
            lastFolderID: folderID,
            showSidebar: showSidebar,
            showInspector: showInspector,
            workingDirectoryPath: workingDirectory.path,
            lastDraftText: inputText,
            updatedAt: Date()
        )
        workspaceStore.save(state)
    }

    private func restoreLastWorkspaceState() -> ModelSelection? {
        guard let saved = workspaceStore.load() else { return nil }
        isRestoringWorkspace = true
        defer { isRestoringWorkspace = false }

        showSidebar = saved.showSidebar
        showInspector = saved.showInspector

        if let wdPath = saved.workingDirectoryPath, !wdPath.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: wdPath, isDirectory: &isDir), isDir.boolValue {
                workingDirectory = URL(fileURLWithPath: wdPath).standardizedFileURL
            }
        }

        if let fk = saved.lastFolderFilterKind {
            switch fk {
            case "unfiled":
                selectedFolderFilter = .unfiled
            case "archived":
                selectedFolderFilter = .archived
            case "folder":
                if let fid = saved.lastFolderID, folders.contains(where: { $0.id == fid }) {
                    selectedFolderFilter = .folder(fid)
                } else {
                    selectedFolderFilter = .all
                }
            default:
                selectedFolderFilter = .all
            }
        }

        if let sid = saved.lastSessionID,
           let session = savedSessions.first(where: { $0.id == sid }) {
            currentSessionID = session.id
            currentSessionCreatedAt = session.createdAt
            currentSessionFolderID = session.folderID
            currentAgyConversationID = session.agyConversationID ?? ""
            messages = Self.fromPersisted(session.messages)
            rebuildAPIMessagesFromUI()
            if let subPID = saved.lastSubchatParentID,
               messages.contains(where: { $0.id == subPID && $0.role == .assistant && !$0.content.isEmpty }) {
                activeSubchatParentID = subPID
            }
        }

        if !saved.lastDraftText.isEmpty {
            inputText = saved.lastDraftText
        }

        // Resolve last active model/backend if still available
        guard let kind = saved.lastModelKind, let ident = saved.lastModelIdentifier else {
            return nil
        }
        switch kind {
        case "local":
            let url = URL(fileURLWithPath: ident).standardizedFileURL
            if FileManager.default.fileExists(atPath: url.path) {
                if !availableModels.contains(url) {
                    availableModels.insert(url, at: 0)
                }
                return .local(url)
            }
            return nil
        case "external":
            if let provider = ExternalAPIProvider(rawValue: ident), externalAPIs.hasKey(for: provider) {
                return .external(provider)
            }
            return nil
        case "mcp":
            if let uuid = UUID(uuidString: ident), mcpStore.server(for: uuid) != nil {
                return .mcp(uuid)
            }
            return nil
        case "agy":
            return AgyCLIClient.findBinary() != nil ? .agyCLI : nil
        default:
            return nil
        }
    }

    func applyAppearance() {
        NSApp?.appearance = appearance.nsAppearance
    }

    func toggleLightDarkAppearance() {
        let isCurrentlyDark: Bool
        switch appearance {
        case .dark:
            isCurrentlyDark = true
        case .light:
            isCurrentlyDark = false
        case .system:
            let match = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            isCurrentlyDark = (match == .darkAqua)
        }
        appearance = isCurrentlyDark ? .light : .dark
    }

    var activeModelDisplayName: String {
        switch activeSelection {
        case .external(let provider):
            return "\(provider.shortName): \(externalAPIs.modelName(for: provider))"
        case .mcp(let serverID):
            if let srv = mcpStore.server(for: serverID) {
                let m = srv.modelName.isEmpty ? "default" : srv.modelName
                return "MCP \(srv.name) (\(m))"
            }
            return "External MCP Server"
        case .agyCLI:
            if let match = agyModels.first(where: { $0.id == agySelectedModel }), !agySelectedModel.isEmpty {
                return "agy: \(match.displayName)"
            }
            return agySelectedModel.isEmpty ? "Antigravity (agy CLI)" : "agy: \(agySelectedModel)"
        case .local(let url):
            return url.lastPathComponent
        case nil:
            return selectedModelURL?.lastPathComponent ?? "Zigvee"
        }
    }

    var activeMediaModelDisplayName: String {
        switch mediaManager.selectedBackend {
        case .nanoBanana3, .nanoBanana2, .nanoBananaPro:
            return mediaManager.selectedBackend.shortName
        case .localMetal:
            if let u = mediaManager.selectedLocalModelURL {
                return "Local: \(u.lastPathComponent)"
            }
            return "Local Metal"
        case .mcpServer:
            if let srv = mediaManager.selectedMCPServer() {
                return "MCP: \(srv.name)"
            }
            return "MCP Image Server"
        }
    }

    var isUsingExternalAPI: Bool {
        if case .external = activeSelection { return true }
        return false
    }

    var isUsingMCPServer: Bool {
        if case .mcp = activeSelection { return true }
        return false
    }

    var isUsingAgyCLI: Bool {
        if case .agyCLI = activeSelection { return true }
        return false
    }

    var isUsingRemoteModel: Bool {
        isUsingExternalAPI || isUsingMCPServer || isUsingAgyCLI
    }

    func selectAgyCLI(model: String? = nil) {
        if let model {
            agySelectedModel = model
        }
        agyBinaryAvailable = AgyCLIClient.findBinary() != nil
        if activeSelection == .agyCLI {
            refreshAgyStatus()
        } else {
            selectModel(.agyCLI)
        }
    }

    func refreshAgyModels() {
        agyBinaryAvailable = AgyCLIClient.findBinary() != nil
        Task { @MainActor in
            let found = await AgyCLIClient.discoverModels()
            self.agyModels = found
            if self.activeSelection == .agyCLI {
                self.refreshAgyStatus()
            }
        }
    }

    func refreshAgyStatus() {
        guard case .agyCLI = activeSelection else { return }
        agyBinaryAvailable = AgyCLIClient.findBinary() != nil
        if !agyBinaryAvailable {
            modelStatus = "agy CLI not found (~/.local/bin/agy)"
            return
        }
        let cidTag = currentAgyConversationID.isEmpty ? "new thread" : "session \(String(currentAgyConversationID.prefix(8)))"
        modelStatus = "\(activeModelDisplayName) • \(agyMode.label) • \(cidTag)"
    }

    func startNewAgyThread() {
        currentAgyConversationID = ""
        refreshAgyStatus()
    }

    var activeExternalProvider: ExternalAPIProvider? {
        if case .external(let provider) = activeSelection { return provider }
        return nil
    }

    var activeMCPServer: MCPServerConfig? {
        if case .mcp(let id) = activeSelection { return mcpStore.server(for: id) }
        return nil
    }

    func selectMCPModel(serverID: UUID, model: String? = nil) {
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mcpStore.setModelName(model, for: serverID)
        }
        if activeSelection == .mcp(serverID) {
            refreshMCPStatus()
        } else {
            selectModel(.mcp(serverID))
        }
    }

    func refreshMCPStatus() {
        guard case .mcp(let id) = activeSelection,
              let srv = mcpStore.server(for: id) else { return }
        let m = srv.modelName.isEmpty ? "default" : srv.modelName
        if let st = mcpStore.statuses[id] {
            if st.isOnline {
                modelStatus = "MCP \(srv.name) (\(m)) — Connected (\(st.discoveredTools.count) MCP tools)"
            } else {
                modelStatus = "MCP \(srv.name) — \(st.errorMessage ?? "Offline")"
            }
        } else {
            modelStatus = "MCP \(srv.name) (\(m)) — Ready"
        }
    }

    var localModelSupportsThinking: Bool {
        guard case .local(let url) = activeSelection else { return false }
        return url.lastPathComponent.lowercased().contains("qwen")
    }

    func selectCloudModel(provider: ExternalAPIProvider, model: String) {
        externalAPIs.setModelName(model, for: provider)
        if activeSelection == .external(provider) {
            refreshExternalAPIStatus()
        } else {
            selectModel(.external(provider))
        }
    }

    func reloadCurrentLocalModel() {
        guard case .local(let url) = activeSelection else { return }
        selectModel(.local(url))
    }

    func resetSystemPrompt() {
        customSystemPrompt = Self.defaultSystemPrompt
        refreshSystemMessage()
    }

    func attachFilesPanel() {
        let panel = NSOpenPanel()
        panel.title = "Attach Files (Text, Code, PDF, or Images)"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        addAttachments(urls: panel.urls)
    }

    func addAttachments(urls: [URL]) {
        for url in urls {
            guard !pendingAttachments.contains(where: { $0.originalPath == url.path }) else { continue }
            do {
                let att = try ChatAttachment.load(from: url)
                pendingAttachments.append(att)
            } catch {
                messages.append(ChatMessageItem(role: .error, content: "Could not attach \(url.lastPathComponent): \(error.localizedDescription)"))
            }
        }
    }

    func removeAttachment(id: UUID) {
        pendingAttachments.removeAll { $0.id == id }
    }

    func selectModel(_ selection: ModelSelection, isAutomatic: Bool = false) {
        if !isAutomatic { everydaySelection = nil }
        modelSwitchGeneration &+= 1
        let switchID = modelSwitchGeneration

        // 1. Immediately abort only THIS window's running generation and capture in-flight tasks
        if case .local = activeSelection {
            engine?.requestAbort()
        }
        let priorGenTask = activeTask
        let priorSubTask = subchatTask
        stopGenerating()
        stopSubchatGenerating()
        let priorSwitchTask = modelSwitchTask
        priorSwitchTask?.cancel()

        activeSelection = selection
        saveWorkspaceState()
        isLoadingModel = true
        switch selection {
        case .local(let url):
            selectedModelURL = url
            modelStatus = "Preparing \(url.lastPathComponent)…"
        case .external(let provider):
            selectedModelURL = nil
            modelStatus = "Switching to \(provider.displayName)…"
        case .mcp(let serverID):
            selectedModelURL = nil
            let name = mcpStore.server(for: serverID)?.name ?? "MCP Server"
            modelStatus = "Connecting to \(name)…"
        case .agyCLI:
            selectedModelURL = nil
            modelStatus = "Connecting to Antigravity CLI (agy)…"
        }

        // 2. Coordinate local Metal residency across windows via SharedLocalMetalPool:
        //    - Cloud/MCP switches release only THIS window's reference (never disrupting another window).
        //    - Same local GGUF across windows reuses the single loaded actor with 0 extra RAM.
        //    - Different local GGUF unloads the prior Metal model first to protect 8 GB Macs.
        modelSwitchTask = Task { [weak self] in
            await priorGenTask?.value
            await priorSubTask?.value
            await priorSwitchTask?.value

            guard let self else { return }
            let winID = self.windowID

            switch selection {
            case .external:
                self.engine = nil
                await SharedLocalMetalPool.shared.releaseReference(windowID: winID)
                guard switchID == self.modelSwitchGeneration else { return }
                self.isLoadingModel = false
                self.rebuildAPIMessagesFromUI()
                self.refreshExternalAPIStatus()

            case .mcp(let serverID):
                self.engine = nil
                await SharedLocalMetalPool.shared.releaseReference(windowID: winID)
                guard switchID == self.modelSwitchGeneration else { return }
                self.isLoadingModel = false
                self.rebuildAPIMessagesFromUI()
                self.refreshMCPStatus()
                Task { @MainActor in
                    _ = await self.mcpStore.testConnection(for: serverID)
                    self.refreshMCPStatus()
                }

            case .agyCLI:
                self.engine = nil
                await SharedLocalMetalPool.shared.releaseReference(windowID: winID)
                guard switchID == self.modelSwitchGeneration else { return }
                self.isLoadingModel = false
                self.rebuildAPIMessagesFromUI()
                self.refreshAgyStatus()
                self.refreshAgyModels()

            case .local(let url):
                self.modelStatus = "Loading \(url.lastPathComponent) on Metal…"
                guard switchID == self.modelSwitchGeneration else { return }

                let fileBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / pow(1024.0, 3.0)
                let autoCtx = (physicalGB <= 9.0 && Double(fileBytes) > 3.6 * pow(1024.0, 3.0)) ? 2048 : 4096
                let chosenCtx = self.localContextSizeOverride > 0 ? self.localContextSizeOverride : autoCtx

                do {
                    let (loaded, desc) = try await SharedLocalMetalPool.shared.acquire(
                        url: url,
                        ctxSize: chosenCtx,
                        windowID: winID
                    )

                    // If this window switched away while loading, release its reference cleanly
                    guard switchID == self.modelSwitchGeneration else {
                        await SharedLocalMetalPool.shared.releaseReference(windowID: winID)
                        return
                    }

                    self.engine = loaded
                    self.selectedModelURL = url
                    self.activeSelection = .local(url)
                    self.loadedContextSize = chosenCtx
                    self.loadedModelDesc = desc
                    self.isLoadingModel = false
                    self.rebuildAPIMessagesFromUI()
                    let ctxNote = self.messages.isEmpty ? "" : " • \(self.contextTurnCount) msg context kept"
                    self.modelStatus = "\(url.lastPathComponent) (\(desc), ctx \(chosenCtx)) — Metal ready\(ctxNote)"
                } catch {
                    guard switchID == self.modelSwitchGeneration else { return }
                    self.isLoadingModel = false
                    self.modelStatus = "Failed to load model"
                    self.messages.append(ChatMessageItem(role: .error, content: error.localizedDescription))
                }
            }
        }
    }

    func unloadLocalModel() {
        modelSwitchGeneration &+= 1
        if case .local = activeSelection {
            engine?.requestAbort()
        }
        let priorGenTask = activeTask
        let priorSubTask = subchatTask
        stopGenerating()
        stopSubchatGenerating()
        let priorSwitchTask = modelSwitchTask
        priorSwitchTask?.cancel()
        selectedModelURL = nil
        if case .local = activeSelection {
            activeSelection = nil
        }
        modelStatus = "Model unloaded"
        let winID = windowID
        modelSwitchTask = Task { [weak self] in
            await priorGenTask?.value
            await priorSubTask?.value
            await priorSwitchTask?.value
            guard let self else { return }
            self.engine = nil
            await SharedLocalMetalPool.shared.releaseReference(windowID: winID)
        }
    }

    func refreshExternalAPIStatus() {
        guard case .external(let provider) = activeSelection else { return }
        let modelName = externalAPIs.modelName(for: provider)
        if externalAPIs.hasKey(for: provider) {
            modelStatus = "\(provider.displayName) (\(modelName)) — Cloud API ready"
        } else {
            modelStatus = "\(provider.displayName) — Add API key in Settings (⌘,)"
        }
    }

    func refreshHistory() {
        let archive = historyStore.loadArchive()
        savedSessions = archive.sessions
        folders = archive.folders
        toolHistory = archive.toolRecords
        tokenUsage = archive.tokenUsage
    }

    func resetTokenUsage() {
        let archive = historyStore.resetTokenUsage()
        tokenUsage = archive.tokenUsage
        sessionTokenUsage.reset()
    }

    var filteredSessions: [SavedChatSession] {
        ChatHistoryStore.filteredAndSortedSessions(
            savedSessions,
            filter: selectedFolderFilter,
            searchQuery: sidebarSearchText,
            sortOrder: conversationSortOrder,
            selectedTag: selectedTagFilter
        )
    }

    var allUsedTags: [(tag: String, count: Int)] {
        var counts: [String: (label: String, count: Int)] = [:]
        for session in savedSessions {
            for tag in session.tags {
                let key = tag.lowercased()
                if var entry = counts[key] {
                    entry.count += 1
                    counts[key] = entry
                } else {
                    counts[key] = (label: tag, count: 1)
                }
            }
        }
        return counts.values
            .map { (tag: $0.label, count: $0.count) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.tag.localizedCaseInsensitiveCompare(rhs.tag) == .orderedAscending
            }
    }

    var currentSessionTags: [String] {
        savedSessions.first(where: { $0.id == currentSessionID })?.tags ?? []
    }

    func setTags(_ tags: [String], for sessionID: UUID) {
        if sessionID == currentSessionID && !savedSessions.contains(where: { $0.id == sessionID }) {
            ensureCurrentSessionExistsForMetadata()
        }
        let archive = historyStore.setTags(tags, for: sessionID)
        savedSessions = archive.sessions
        if let activeTag = selectedTagFilter,
           !allUsedTags.contains(where: { $0.tag.caseInsensitiveCompare(activeTag) == .orderedSame }) {
            selectedTagFilter = nil
        }
    }

    func addTag(_ rawTag: String, to sessionID: UUID) {
        if sessionID == currentSessionID && !savedSessions.contains(where: { $0.id == sessionID }) {
            ensureCurrentSessionExistsForMetadata()
        }
        let archive = historyStore.addTag(rawTag, to: sessionID)
        savedSessions = archive.sessions
    }

    func removeTag(_ tag: String, from sessionID: UUID) {
        let archive = historyStore.removeTag(tag, from: sessionID)
        savedSessions = archive.sessions
        if let activeTag = selectedTagFilter,
           !allUsedTags.contains(where: { $0.tag.caseInsensitiveCompare(activeTag) == .orderedSame }) {
            selectedTagFilter = nil
        }
    }

    func toggleTag(_ tag: String, for sessionID: UUID) {
        let existing = savedSessions.first(where: { $0.id == sessionID })?.tags ?? []
        if existing.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            removeTag(tag, from: sessionID)
        } else {
            addTag(tag, to: sessionID)
        }
    }

    private func ensureCurrentSessionExistsForMetadata() {
        let session = SavedChatSession(
            id: currentSessionID,
            title: "New Conversation",
            createdAt: currentSessionCreatedAt,
            updatedAt: Date(),
            modelName: activeModelDisplayName,
            messages: Self.toPersisted(messages),
            folderID: currentSessionFolderID,
            agyConversationID: currentAgyConversationID.isEmpty ? nil : currentAgyConversationID
        )
        let archive = historyStore.upsertSession(session)
        savedSessions = archive.sessions
    }

    func sessionCount(for filter: SidebarFolderFilter) -> Int {
        switch filter {
        case .all:
            return savedSessions.filter { !$0.isArchived }.count
        case .unfiled:
            return savedSessions.filter { $0.folderID == nil && !$0.isArchived }.count
        case .archived:
            return savedSessions.filter(\.isArchived).count
        case .folder(let id):
            return savedSessions.filter { $0.folderID == id && !$0.isArchived }.count
        }
    }

    func folderName(for folderID: UUID?) -> String? {
        guard let folderID else { return nil }
        return folders.first(where: { $0.id == folderID })?.name
    }

    func folderColorHex(for folderID: UUID?) -> String? {
        guard let folderID else { return nil }
        return folders.first(where: { $0.id == folderID })?.colorHex
    }

    func createFolder(name: String, icon: String = "folder", colorHex: String? = nil) {
        let (folder, archive) = historyStore.createFolder(name: name, icon: icon, colorHex: colorHex)
        folders = archive.folders
        savedSessions = archive.sessions
        selectedFolderFilter = .folder(folder.id)
    }

    func renameFolder(id: UUID, name: String, icon: String? = nil, colorHex: String?? = nil) {
        let archive = historyStore.renameFolder(id: id, name: name, icon: icon, colorHex: colorHex)
        folders = archive.folders
    }

    func setFolderColor(id: UUID, colorHex: String?) {
        let archive = historyStore.setFolderColor(id: id, colorHex: colorHex)
        folders = archive.folders
    }

    func deleteFolder(id: UUID) {
        let archive = historyStore.deleteFolder(id: id)
        folders = archive.folders
        savedSessions = archive.sessions
        if currentSessionFolderID == id {
            currentSessionFolderID = nil
        }
        if selectedFolderFilter == .folder(id) {
            selectedFolderFilter = .all
        }
    }

    func moveSession(id: UUID, toFolder folderID: UUID?) {
        let archive = historyStore.moveSession(id: id, toFolder: folderID)
        savedSessions = archive.sessions
        if id == currentSessionID {
            currentSessionFolderID = folderID
        }
    }

    func renameSession(id: UUID, title: String) {
        let archive = historyStore.renameSession(id: id, title: title)
        savedSessions = archive.sessions
    }

    func togglePinSession(id: UUID) {
        let archive = historyStore.togglePinSession(id: id)
        savedSessions = archive.sessions
    }

    private static func toPersisted(_ items: [ChatMessageItem]) -> [PersistedChatMessage] {
        items.compactMap { m -> PersistedChatMessage? in
            if m.role == .assistant && m.content.isEmpty && m.thinking.isEmpty {
                return nil
            }
            let role: PersistedChatMessage.Role
            switch m.role {
            case .user: role = .user
            case .assistant: role = .assistant
            case .tool: role = .tool
            case .error: role = .error
            }
            return PersistedChatMessage(
                id: m.id,
                role: role,
                content: m.content,
                thinking: m.thinking,
                stats: m.stats,
                toolName: m.toolName,
                modelLabel: m.modelLabel,
                contextContent: m.contextContent,
                generatedImagePaths: m.generatedImagePaths,
                subMessages: toPersisted(m.subMessages),
                sources: m.sources
            )
        }
    }

    private static func fromPersisted(_ items: [PersistedChatMessage]) -> [ChatMessageItem] {
        items.map { pm in
            let role: ChatMessageItem.Role
            switch pm.role {
            case .user: role = .user
            case .assistant: role = .assistant
            case .tool: role = .tool
            case .error: role = .error
            }
            return ChatMessageItem(
                id: pm.id,
                role: role,
                content: pm.content,
                thinking: pm.thinking,
                stats: stripANSI(pm.stats),
                toolName: pm.toolName,
                modelLabel: pm.modelLabel,
                contextContent: pm.contextContent,
                generatedImagePaths: pm.generatedImagePaths,
                subMessages: fromPersisted(pm.subMessages),
                sources: pm.sources
            )
        }
    }

    func persistCurrentSession() {
        let persisted = Self.toPersisted(messages)
        guard !persisted.isEmpty else { return }
        let firstUser = persisted.first(where: { $0.role == .user })?.content ?? "Conversation"
        let title = String(firstUser.replacingOccurrences(of: "\n", with: " ").prefix(64))
        let modelName = activeModelDisplayName
        let session = SavedChatSession(
            id: currentSessionID,
            title: title.isEmpty ? "Conversation" : title,
            createdAt: currentSessionCreatedAt,
            updatedAt: Date(),
            modelName: modelName,
            messages: persisted,
            folderID: currentSessionFolderID,
            agyConversationID: currentAgyConversationID.isEmpty ? nil : currentAgyConversationID
        )
        let archive = historyStore.upsertSession(session)
        savedSessions = archive.sessions
        folders = archive.folders
        saveWorkspaceState()
    }

    func restoreSession(_ session: SavedChatSession) {
        guard session.id != currentSessionID || messages.isEmpty else { return }
        stopGenerating()
        stopSubchatGenerating()
        activeSubchatParentID = nil
        persistCurrentSession()
        currentSessionID = session.id
        currentSessionCreatedAt = session.createdAt
        currentSessionFolderID = session.folderID
        currentAgyConversationID = session.agyConversationID ?? ""
        messages = Self.fromPersisted(session.messages)
        rebuildAPIMessagesFromUI()
        if activeSelection == .agyCLI {
            refreshAgyStatus()
        }
        saveWorkspaceState()
        if let eng = engine {
            Task { await eng.resetCache() }
        }
    }

    func toggleArchiveSession(id: UUID) {
        savedSessions = historyStore.toggleArchiveSession(id: id).sessions
        if selectedFolderFilter == .archived, sessionCount(for: .archived) == 0 { selectedFolderFilter = .all }
    }

    func deleteSavedSession(id: UUID) {
        let archive = historyStore.deleteSession(id: id)
        savedSessions = archive.sessions
        if id == currentSessionID {
            stopGenerating()
            currentSessionID = UUID()
            currentSessionCreatedAt = Date()
            if case .folder(let fid) = selectedFolderFilter {
                currentSessionFolderID = fid
            } else {
                currentSessionFolderID = nil
            }
            messages.removeAll()
            approvedTools.removeAll()
            apiMessages = [ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: enableTools, memoryStore: memoryStore, youDecide: youDecide)]
        }
    }

    func clearToolHistory() {
        let archive = historyStore.clearToolRecords()
        toolHistory = archive.toolRecords
    }

    func resetSessionToolApprovals() {
        approvedTools.removeAll()
    }

    var contextTurnCount: Int {
        messages.filter { $0.role == .user || ($0.role == .assistant && !$0.content.isEmpty) }.count
    }

    private func rebuildAPIMessagesFromUI() {
        let sys = ConversationStore.buildSystemMessage(
            base: baseSystemPrompt,
            toolsEnabled: enableTools,
            memoryStore: memoryStore,
            youDecide: youDecide
        )
        let persisted = messages.map { m -> PersistedChatMessage in
            let role: PersistedChatMessage.Role
            switch m.role {
            case .user: role = .user
            case .assistant: role = .assistant
            case .tool: role = .tool
            case .error: role = .error
            }
            return PersistedChatMessage(
                id: m.id,
                role: role,
                content: m.content,
                thinking: m.thinking,
                stats: m.stats,
                toolName: m.toolName,
                modelLabel: m.modelLabel,
                contextContent: m.contextContent
            )
        }
        apiMessages = CrossModelContextBuilder.buildAPIMessages(systemMessage: sys, messages: persisted)
    }

    func importConversationPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Conversation (.md or .json)"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType.json, UTType.plainText, UTType(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let (title, imported) = try ChatHistoryStore.importMessages(from: url)
            guard !imported.isEmpty else { return }
            let targetFolder: UUID?
            if case .folder(let fid) = selectedFolderFilter {
                targetFolder = fid
            } else {
                targetFolder = nil
            }
            let session = SavedChatSession(
                title: title,
                modelName: activeModelDisplayName,
                messages: imported,
                folderID: targetFolder,
                hasCustomTitle: true
            )
            let archive = historyStore.upsertSession(session)
            savedSessions = archive.sessions
            restoreSession(session)
        } catch {
            messages.append(ChatMessageItem(role: .error, content: "Import failed: \(error.localizedDescription)"))
        }
    }

    func exportConversationPanel(messagesToExport: [PersistedChatMessage]? = nil, defaultTitle: String? = nil) {
        let items: [PersistedChatMessage] = messagesToExport ?? messages.map { m in
            let r: PersistedChatMessage.Role
            switch m.role {
            case .user: r = .user
            case .assistant: r = .assistant
            case .tool: r = .tool
            case .error: r = .error
            }
            return PersistedChatMessage(id: m.id, role: r, content: m.content, thinking: m.thinking, stats: m.stats, toolName: m.toolName)
        }
        guard !items.isEmpty else { return }

        let panel = NSSavePanel()
        panel.title = "Export Conversation"
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let baseName = defaultTitle?.replacingOccurrences(of: "/", with: "-") ?? "local-ai-chat-\(fmt.string(from: Date()))"
        panel.nameFieldStringValue = "\(baseName).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, UTType.json]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let modelName = activeModelDisplayName
        do {
            if url.pathExtension.lowercased() == "json" {
                let data = try ChatHistoryStore.exportJSON(messages: items, modelName: modelName, title: baseName)
                try data.write(to: url, options: .atomic)
            } else {
                let md = ChatHistoryStore.exportMarkdown(messages: items, modelName: modelName)
                try md.write(to: url, atomically: true, encoding: .utf8)
            }
        } catch {
            messages.append(ChatMessageItem(role: .error, content: "Export failed: \(error.localizedDescription)"))
        }
    }

    func refreshMemoryFiles() {
        memoryFiles = memoryStore.listFiles()
    }

    func addMemoryNote(topic: String?, entry: String) throws {
        _ = try memoryStore.appendEntry(topic: topic, entry: entry)
        refreshMemoryFiles()
        refreshSystemMessage()
    }

    func saveMemoryFile(topic: String?, content: String) throws {
        _ = try memoryStore.writeFull(topic: topic, content: content)
        refreshMemoryFiles()
        refreshSystemMessage()
    }

    func deleteMemoryFile(topic: String) throws {
        try memoryStore.deleteFile(topic: topic)
        refreshMemoryFiles()
        refreshSystemMessage()
    }

    func openMemoryFolderInFinder() {
        try? memoryStore.ensureDirectory()
        NSWorkspace.shared.open(memoryStore.directory)
    }

    private func refreshSystemMessage() {
        let sys = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: enableTools, memoryStore: memoryStore, youDecide: youDecide)
        if apiMessages.isEmpty {
            apiMessages = [sys]
        } else {
            apiMessages[0] = sys
        }
    }

    func refreshModels() {
        availableModels = ModelStore.listGGUFModels(in: modelsDir)
        if selectedModelURL == nil {
            if let def = availableModels.first(where: { $0.lastPathComponent == CLIOptions.defaultModelName }) {
                selectedModelURL = def
            } else {
                selectedModelURL = availableModels.first
            }
        }
    }

    func pickModelFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose a GGUF Model"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = modelsDir
        if panel.runModal() == .OK, let url = panel.url {
            if !availableModels.contains(url) {
                availableModels.append(url)
            }
            selectModel(.local(url))
        }
    }

    func openModelsFolderInFinder() {
        try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(modelsDir)
    }

    func startBuiltInMCPServer() {
        stopBuiltInMCPServer()
        let portNum = UInt16(mcpServerPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 8090
        let cfg = BuiltInMCPServerConfig(
            host: mcpServerHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "0.0.0.0" : mcpServerHost,
            port: portNum,
            apiKey: mcpServerAPIKey.trimmingCharacters(in: .whitespacesAndNewlines),
            serverName: "zigvee-mcp",
            upstreamBaseURL: nil
        )
        let box = mcpEngineBox
        let server = BuiltInMCPServer(config: cfg, memoryStore: memoryStore) {
            box.get()
        }
        do {
            try server.start()
            builtInMCPServer = server
            mcpServerRunning = true
            let displayHost = (cfg.host == "0.0.0.0" || cfg.host.isEmpty) ? "127.0.0.1" : cfg.host
            mcpServerStatusMessage = "Running at http://\(displayHost):\(server.boundPort)/mcp"
        } catch {
            mcpServerRunning = false
            mcpServerStatusMessage = "Failed to start: \(error.localizedDescription)"
        }
    }

    func stopBuiltInMCPServer() {
        builtInMCPServer?.stop()
        builtInMCPServer = nil
        if mcpServerRunning {
            mcpServerRunning = false
            mcpServerStatusMessage = "MCP server stopped."
        }
    }

    /// Cleans up just this window when closed without interrupting other open windows.
    func shutdownWindow() {
        persistCurrentSession()
        saveWorkspaceState()
        stopBuiltInMCPServer()
        voice.shutdown()
        modelSwitchGeneration &+= 1
        modelSwitchTask?.cancel()
        stopGenerating()
        stopSubchatGenerating()
        engine = nil
        let winID = windowID
        Task {
            await SharedLocalMetalPool.shared.releaseReference(windowID: winID)
        }
    }

    func shutdownForTermination() {
        persistCurrentSession()
        saveWorkspaceState()
        stopBuiltInMCPServer()
        voice.shutdown()
        modelSwitchGeneration &+= 1
        modelSwitchTask?.cancel()
        stopGenerating()
        stopSubchatGenerating()
        engine = nil
        SharedLocalMetalPool.shared.shutdownAll()
    }

    func loadModel(url: URL) {
        selectModel(.local(url))
    }

    func clearConversation(inFolder explicitFolderID: UUID? = nil) {
        stopGenerating()
        stopSubchatGenerating()
        activeSubchatParentID = nil
        persistCurrentSession()
        currentSessionID = UUID()
        currentSessionCreatedAt = Date()
        currentAgyConversationID = ""
        if let explicitFolderID {
            currentSessionFolderID = explicitFolderID
            selectedFolderFilter = .folder(explicitFolderID)
        } else if case .folder(let fid) = selectedFolderFilter {
            currentSessionFolderID = fid
        } else {
            currentSessionFolderID = nil
        }
        messages.removeAll()
        approvedTools.removeAll()
        refreshMemoryFiles()
        saveWorkspaceState()
        apiMessages = [ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: enableTools, memoryStore: memoryStore, youDecide: youDecide)]
        if let eng = engine {
            Task { await eng.resetCache() }
        }
    }

    func stopGenerating() {
        voice.stopSpeaking()
        engine?.requestAbort()
        activeTask?.cancel()
        activeTask = nil
        isGenerating = false
        if let pending = pendingApproval {
            pendingApproval = nil
            pending.continuation.resume(returning: .quit)
        }
        if let last = messages.last, last.role == .assistant, last.content.isEmpty, last.thinking.isEmpty {
            messages.removeLast()
        }
    }

    func resolveApproval(_ decision: LocalTools.ConfirmationDecision) {
        guard let pending = pendingApproval else { return }
        pendingApproval = nil
        if decision == .allow {
            pending.continuation.resume(returning: .allow)
        } else {
            pending.continuation.resume(returning: decision)
        }
    }

    func approveAlways() {
        guard let pending = pendingApproval else { return }
        approvedTools.insert(pending.name)
        pendingApproval = nil
        pending.continuation.resume(returning: .allow)
    }

    private var runtime: ZigveeRuntime? { ZigveeRuntime.existing(databaseURL: memoryStore.databaseURL) }

    /// Appends JEPA experience and hot-module context to the newest user message in the API copy only.
    private static func addRuntimeContext(to apiMessages: [[String: Any]], prompt: String, isRemote: Bool, runtime: ZigveeRuntime?) async -> [[String: Any]] {
        guard let runtime, !prompt.isEmpty,
              let index = apiMessages.lastIndex(where: { ($0["role"] as? String) == "user" }),
              let content = apiMessages[index]["content"] as? String else { return apiMessages }
        let prepared = await Task.detached(priority: .userInitiated) { runtime.prepareTurn(prompt: prompt, isRemote: isRemote) }.value
        guard prepared.hasPrefix(prompt), prepared.count > prompt.count else { return apiMessages }
        var updated = apiMessages
        updated[index]["content"] = content + prepared.dropFirst(prompt.count)
        return updated
    }

    private func isRemoteTurn(provider: ExternalAPIProvider?, mcpServer: MCPServerConfig?) -> Bool {
        provider != nil || (mcpServer.map { ZigveeRuntime.isRemoteEndpoint(URL(string: $0.url)) } ?? false)
    }

    /// The model this message should switch to, or nil to stay.
    private func automaticModel(for prompt: String, attachments: [ChatAttachment]) -> ModelSelection? {
        guard autoModel, let reasoning = reasoningSelection, !attachments.contains(where: \.isImage) else {
            return everydaySelection
        }
        if ChatAssist.wantsReasoning(prompt) || !attachments.isEmpty {
            guard activeSelection != reasoning else { return nil }
            everydaySelection = activeSelection
            return reasoning
        }
        return everydaySelection
    }

    func sendMessage(hasChosenModel: Bool = false) {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = pendingAttachments
        guard (!trimmed.isEmpty || !attachments.isEmpty), !isGenerating, !isLoadingModel else { return }

        // Direct Media Generation Mode from Chat Toolbar
        if isMediaMode {
            guard !trimmed.isEmpty else { return }
            voice.stopListening()
            inputText = ""
            pendingAttachments.removeAll()
            messages.append(ChatMessageItem(role: .user, content: trimmed))
            isGenerating = true
            let backend = mediaManager.selectedBackend
            let aspect = mediaManager.selectedAspectRatio
            let neg = mediaManager.negativePromptText
            let localModel = mediaManager.selectedLocalModelURL
            let localSteps = Int(mediaManager.localSteps)
            let mcpServer = mediaManager.selectedMCPServer()
            let mcpSteps = Int(mediaManager.mcpSteps)
            let mcpRes = mediaManager.mcpResolution
            let label = activeMediaModelDisplayName
            let sessionID = currentSessionID
            let stepCountForETA = (backend == .mcpServer) ? mcpSteps : localSteps
            let estSeconds = AIImageGenerator.estimateGenerationSeconds(
                backend: backend,
                aspectRatio: aspect,
                steps: stepCountForETA,
                mcpBaseResolution: mcpRes
            )
            let progressLabel: String = {
                switch backend {
                case .localMetal:
                    let dims = aspect.localDimensions
                    return "Creating \(dims.width)×\(dims.height) image with Local Metal (\(localSteps) steps)…"
                case .mcpServer:
                    return "Creating image remotely on \(mcpServer?.name ?? "MCP Server") (\(mcpRes)px, \(mcpSteps) steps)…"
                case .nanoBanana3, .nanoBanana2, .nanoBananaPro:
                    return "Creating image with \(backend.shortName) (\(aspect.rawValue))…"
                }
            }()

            let placeholder = ChatMessageItem(
                role: .assistant,
                content: "",
                modelLabel: label,
                imageGenStartedAt: Date(),
                imageGenEstimatedSeconds: estSeconds,
                imageGenProgressLabel: progressLabel
            )
            let placeholderID = placeholder.id
            messages.append(placeholder)

            activeTask = Task {
                let t0 = Date()
                do {
                    let item: MediaItem
                    var caption = ""
                    if backend.isCloud {
                        let key = externalAPIs.apiKey(for: .gemini)
                        let res = try await AIImageGenerator.generateWithNanoBanana(
                            prompt: trimmed,
                            backend: backend,
                            aspectRatio: aspect,
                            apiKey: key,
                            store: mediaManager.store,
                            sourceSessionID: sessionID
                        )
                        item = res.item
                        caption = res.caption
                    } else if backend == .mcpServer {
                        guard let srv = mcpServer else {
                            throw NSError(domain: "MediaManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "No External MCP Server configured. Add one in Settings (⌘,) → External MCP Servers."])
                        }
                        item = try await AIImageGenerator.generateWithMCPServer(
                            server: srv,
                            prompt: trimmed,
                            negativePrompt: neg,
                            aspectRatio: aspect,
                            baseResolution: mcpRes,
                            steps: mcpSteps,
                            store: mediaManager.store,
                            sourceSessionID: sessionID
                        )
                    } else {
                        guard let modelURL = localModel else {
                            throw NSError(domain: "MediaManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "No local diffusion model installed. Download one in Tools → Media → Manager (⇧⌘I)."])
                        }
                        item = try await AIImageGenerator.generateLocallyWithMetal(
                            prompt: trimmed,
                            negativePrompt: neg,
                            modelURL: modelURL,
                            aspectRatio: aspect,
                            stepsOverride: localSteps,
                            store: mediaManager.store,
                            sourceSessionID: sessionID
                        )
                    }
                    let elapsed = Date().timeIntervalSince(t0)
                    let filePath = mediaManager.fileURL(for: item).path
                    await MainActor.run {
                        mediaManager.refreshLibrary()
                        mediaManager.selectedItemID = item.id
                        if let idx = messages.firstIndex(where: { $0.id == placeholderID }) {
                            let summary = caption.isEmpty
                                ? "Generated \(item.width)×\(item.height) image via **\(item.backend)** (`\(item.modelName)`). Double-click the image to open it, or manage all images in **Tools → Media → Manager (⇧⌘I)**."
                                : caption
                            messages[idx].content = summary
                            messages[idx].generatedImagePaths = [filePath]
                            messages[idx].stats = String(format: "%d×%d • %.1fs • %@", item.width, item.height, elapsed, item.backend)
                            messages[idx].imageGenStartedAt = nil
                            messages[idx].imageGenEstimatedSeconds = nil
                            messages[idx].imageGenProgressLabel = nil
                        }
                        apiMessages.append(["role": "user", "content": "[Image Generation Prompt] \(trimmed)"])
                        apiMessages.append(["role": "assistant", "content": "Generated image \(item.filename) (\(item.width)×\(item.height)) via \(item.backend)."])
                        self.isGenerating = false
                        self.activeTask = nil
                        self.persistCurrentSession()
                    }
                } catch {
                    await MainActor.run {
                        if let idx = messages.firstIndex(where: { $0.id == placeholderID }) {
                            messages.remove(at: idx)
                        }
                        messages.append(ChatMessageItem(role: .error, content: error.localizedDescription))
                        self.isGenerating = false
                        self.activeTask = nil
                        self.persistCurrentSession()
                    }
                }
            }
            return
        }

        if !hasChosenModel, activeSelection != .agyCLI, let wanted = automaticModel(for: trimmed, attachments: attachments) {
            if wanted == everydaySelection { everydaySelection = nil }
            selectModel(wanted, isAutomatic: true)
            Task {
                await modelSwitchTask?.value
                if activeSelection == wanted { sendMessage(hasChosenModel: true) }
            }
            return
        }

        let chosenProvider: ExternalAPIProvider?
        let chosenMCP: MCPServerConfig?
        let useAgy: Bool
        if case .external(let provider) = activeSelection {
            guard externalAPIs.hasKey(for: provider) else {
                messages.append(ChatMessageItem(
                    role: .error,
                    content: "Please add your \(provider.displayName) API key in Settings (⌘,) → External APIs first."
                ))
                showSettingsSheet = true
                return
            }
            chosenProvider = provider
            chosenMCP = nil
            useAgy = false
        } else if case .mcp(let serverID) = activeSelection {
            guard let srv = mcpStore.server(for: serverID) else {
                messages.append(ChatMessageItem(
                    role: .error,
                    content: "Selected MCP server no longer exists. Configure one in Settings (⌘,) → External MCP Servers."
                ))
                return
            }
            chosenProvider = nil
            chosenMCP = srv
            useAgy = false
        } else if case .agyCLI = activeSelection {
            guard AgyCLIClient.findBinary() != nil else {
                messages.append(ChatMessageItem(
                    role: .error,
                    content: "Antigravity CLI (`agy`) not found in ~/.local/bin, /usr/local/bin, or /opt/homebrew/bin."
                ))
                return
            }
            chosenProvider = nil
            chosenMCP = nil
            useAgy = true
        } else {
            guard engine != nil else {
                messages.append(ChatMessageItem(role: .error, content: "No model loaded yet."))
                return
            }
            chosenProvider = nil
            chosenMCP = nil
            useAgy = false
        }

        voice.stopListening()
        voice.beginStreamingSpeech()
        inputText = ""
        pendingAttachments.removeAll()

        let displayBody = trimmed.isEmpty
            ? "Sent \(attachments.count) attached \(attachments.count == 1 ? "file" : "files")."
            : trimmed
        let userPayload = ChatAttachment.composeUserMessagePayload(
            userText: trimmed,
            attachments: attachments,
            isCloud: chosenProvider != nil
        )
        let composedText = userPayload["content"] as? String
        messages.append(ChatMessageItem(
            role: .user,
            content: displayBody,
            contextContent: (composedText != displayBody) ? composedText : nil,
            attachmentLabels: attachments.map(\.summaryChip)
        ))
        refreshSystemMessage()
        apiMessages.append(userPayload)
        isGenerating = true

        if useAgy {
            let promptForAgy = composedText ?? displayBody
            let priorHistoryContext: String
            if currentAgyConversationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && messages.count > 1 {
                let prior = messages.dropLast().suffix(8).compactMap { m -> String? in
                    let body = m.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { return nil }
                    return "\(m.role == .user ? "User" : "Assistant"): \(String(body.prefix(800)))"
                }.joined(separator: "\n\n")
                priorHistoryContext = prior.isEmpty ? promptForAgy : "Prior conversation context:\n\(prior)\n\nCurrent user message:\n\(promptForAgy)"
            } else {
                priorHistoryContext = promptForAgy
            }
            activeTask = Task {
                await runAgyCLITurn(prompt: priorHistoryContext)
                await MainActor.run {
                    self.isGenerating = false
                    self.activeTask = nil
                    self.persistCurrentSession()
                }
            }
            return
        }

        let localEngine = engine
        activeTask = Task {
            let remote = isRemoteTurn(provider: chosenProvider, mcpServer: chosenMCP)
            apiMessages = await Self.addRuntimeContext(to: apiMessages, prompt: trimmed, isRemote: remote, runtime: runtime)
            let papers = libraryMode, web = webMode, database = try? ZigveeDatabase.shared(at: memoryStore.databaseURL)
            let found = await Task.detached(priority: .userInitiated) {
                ChatAssist.lookUp(prompt: trimmed, papers: papers, web: web, database: database, maxCharacters: remote ? 12_000 : 2400)
            }.value
            // The looked-up text is for this answer only; it does not stay in the chat.
            let question = apiMessages.lastIndex { ($0["role"] as? String) == "user" }
            let original = question.flatMap { apiMessages[$0]["content"] as? String }
            let firstReply = messages.count
            if let question, let original, !found.context.isEmpty { apiMessages[question]["content"] = original + found.context }
            if !Task.isCancelled { await runConversationTurn(localEngine: localEngine, externalProvider: chosenProvider, mcpServer: chosenMCP) }
            if let question, let original, apiMessages.indices.contains(question), (apiMessages[question]["content"] as? String) == original + found.context {
                apiMessages[question]["content"] = original
            }
            if messages.count > firstReply, let reply = messages[firstReply...].lastIndex(where: { $0.role == .assistant }) {
                messages[reply].sources = found.sources + (found.note.isEmpty ? [] : [ChatAssist.Source(number: 0, kind: "note", title: found.note, link: "")])
            }
            await MainActor.run {
                self.isGenerating = false
                self.activeTask = nil
                self.persistCurrentSession()
            }
        }
    }

    private static func stripANSI(_ text: String) -> String {
        AutoLoop.stripANSI(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isToolErrorResult(_ resultStr: String, summary: String) -> Bool {
        LocalTools.isErrorResult(resultStr, summary: summary)
    }

    private func runAgyCLITurn(prompt: String) async {
        let assistantItem = ChatMessageItem(
            role: .assistant,
            content: "",
            modelLabel: activeModelDisplayName
        )
        let assistantID = assistantItem.id
        messages.append(assistantItem)

        let wd = workingDirectory
        let model = agySelectedModel
        let effort = agyEffort
        let mode = agyMode
        let existingCID = currentAgyConversationID.trimmingCharacters(in: .whitespacesAndNewlines)

        let callbacks = StreamCallbacks(
            onThinking: { [weak self] chunk in
                Task { @MainActor in
                    guard let self, let idx = self.messages.firstIndex(where: { $0.id == assistantID }) else { return }
                    self.messages[idx].thinking += chunk
                }
            },
            onContent: { [weak self] chunk in
                Task { @MainActor in
                    guard let self, let idx = self.messages.firstIndex(where: { $0.id == assistantID }) else { return }
                    self.messages[idx].content += chunk
                    self.voice.enqueueStreamingChunk(chunk)
                }
            }
        )

        do {
            let res = try await AgyCLIClient.generate(
                prompt: prompt,
                workingDirectory: wd,
                model: model,
                effort: effort,
                mode: mode,
                conversationID: existingCID.isEmpty ? nil : existingCID,
                callbacks: callbacks
            )
            if let newCID = res.conversationID, !newCID.isEmpty {
                currentAgyConversationID = newCID
                refreshAgyStatus()
            }
            let promptToks = (res.timings["prompt_n"] as? Int) ?? 0
            let outToks = (res.timings["predicted_n"] as? Int) ?? 0
            if promptToks > 0 || outToks > 0 {
                sessionTokenUsage.record(isCloud: true, providerKey: "agy", promptTokens: promptToks, completionTokens: outToks)
                tokenUsage = historyStore.recordTokenUsage(isCloud: true, providerKey: "agy", promptTokens: promptToks, completionTokens: outToks).tokenUsage
            }
            if let idx = messages.firstIndex(where: { $0.id == assistantID }) {
                messages[idx].content = res.content
                messages[idx].thinking = res.thinking
                messages[idx].stats = Self.stripANSI(formatStats(timings: res.timings))
                if res.content.isEmpty && res.thinking.isEmpty {
                    messages.remove(at: idx)
                }
            }
            if res.interrupted {
                voice.stopSpeaking()
            } else {
                voice.flushStreamingSpeech()
            }
            if !res.content.isEmpty {
                apiMessages.append(["role": "assistant", "content": res.content])
            }
        } catch {
            if let idx = messages.firstIndex(where: { $0.id == assistantID }),
               messages[idx].content.isEmpty && messages[idx].thinking.isEmpty {
                messages.remove(at: idx)
            }
            messages.append(ChatMessageItem(role: .error, content: error.localizedDescription))
        }
    }

    private func runConversationTurn(
        localEngine: NativeLlamaActor?,
        externalProvider: ExternalAPIProvider?,
        mcpServer: MCPServerConfig?
    ) async {
        var executedToolSignatures: Set<String> = []
        var autoMemoryRounds = 0
        var consecutiveErrorRounds = 0
        var forcePlainTextRound = false

        for _ in 0..<LocalTools.maxToolRounds {
            if Task.isCancelled { return }

            let assistantItem = ChatMessageItem(
                role: .assistant,
                content: "",
                modelLabel: activeModelDisplayName
            )
            let assistantID = assistantItem.id
            messages.append(assistantItem)

            let snapshot = apiMessages
            let temp = temperature
            let curTopP = topP
            let curTopK = topK
            let curMaxTokens = maxOutputTokens
            let thinking = enableThinking
            let tools = (enableTools && !forcePlainTextRound) ? LocalTools.activeSchema : nil

            let callbacks = StreamCallbacks(
                onThinking: { [weak self] chunk in
                    Task { @MainActor in
                        guard let self, let idx = self.messages.firstIndex(where: { $0.id == assistantID }) else { return }
                        self.messages[idx].thinking += chunk
                    }
                },
                onContent: { [weak self] chunk in
                    Task { @MainActor in
                        guard let self, let idx = self.messages.firstIndex(where: { $0.id == assistantID }) else { return }
                        self.messages[idx].content += chunk
                        self.voice.enqueueStreamingChunk(chunk)
                    }
                }
            )

            do {
                let res: (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool)
                if let provider = externalProvider {
                    let key = externalAPIs.apiKey(for: provider)
                    let modelName = externalAPIs.modelName(for: provider)
                    res = try await ExternalAPIClient.generate(
                        provider: provider,
                        apiKey: key,
                        model: modelName,
                        messages: snapshot,
                        tools: tools,
                        temperature: temp,
                        maxTokens: curMaxTokens,
                        topP: curTopP,
                        enableThinking: thinking,
                        callbacks: callbacks
                    )
                } else if let mcp = mcpServer {
                    res = try await MCPClient.generate(
                        server: mcp,
                        modelOverride: mcp.modelName,
                        messages: snapshot,
                        tools: tools,
                        temperature: temp,
                        maxTokens: curMaxTokens,
                        topP: curTopP,
                        callbacks: callbacks
                    )
                } else if let engine = localEngine {
                    res = try await engine.generate(
                        messages: snapshot,
                        tools: tools,
                        temperature: temp,
                        maxTokens: curMaxTokens,
                        enableThinking: thinking,
                        topP: curTopP,
                        topK: curTopK,
                        callbacks: callbacks
                    )
                } else {
                    throw NSError(domain: "ChatViewModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "No model, external API, or MCP server selected."])
                }

                let promptToks = (res.timings["prompt_n"] as? Int) ?? 0
                let outToks = (res.timings["predicted_n"] as? Int) ?? 0
                if promptToks > 0 || outToks > 0 {
                    let isRemoteTurn = (externalProvider != nil || mcpServer != nil)
                    let providerKey: String? = externalProvider?.rawValue ?? (mcpServer != nil ? "mcp" : nil)
                    sessionTokenUsage.record(
                        isCloud: isRemoteTurn,
                        providerKey: providerKey,
                        promptTokens: promptToks,
                        completionTokens: outToks
                    )
                    let updatedArchive = historyStore.recordTokenUsage(
                        isCloud: isRemoteTurn,
                        providerKey: providerKey,
                        promptTokens: promptToks,
                        completionTokens: outToks
                    )
                    tokenUsage = updatedArchive.tokenUsage
                }

                if let idx = messages.firstIndex(where: { $0.id == assistantID }) {
                    messages[idx].content = res.content
                    messages[idx].thinking = res.thinking
                    messages[idx].stats = Self.stripANSI(formatStats(timings: res.timings))
                    if res.content.isEmpty && res.thinking.isEmpty {
                        messages.remove(at: idx)
                    }
                }

                if res.interrupted {
                    voice.stopSpeaking()
                    if let idx = messages.firstIndex(where: { $0.id == assistantID }),
                       messages[idx].content.isEmpty && messages[idx].thinking.isEmpty {
                        messages.remove(at: idx)
                    }
                    if !res.content.isEmpty {
                        apiMessages.append(["role": "assistant", "content": res.content])
                    }
                    return
                }

                if res.toolCalls.isEmpty {
                    voice.flushStreamingSpeech()
                    if !res.content.isEmpty {
                        apiMessages.append(["role": "assistant", "content": res.content])
                        if let runtime {
                            let prompt = messages.last(where: { $0.role == .user })?.content ?? ""
                            let reply = res.content
                            let score = await Task.detached(priority: .utility) { runtime.finishTurn(prompt: prompt, reply: reply) }.value
                            if let score, let idx = messages.firstIndex(where: { $0.id == assistantID }) {
                                let note = String(format: "JEPA alignment %.0f%%", score * 100)
                                messages[idx].stats = messages[idx].stats.isEmpty ? note : "\(messages[idx].stats)  \(note)"
                            }
                        }
                    }
                    return
                }

                // Anti-loop circuit breaker: stop if a small model repeats the exact same tool call
                // or triggers excessive auto-approved memory tool calls in a single user turn.
                let allDuplicate = res.toolCalls.allSatisfy { tc in
                    executedToolSignatures.contains("\(tc.name)|\(tc.arguments)")
                }
                let allMemoryTools = res.toolCalls.allSatisfy { LocalTools.memoryToolNames.contains($0.name) }
                if allDuplicate || (allMemoryTools && autoMemoryRounds >= 2) {
                    voice.flushStreamingSpeech()
                    if !res.content.isEmpty {
                        apiMessages.append(["role": "assistant", "content": res.content])
                    }
                    return
                }
                if allMemoryTools {
                    autoMemoryRounds += 1
                }
                for tc in res.toolCalls {
                    executedToolSignatures.insert("\(tc.name)|\(tc.arguments)")
                }

                var assistantAPI: [String: Any] = [
                    "role": "assistant",
                    "tool_calls": res.toolCalls.map { $0.toJSON() }
                ]
                assistantAPI["content"] = res.content.isEmpty ? NSNull() : res.content
                apiMessages.append(assistantAPI)

                var roundHadAnySuccess = false
                var roundHadAnyError = false

                for tc in res.toolCalls {
                    let parsedArgs: [String: Any]
                    if let data = tc.arguments.data(using: .utf8),
                       let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        parsedArgs = dict
                    } else {
                        parsedArgs = [:]
                    }

                    let preview = Self.stripANSI(LocalTools.formatPreview(name: tc.name, args: parsedArgs))
                    let wasAutoApproved = approvedTools.contains(tc.name)
                        || (autoApproveMemory && LocalTools.memoryToolNames.contains(tc.name))
                    let decision: LocalTools.ConfirmationDecision
                    if wasAutoApproved {
                        decision = .allow
                    } else {
                        decision = await withCheckedContinuation { cont in
                            self.pendingApproval = PendingToolApproval(
                                name: tc.name,
                                preview: preview,
                                continuation: cont
                            )
                        }
                    }

                    switch decision {
                    case .quit:
                        toolHistory = historyStore.appendToolRecord(
                            ToolExecutionRecord(toolName: tc.name, preview: tc.arguments, status: "Cancelled", summary: "User cancelled tool execution")
                        ).toolRecords
                        apiMessages.append([
                            "role": "tool",
                            "tool_call_id": tc.id,
                            "content": LocalTools.jsonString(["error": "User cancelled tool execution."])
                        ])
                        return
                    case .deny:
                        roundHadAnyError = true
                        toolHistory = historyStore.appendToolRecord(
                            ToolExecutionRecord(toolName: tc.name, preview: tc.arguments, status: "Denied", summary: "Denied by user")
                        ).toolRecords
                        messages.append(ChatMessageItem(role: .tool, content: "Denied by user", toolName: tc.name))
                        apiMessages.append([
                            "role": "tool",
                            "tool_call_id": tc.id,
                            "content": LocalTools.jsonString([
                                "error": "User denied execution of this tool. Do not retry this tool call; reply directly to the user."
                            ])
                        ])
                    case .allow:
                        let (resultStr, summary, genImagePath) = await executeApprovedTool(name: tc.name, parsedArgs: parsedArgs)
                        if Self.isToolErrorResult(resultStr, summary: summary) {
                            roundHadAnyError = true
                        } else {
                            roundHadAnySuccess = true
                        }
                        toolHistory = historyStore.appendToolRecord(
                            ToolExecutionRecord(
                                toolName: tc.name,
                                preview: tc.arguments,
                                status: wasAutoApproved ? "Auto-approved" : "Allowed",
                                summary: summary
                            )
                        ).toolRecords
                        let toolContext = "\(summary) | output: \(String(resultStr.prefix(800)))"
                        messages.append(ChatMessageItem(
                            role: .tool,
                            content: summary,
                            toolName: tc.name,
                            contextContent: toolContext,
                            generatedImagePaths: genImagePath.map { [$0] } ?? []
                        ))
                        apiMessages.append([
                            "role": "tool",
                            "tool_call_id": tc.id,
                            "content": resultStr
                        ])
                    }
                }

                if roundHadAnyError && !roundHadAnySuccess {
                    consecutiveErrorRounds += 1
                    if consecutiveErrorRounds >= 2 {
                        forcePlainTextRound = true
                    }
                } else if roundHadAnySuccess {
                    consecutiveErrorRounds = 0
                }
            } catch {
                if let idx = messages.firstIndex(where: { $0.id == assistantID }),
                   messages[idx].content.isEmpty && messages[idx].thinking.isEmpty {
                    messages.remove(at: idx)
                }
                messages.append(ChatMessageItem(role: .error, content: error.localizedDescription))
                return
            }
        }
    }

    // MARK: - Sub-Conversations (Threaded Dive-Ins Within Full Context)

    var activeSubchatParent: ChatMessageItem? {
        guard let pid = activeSubchatParentID else { return nil }
        return messages.first(where: { $0.id == pid })
    }

    var activeSubchatMessages: [ChatMessageItem] {
        activeSubchatParent?.subMessages ?? []
    }

    func subchatParent(for parentID: UUID) -> ChatMessageItem? {
        messages.first(where: { $0.id == parentID })
    }

    func subchatMessages(for parentID: UUID) -> [ChatMessageItem] {
        subchatParent(for: parentID)?.subMessages ?? []
    }

    func openSubchat(for messageID: UUID) {
        guard let msg = messages.first(where: { $0.id == messageID }),
              msg.role == .assistant,
              !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        activeSubchatParentID = messageID
        saveWorkspaceState()
    }

    /// Closes the Sub-Conversation window and returns to the main chat WITHOUT cancelling any running sub-chat generation.
    func dismissSubchatWindow(for parentID: UUID? = nil) {
        if let target = parentID {
            if activeSubchatParentID == target {
                activeSubchatParentID = nil
            }
        } else {
            activeSubchatParentID = nil
        }
        persistCurrentSession()
        saveWorkspaceState()
    }

    func closeSubchat() {
        dismissSubchatWindow()
    }

    func stopSubchatGenerating() {
        if isSubchatGenerating {
            engine?.requestAbort()
        }
        let targetPID = runningSubchatParentID ?? activeSubchatParentID
        subchatTask?.cancel()
        subchatTask = nil
        isSubchatGenerating = false
        runningSubchatParentID = nil
        if let pid = targetPID,
           let pIdx = messages.firstIndex(where: { $0.id == pid }),
           let last = messages[pIdx].subMessages.last,
           last.role == .assistant,
           last.content.isEmpty,
           last.thinking.isEmpty {
            messages[pIdx].subMessages.removeLast()
        }
    }

    func clearSubchat(for explicitParentID: UUID? = nil) {
        guard let pid = explicitParentID ?? activeSubchatParentID,
              let pIdx = messages.firstIndex(where: { $0.id == pid }) else { return }
        if runningSubchatParentID == pid {
            stopSubchatGenerating()
        }
        messages[pIdx].subMessages.removeAll()
        persistCurrentSession()
    }

    func promoteSubchatToMain(for explicitParentID: UUID? = nil) {
        guard let pid = explicitParentID ?? activeSubchatParentID,
              let pIdx = messages.firstIndex(where: { $0.id == pid }) else { return }
        let thread = messages[pIdx].subMessages.filter {
            ($0.role == .user || $0.role == .assistant) && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !thread.isEmpty else { return }
        let recapLines = thread.suffix(4).map { item -> String in
            let who = item.role == .user ? "Follow-up" : "Sub-reply"
            let clipped = item.content.count > 600 ? String(item.content.prefix(600)) + "…" : item.content
            return "**\(who):** \(clipped)"
        }
        let summaryBody = "From sub-conversation thread:\n\n" + recapLines.joined(separator: "\n\n")
        messages.append(ChatMessageItem(
            role: .assistant,
            content: summaryBody,
            modelLabel: "Sub-chat Recap"
        ))
        rebuildAPIMessagesFromUI()
        persistCurrentSession()
    }

    func sendSubchatMessage(for explicitParentID: UUID? = nil) {
        let trimmed = subchatInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !isSubchatGenerating,
              !isGenerating,
              !isLoadingModel,
              let parentID = explicitParentID ?? activeSubchatParentID,
              let parentIdx = messages.firstIndex(where: { $0.id == parentID }) else {
            return
        }

        let chosenProvider: ExternalAPIProvider?
        let chosenMCP: MCPServerConfig?
        let useAgy: Bool
        if case .external(let provider) = activeSelection {
            guard externalAPIs.hasKey(for: provider) else {
                messages[parentIdx].subMessages.append(ChatMessageItem(
                    role: .error,
                    content: "Please add your \(provider.displayName) API key in Settings (⌘,) → External APIs first."
                ))
                return
            }
            chosenProvider = provider
            chosenMCP = nil
            useAgy = false
        } else if case .mcp(let serverID) = activeSelection {
            guard let srv = mcpStore.server(for: serverID) else {
                messages[parentIdx].subMessages.append(ChatMessageItem(
                    role: .error,
                    content: "Selected MCP server no longer exists."
                ))
                return
            }
            chosenProvider = nil
            chosenMCP = srv
            useAgy = false
        } else if case .agyCLI = activeSelection {
            guard AgyCLIClient.findBinary() != nil else {
                messages[parentIdx].subMessages.append(ChatMessageItem(
                    role: .error,
                    content: "Antigravity CLI (`agy`) not found in ~/.local/bin."
                ))
                return
            }
            chosenProvider = nil
            chosenMCP = nil
            useAgy = true
        } else {
            guard engine != nil else {
                messages[parentIdx].subMessages.append(ChatMessageItem(
                    role: .error,
                    content: "No model loaded yet."
                ))
                return
            }
            chosenProvider = nil
            chosenMCP = nil
            useAgy = false
        }

        subchatInputText = ""
        messages[parentIdx].subMessages.append(ChatMessageItem(role: .user, content: trimmed))

        if useAgy {
            let parentSnippet = String(messages[parentIdx].content.prefix(1200))
            let subPrompt = "Follow-up in sub-conversation anchored on this response:\n---\n\(parentSnippet)\n---\n\nUser question:\n\(trimmed)"
            let wd = workingDirectory
            let model = agySelectedModel
            let effort = agyEffort
            let mode = agyMode
            let cid = currentAgyConversationID.trimmingCharacters(in: .whitespacesAndNewlines)

            isSubchatGenerating = true
            runningSubchatParentID = parentID
            subchatTask = Task { [weak self] in
                guard let self else { return }
                let assistantItem = ChatMessageItem(role: .assistant, content: "", modelLabel: self.activeModelDisplayName)
                let aid = assistantItem.id
                if let pIdx = self.messages.firstIndex(where: { $0.id == parentID }) {
                    self.messages[pIdx].subMessages.append(assistantItem)
                }
                let callbacks = StreamCallbacks(
                    onThinking: { [weak self] chunk in
                        Task { @MainActor in
                            guard let self,
                                  let pIdx = self.messages.firstIndex(where: { $0.id == parentID }),
                                  let sIdx = self.messages[pIdx].subMessages.firstIndex(where: { $0.id == aid }) else { return }
                            self.messages[pIdx].subMessages[sIdx].thinking += chunk
                        }
                    },
                    onContent: { [weak self] chunk in
                        Task { @MainActor in
                            guard let self,
                                  let pIdx = self.messages.firstIndex(where: { $0.id == parentID }),
                                  let sIdx = self.messages[pIdx].subMessages.firstIndex(where: { $0.id == aid }) else { return }
                            self.messages[pIdx].subMessages[sIdx].content += chunk
                        }
                    }
                )
                do {
                    let res = try await AgyCLIClient.generate(
                        prompt: subPrompt,
                        workingDirectory: wd,
                        model: model,
                        effort: effort,
                        mode: mode,
                        conversationID: cid.isEmpty ? nil : cid,
                        callbacks: callbacks
                    )
                    if let newCID = res.conversationID, !newCID.isEmpty {
                        self.currentAgyConversationID = newCID
                    }
                    if let pIdx = self.messages.firstIndex(where: { $0.id == parentID }),
                       let sIdx = self.messages[pIdx].subMessages.firstIndex(where: { $0.id == aid }) {
                        self.messages[pIdx].subMessages[sIdx].content = res.content
                        self.messages[pIdx].subMessages[sIdx].thinking = res.thinking
                        self.messages[pIdx].subMessages[sIdx].stats = Self.stripANSI(formatStats(timings: res.timings))
                    }
                } catch {
                    if let pIdx = self.messages.firstIndex(where: { $0.id == parentID }) {
                        if let sIdx = self.messages[pIdx].subMessages.firstIndex(where: { $0.id == aid }),
                           self.messages[pIdx].subMessages[sIdx].content.isEmpty {
                            self.messages[pIdx].subMessages.remove(at: sIdx)
                        }
                        self.messages[pIdx].subMessages.append(ChatMessageItem(role: .error, content: error.localizedDescription))
                    }
                }
                self.isSubchatGenerating = false
                if self.runningSubchatParentID == parentID {
                    self.runningSubchatParentID = nil
                }
                self.subchatTask = nil
                self.persistCurrentSession()
            }
            return
        }

        let sysMsg = ConversationStore.buildSystemMessage(
            base: baseSystemPrompt,
            toolsEnabled: enableTools,
            memoryStore: memoryStore,
            youDecide: youDecide
        )
        let persistedMain = Self.toPersisted(messages)
        let persistedSub = Self.toPersisted(messages[parentIdx].subMessages)
        let parentText = messages[parentIdx].content
        let initialPayload = CrossModelContextBuilder.buildSubConversationAPIMessages(
            systemMessage: sysMsg,
            mainMessages: persistedMain,
            parentResponseText: parentText,
            subMessages: persistedSub
        )

        isSubchatGenerating = true
        runningSubchatParentID = parentID
        let localEngine = engine
        subchatTask = Task { [weak self] in
            guard let self else { return }
            await self.runSubchatAgentTurn(
                parentID: parentID,
                initialMessages: initialPayload,
                localEngine: localEngine,
                externalProvider: chosenProvider,
                mcpServer: chosenMCP
            )
            await MainActor.run {
                self.isSubchatGenerating = false
                if self.runningSubchatParentID == parentID {
                    self.runningSubchatParentID = nil
                }
                self.subchatTask = nil
                self.persistCurrentSession()
            }
        }
    }

    private func executeApprovedTool(
        name toolName: String,
        parsedArgs: [String: Any]
    ) async -> (resultStr: String, summary: String, generatedImagePath: String?) {
        if toolName == "generate_image" {
            let prompt = ((parsedArgs["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                return (LocalTools.jsonString(["error": "Image prompt cannot be empty."]), "error: empty prompt", nil)
            }
            let ratio = parsedArgs["aspect_ratio"] as? String
            let backend = parsedArgs["backend"] as? String
            let activeMCP: MCPServerConfig?
            if case .mcp(let serverID) = activeSelection {
                activeMCP = mcpStore.server(for: serverID)
            } else {
                activeMCP = nil
            }
            do {
                let (item, note) = try await mediaManager.generateForAgent(
                    prompt: prompt,
                    aspectRatioRaw: ratio,
                    backendHint: backend,
                    sourceSessionID: currentSessionID,
                    activeMCPServer: activeMCP
                )
                let url = mediaManager.fileURL(for: item)
                let payload: [String: Any] = [
                    "ok": true,
                    "path": url.path,
                    "filename": item.filename,
                    "backend": item.backend,
                    "model": item.modelName,
                    "width": item.width,
                    "height": item.height,
                    "note": note
                ]
                return (
                    LocalTools.jsonString(payload),
                    "Generated \(item.width)×\(item.height) image via \(item.backend) (\(item.filename))",
                    url.path
                )
            } catch {
                return (
                    LocalTools.jsonString(["error": error.localizedDescription]),
                    "Image generation failed: \(error.localizedDescription)",
                    nil
                )
            }
        }

        let store = memoryStore
        var execArgs = parsedArgs
        if toolName == "run_command" || toolName == "list_dir" {
            let key = (toolName == "run_command") ? "cwd" : "path"
            let existing = (execArgs[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if existing.isEmpty {
                execArgs[key] = workingDirectory.path
            }
        }
        let finalArgs = execArgs
        let prompt = messages.last(where: { $0.role == .user })?.content ?? ""
        let runtime = self.runtime
        let (resultStr, summary) = await Task.detached(priority: .userInitiated) {
            let outcome = LocalTools.execute(name: toolName, args: finalArgs, memoryStore: store)
            runtime?.recordTool(prompt: prompt, name: toolName, args: finalArgs, summary: outcome.summary,
                                isError: LocalTools.isErrorResult(outcome.result, summary: outcome.summary))
            return outcome
        }.value
        if LocalTools.memoryToolNames.contains(toolName) {
            refreshMemoryFiles()
            refreshSystemMessage()
        }
        return (resultStr, summary, nil)
    }

    private func runSubchatAgentTurn(
        parentID: UUID,
        initialMessages: [[String: Any]],
        localEngine: NativeLlamaActor?,
        externalProvider: ExternalAPIProvider?,
        mcpServer: MCPServerConfig?
    ) async {
        var subAPI = initialMessages
        var executedSignatures: Set<String> = []
        var autoMemoryRounds = 0
        var consecutiveErrorRounds = 0
        var forcePlainTextRound = false

        for _ in 0..<LocalTools.maxToolRounds {
            if Task.isCancelled { return }
            guard let pIdx = messages.firstIndex(where: { $0.id == parentID }) else { return }

            let assistantItem = ChatMessageItem(
                role: .assistant,
                content: "",
                modelLabel: activeModelDisplayName
            )
            let assistantID = assistantItem.id
            messages[pIdx].subMessages.append(assistantItem)

            let snapshot = subAPI
            let temp = temperature
            let curTopP = topP
            let curTopK = topK
            let curMaxTokens = maxOutputTokens
            let thinking = enableThinking
            let tools = (enableTools && !forcePlainTextRound) ? LocalTools.activeSchema : nil

            let callbacks = StreamCallbacks(
                onThinking: { [weak self] chunk in
                    Task { @MainActor in
                        guard let self,
                              let pIdx = self.messages.firstIndex(where: { $0.id == parentID }),
                              let sIdx = self.messages[pIdx].subMessages.firstIndex(where: { $0.id == assistantID }) else { return }
                        self.messages[pIdx].subMessages[sIdx].thinking += chunk
                    }
                },
                onContent: { [weak self] chunk in
                    Task { @MainActor in
                        guard let self,
                              let pIdx = self.messages.firstIndex(where: { $0.id == parentID }),
                              let sIdx = self.messages[pIdx].subMessages.firstIndex(where: { $0.id == assistantID }) else { return }
                        self.messages[pIdx].subMessages[sIdx].content += chunk
                    }
                }
            )

            do {
                let res: (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool)
                if let provider = externalProvider {
                    let key = externalAPIs.apiKey(for: provider)
                    let modelName = externalAPIs.modelName(for: provider)
                    res = try await ExternalAPIClient.generate(
                        provider: provider,
                        apiKey: key,
                        model: modelName,
                        messages: snapshot,
                        tools: tools,
                        temperature: temp,
                        maxTokens: curMaxTokens,
                        topP: curTopP,
                        enableThinking: thinking,
                        callbacks: callbacks
                    )
                } else if let mcp = mcpServer {
                    res = try await MCPClient.generate(
                        server: mcp,
                        modelOverride: mcp.modelName,
                        messages: snapshot,
                        tools: tools,
                        temperature: temp,
                        maxTokens: curMaxTokens,
                        topP: curTopP,
                        callbacks: callbacks
                    )
                } else if let engine = localEngine {
                    res = try await engine.generate(
                        messages: snapshot,
                        tools: tools,
                        temperature: temp,
                        maxTokens: curMaxTokens,
                        enableThinking: thinking,
                        topP: curTopP,
                        topK: curTopK,
                        callbacks: callbacks
                    )
                } else {
                    throw NSError(domain: "ChatViewModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "No model selected."])
                }

                let promptToks = (res.timings["prompt_n"] as? Int) ?? 0
                let outToks = (res.timings["predicted_n"] as? Int) ?? 0
                if promptToks > 0 || outToks > 0 {
                    let isRemote = (externalProvider != nil || mcpServer != nil)
                    let pKey: String? = externalProvider?.rawValue ?? (mcpServer != nil ? "mcp" : nil)
                    sessionTokenUsage.record(isCloud: isRemote, providerKey: pKey, promptTokens: promptToks, completionTokens: outToks)
                    tokenUsage = historyStore.recordTokenUsage(isCloud: isRemote, providerKey: pKey, promptTokens: promptToks, completionTokens: outToks).tokenUsage
                }

                if let pIdx = messages.firstIndex(where: { $0.id == parentID }),
                   let sIdx = messages[pIdx].subMessages.firstIndex(where: { $0.id == assistantID }) {
                    messages[pIdx].subMessages[sIdx].content = res.content
                    messages[pIdx].subMessages[sIdx].thinking = res.thinking
                    messages[pIdx].subMessages[sIdx].stats = Self.stripANSI(formatStats(timings: res.timings))
                    if res.content.isEmpty && res.thinking.isEmpty {
                        messages[pIdx].subMessages.remove(at: sIdx)
                    }
                }

                if res.interrupted || res.toolCalls.isEmpty {
                    return
                }

                let allDuplicate = res.toolCalls.allSatisfy { executedSignatures.contains("\($0.name)|\($0.arguments)") }
                let allMemory = res.toolCalls.allSatisfy { LocalTools.memoryToolNames.contains($0.name) }
                if allDuplicate || (allMemory && autoMemoryRounds >= 2) {
                    return
                }
                if allMemory { autoMemoryRounds += 1 }
                for tc in res.toolCalls { executedSignatures.insert("\(tc.name)|\(tc.arguments)") }

                var assistantAPI: [String: Any] = [
                    "role": "assistant",
                    "tool_calls": res.toolCalls.map { $0.toJSON() }
                ]
                assistantAPI["content"] = res.content.isEmpty ? NSNull() : res.content
                subAPI.append(assistantAPI)

                var subRoundSuccess = false
                var subRoundError = false

                for tc in res.toolCalls {
                    let parsedArgs: [String: Any]
                    if let data = tc.arguments.data(using: .utf8),
                       let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        parsedArgs = dict
                    } else {
                        parsedArgs = [:]
                    }

                    let preview = Self.stripANSI(LocalTools.formatPreview(name: tc.name, args: parsedArgs))
                    let wasAutoApproved = approvedTools.contains(tc.name)
                        || (autoApproveMemory && LocalTools.memoryToolNames.contains(tc.name))
                    let decision: LocalTools.ConfirmationDecision
                    if wasAutoApproved {
                        decision = .allow
                    } else {
                        decision = await withCheckedContinuation { cont in
                            self.pendingApproval = PendingToolApproval(name: tc.name, preview: preview, continuation: cont)
                        }
                    }

                    switch decision {
                    case .quit:
                        toolHistory = historyStore.appendToolRecord(
                            ToolExecutionRecord(toolName: tc.name, preview: tc.arguments, status: "Cancelled", summary: "Cancelled in sub-chat")
                        ).toolRecords
                        return
                    case .deny:
                        subRoundError = true
                        toolHistory = historyStore.appendToolRecord(
                            ToolExecutionRecord(toolName: tc.name, preview: tc.arguments, status: "Denied", summary: "Denied in sub-chat")
                        ).toolRecords
                        if let pIdx = messages.firstIndex(where: { $0.id == parentID }) {
                            messages[pIdx].subMessages.append(ChatMessageItem(role: .tool, content: "Denied by user", toolName: tc.name))
                        }
                        subAPI.append([
                            "role": "tool",
                            "tool_call_id": tc.id,
                            "content": LocalTools.jsonString(["error": "User denied execution of this tool."])
                        ])
                    case .allow:
                        let (resultStr, summary, genImagePath) = await executeApprovedTool(name: tc.name, parsedArgs: parsedArgs)
                        if Self.isToolErrorResult(resultStr, summary: summary) {
                            subRoundError = true
                        } else {
                            subRoundSuccess = true
                        }
                        toolHistory = historyStore.appendToolRecord(
                            ToolExecutionRecord(
                                toolName: tc.name,
                                preview: tc.arguments,
                                status: wasAutoApproved ? "Auto-approved" : "Allowed",
                                summary: summary
                            )
                        ).toolRecords
                        if let pIdx = messages.firstIndex(where: { $0.id == parentID }) {
                            let toolCtx = "\(summary) | output: \(String(resultStr.prefix(800)))"
                            messages[pIdx].subMessages.append(ChatMessageItem(
                                role: .tool,
                                content: summary,
                                toolName: tc.name,
                                contextContent: toolCtx,
                                generatedImagePaths: genImagePath.map { [$0] } ?? []
                            ))
                        }
                        subAPI.append([
                            "role": "tool",
                            "tool_call_id": tc.id,
                            "content": resultStr
                        ])
                    }
                }

                if subRoundError && !subRoundSuccess {
                    consecutiveErrorRounds += 1
                    if consecutiveErrorRounds >= 2 {
                        forcePlainTextRound = true
                    }
                } else if subRoundSuccess {
                    consecutiveErrorRounds = 0
                }
            } catch {
                if let pIdx = messages.firstIndex(where: { $0.id == parentID }) {
                    if let sIdx = messages[pIdx].subMessages.firstIndex(where: { $0.id == assistantID }),
                       messages[pIdx].subMessages[sIdx].content.isEmpty && messages[pIdx].subMessages[sIdx].thinking.isEmpty {
                        messages[pIdx].subMessages.remove(at: sIdx)
                    }
                    messages[pIdx].subMessages.append(ChatMessageItem(role: .error, content: error.localizedDescription))
                }
                return
            }
        }
    }
}
