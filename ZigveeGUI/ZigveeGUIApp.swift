import AppKit
import SwiftUI

final class LocalAIAppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (() -> Void)?

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

/// Tracks all open independent Zigvee windows, routes Menu Bar commands to the focused window,
/// and shares settings/API keys/MCP servers/Media Manager safely across windows.
@MainActor
final class AppWindowRegistry: ObservableObject {
    let externalAPIs = ExternalAPISettingsStore()
    let mcpStore = MCPSettingsStore()
    let primaryViewModel: ChatViewModel
    lazy var sharedMediaManager: MediaManagerViewModel = {
        let mgr = MediaManagerViewModel(externalAPIs: externalAPIs, mcpStore: mcpStore)
        mgr.onAttachImageToChat = { [weak self] url in
            self?.activeViewModel.addAttachments(urls: [url])
        }
        return mgr
    }()
    lazy var sharedMusicStudio: MusicStudioViewModel = {
        let studio = MusicStudioViewModel(externalAPIs: externalAPIs, mcpStore: mcpStore)
        studio.onBeforeGenerateFreeLocalLLM = {
            SharedLocalMetalPool.shared.shutdownAll()
        }
        return studio
    }()
    lazy var sharedVideoStudio: VideoStudioViewModel = {
        VideoStudioViewModel(
            externalAPIs: externalAPIs,
            mcpStore: mcpStore,
            musicStore: sharedMusicStudio.store,
            pictureStore: sharedMediaManager.store
        )
    }()

    @Published private(set) var focusedViewModel: ChatViewModel?
    private var openWindows: [UUID: WeakWindowBox] = [:]
    private var nsWindowsByID: [UUID: WeakNSWindowBox] = [:]
    private var primaryClaimed = false

    private final class WeakWindowBox {
        weak var vm: ChatViewModel?
        init(_ vm: ChatViewModel) { self.vm = vm }
    }

    private final class WeakNSWindowBox {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    init(autoLoadModel: Bool) {
        self.primaryViewModel = ChatViewModel(
            externalAPIs: externalAPIs,
            mcpStore: mcpStore,
            autoLoadModel: autoLoadModel,
            isSecondaryWindow: false
        )
        self.focusedViewModel = primaryViewModel
        self.openWindows[primaryViewModel.windowID] = WeakWindowBox(primaryViewModel)
    }

    var activeViewModel: ChatViewModel {
        focusedViewModel ?? primaryViewModel
    }

    /// The window that runs the MCP server, or the first window when none does.
    var mcpServerOwner: ChatViewModel {
        openWindows.values.compactMap(\.vm).first(where: \.mcpServerRunning) ?? primaryViewModel
    }

    func viewModel(for windowID: UUID) -> ChatViewModel? {
        if let vm = openWindows[windowID]?.vm {
            return vm
        }
        if primaryViewModel.windowID == windowID {
            return primaryViewModel
        }
        return focusedViewModel ?? primaryViewModel
    }

    func registerNSWindow(_ window: NSWindow, for windowID: UUID) {
        nsWindowsByID[windowID] = WeakNSWindowBox(window)
    }

    func bringMainWindowToFront(windowID: UUID) {
        if let win = nsWindowsByID[windowID]?.window {
            win.makeKeyAndOrderFront(nil)
            return
        }
        if let fallback = nsWindowsByID[primaryViewModel.windowID]?.window {
            fallback.makeKeyAndOrderFront(nil)
        }
    }

    /// Returns the primary ViewModel for the very first window, and a brand-new independent
    /// ViewModel for every additional window opened via File → New Window (`⌘N`).
    func makeWindowViewModel(autoLoadModel: Bool) -> ChatViewModel {
        if !primaryClaimed {
            primaryClaimed = true
            openWindows[primaryViewModel.windowID] = WeakWindowBox(primaryViewModel)
            return primaryViewModel
        }
        let vm = ChatViewModel(
            externalAPIs: externalAPIs,
            mcpStore: mcpStore,
            autoLoadModel: autoLoadModel,
            isSecondaryWindow: true
        )
        openWindows[vm.windowID] = WeakWindowBox(vm)
        return vm
    }

    func markFocused(_ vm: ChatViewModel) {
        openWindows[vm.windowID] = WeakWindowBox(vm)
        if focusedViewModel?.windowID != vm.windowID {
            focusedViewModel = vm
        }
    }

    func unregister(_ vm: ChatViewModel) {
        openWindows.removeValue(forKey: vm.windowID)
        nsWindowsByID.removeValue(forKey: vm.windowID)
        if vm.windowID == primaryViewModel.windowID {
            primaryClaimed = false
        }
        if focusedViewModel?.windowID == vm.windowID {
            focusedViewModel = openWindows.values.compactMap(\.vm).first ?? primaryViewModel
        }
    }

    func shutdownAllForTermination() {
        for box in openWindows.values {
            box.vm?.persistCurrentSession()
            box.vm?.saveWorkspaceState()
            box.vm?.stopBuiltInMCPServer()
            box.vm?.voice.shutdown()
            box.vm?.stopGenerating()
            box.vm?.stopSubchatGenerating()
        }
        SharedLocalMetalPool.shared.shutdownAll()
    }
}

/// Observes when its host `NSWindow` attaches and becomes key so Menu Bar commands and Sub-Chat returns target the exact window.
private struct WindowKeyObserver: NSViewRepresentable {
    var onAttach: (NSWindow) -> Void = { _ in }
    var onBecomeKey: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onAttach: onAttach, onBecomeKey: onBecomeKey)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            if let win = view?.window {
                context.coordinator.attach(to: win)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onAttach = onAttach
        context.coordinator.onBecomeKey = onBecomeKey
        if let win = nsView.window {
            context.coordinator.attach(to: win)
        }
    }

    final class Coordinator: NSObject {
        var onAttach: (NSWindow) -> Void
        var onBecomeKey: () -> Void
        private weak var observedWindow: NSWindow?
        private var observer: NSObjectProtocol?

        init(onAttach: @escaping (NSWindow) -> Void, onBecomeKey: @escaping () -> Void) {
            self.onAttach = onAttach
            self.onBecomeKey = onBecomeKey
        }

        func attach(to window: NSWindow) {
            guard observedWindow !== window else { return }
            if let obs = observer {
                NotificationCenter.default.removeObserver(obs)
            }
            observedWindow = window
            onAttach(window)
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.onBecomeKey()
            }
            if window.isKeyWindow {
                onBecomeKey()
            }
        }

        deinit {
            if let obs = observer {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }
}

/// Hosts one completely independent Zigvee chat/media window.
private struct ChatWindowHostView: View {
    @ObservedObject var registry: AppWindowRegistry
    @StateObject private var viewModel: ChatViewModel

    init(registry: AppWindowRegistry, autoLoadModel: Bool) {
        self.registry = registry
        _viewModel = StateObject(wrappedValue: registry.makeWindowViewModel(autoLoadModel: autoLoadModel))
    }

    var body: some View {
        ContentView(
            viewModel: viewModel,
            voice: viewModel.voice,
            externalAPIs: viewModel.externalAPIs,
            mcpStore: viewModel.mcpStore
        )
        .frame(minWidth: 760, minHeight: 480)
        .preferredColorScheme(viewModel.appearance.colorScheme)
        .background(
            WindowKeyObserver(
                onAttach: { win in
                    registry.registerNSWindow(win, for: viewModel.windowID)
                },
                onBecomeKey: {
                    registry.markFocused(viewModel)
                }
            )
        )
        .onAppear {
            viewModel.applyAppearance()
            registry.markFocused(viewModel)
        }
        .onDisappear {
            if viewModel.isSecondaryWindow {
                viewModel.shutdownWindow()
            } else {
                viewModel.persistCurrentSession()
                viewModel.saveWorkspaceState()
            }
            registry.unregister(viewModel)
        }
    }
}

@main
struct LocalAIGUIApp: App {
    @NSApplicationDelegateAdaptor(LocalAIAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var registry: AppWindowRegistry
    private let autoLoadModel: Bool

    init() {
        let isScreenshotMode = CommandLine.arguments.contains("--render-screenshots")
        self.autoLoadModel = !isScreenshotMode
        Self.migrateLegacyLocalAIDataIfNeeded()
        let reg = AppWindowRegistry(autoLoadModel: !isScreenshotMode)
        _registry = StateObject(wrappedValue: reg)

        DispatchQueue.main.async {
            if let icon = NSImage(named: "AppIcon") {
                NSApplication.shared.applicationIconImage = icon
            } else if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                      let icon = NSImage(contentsOf: url) {
                NSApplication.shared.applicationIconImage = icon
            }

            if let idx = CommandLine.arguments.firstIndex(of: "--render-screenshots"),
               idx + 1 < CommandLine.arguments.count {
                let outDir = URL(fileURLWithPath: CommandLine.arguments[idx + 1])
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    await ScreenshotExporter.renderAll(to: outDir)
                    NSApplication.shared.terminate(nil)
                    Foundation.exit(0)
                }
            }
        }
    }

    private var activeVM: ChatViewModel {
        registry.activeViewModel
    }

    /// Seamlessly migrates existing LocalAI documents & App Support files to Zigvee on first launch (never overwrites).
    private static func migrateLegacyLocalAIDataIfNeeded() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let pairs: [(URL, URL)] = [
            (home.appendingPathComponent("Documents/LocalAI"), home.appendingPathComponent("Documents/Zigvee")),
            (home.appendingPathComponent("Library/Application Support/LocalAI"), home.appendingPathComponent("Library/Application Support/Zigvee"))
        ]
        for (legacy, modern) in pairs {
            guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: modern.path) else { continue }
            try? fm.createDirectory(at: modern.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: legacy, to: modern)
        }
    }

    var body: some Scene {
        // Value-keyed WindowGroup guarantees `openWindow(id: "chat-window", value: UUID())` ALWAYS opens
        // a brand-new simultaneous window without closing or replacing any existing window!
        WindowGroup("Zigvee", id: "chat-window", for: UUID.self) { _ in
            ChatWindowHostView(registry: registry, autoLoadModel: autoLoadModel)
                .onAppear {
                    let reg = registry
                    appDelegate.onWillTerminate = {
                        MainActor.assumeIsolated {
                            reg.shutdownAllForTermination()
                        }
                    }
                }
        } defaultValue: {
            UUID()
        }
        .defaultSize(width: 1240, height: 700)
        .commands {
            // App Menu: About & Settings
            CommandGroup(replacing: .appInfo) {
                Button("About \(AppMetadata.appName)") {
                    let credits = NSMutableAttributedString(
                        string: "Developer: \(AppMetadata.developerName)\nEmail: \(AppMetadata.developerEmail)\n\(AppMetadata.repositoryURL)\n\nPowered in-process by llama.cpp on Apple Silicon Metal.",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 11),
                            .foregroundColor: NSColor.secondaryLabelColor
                        ]
                    )
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [
                        .applicationName: AppMetadata.appName,
                        .applicationVersion: AppMetadata.version,
                        .credits: credits,
                        .init(rawValue: "Copyright"): AppMetadata.copyright
                    ])
                }
            }

            CommandGroup(replacing: .appSettings) {
                Button("Settings & Model Downloads…") {
                    activeVM.refreshModels()
                    activeVM.showSettingsSheet = true
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            // File Menu: New Window (⌘N), New Chat (⌘K), Import, Export, Settings
            CommandGroup(replacing: .newItem) {
                Button("New Window") {
                    openWindow(id: "chat-window", value: UUID())
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("New Conversation") {
                    activeVM.clearConversation()
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("New Conversation Folder…") {
                    activeVM.showSidebar = true
                    activeVM.showNewFolderSheet = true
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Divider()

                Button("Attach Files…") {
                    activeVM.attachFilesPanel()
                }
                .keyboardShortcut("u", modifiers: .command)

                Divider()

                Button("Import Conversation…") {
                    activeVM.importConversationPanel()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button("Export Conversation…") {
                    activeVM.exportConversationPanel()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(activeVM.messages.isEmpty)

                Button("Save Chat as PDF…") {
                    activeVM.saveCurrentChatAsPDF()
                }
                .disabled(activeVM.messages.isEmpty || activeVM.isGenerating)

                Divider()

                Button("Open GGUF Model…") {
                    activeVM.pickModelFile()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Settings & Models…") {
                    activeVM.refreshModels()
                    activeVM.showSettingsSheet = true
                }
            }

            // View Menu: Toggle Conversations Sidebar & Appearance (Light / Dark / System)
            CommandGroup(after: .sidebar) {
                Button(activeVM.showSidebar ? "Hide Conversations Sidebar" : "Show Conversations Sidebar") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        activeVM.showSidebar.toggle()
                    }
                }
                .keyboardShortcut("\\", modifiers: .command)

                Button(activeVM.showInspector ? "Hide Model Controls Panel" : "Show Model Controls Panel") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        activeVM.showInspector.toggle()
                    }
                }
                .keyboardShortcut("\\", modifiers: [.command, .option])

                Divider()

                Picker("Appearance", selection: Binding(
                    get: { activeVM.appearance },
                    set: { activeVM.appearance = $0 }
                )) {
                    ForEach(AppAppearance.allCases) { mode in
                        Label(mode.label, systemImage: mode.icon).tag(mode)
                    }
                }

                Button("Toggle Light / Dark Mode") {
                    activeVM.toggleLightDarkAppearance()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }

            // Tools Menu: History, Memory, Toggles, Approvals
            CommandMenu("Tools") {
                Button("History…") {
                    activeVM.persistCurrentSession()
                    activeVM.refreshHistory()
                    activeVM.showHistorySheet = true
                }
                .keyboardShortcut("y", modifiers: .command)

                Menu("LLM") {
                    Button("Train…") {
                        openWindow(id: "llm-trainer")
                    }
                    .keyboardShortcut("t", modifiers: [.command, .shift])

                    Button("Model Optimizer & Local RAG…") {
                        openWindow(id: "model-optimizer")
                    }
                    .keyboardShortcut("o", modifiers: [.command, .shift])

                    Button("World Model & Hot Modules…") {
                        openWindow(id: "zigvee-runtime")
                    }
                    .keyboardShortcut("j", modifiers: [.command, .shift])
                }

                Menu("Media") {
                    Button("Picture Studio…") {
                        openWindow(id: "media-manager")
                    }
                    .keyboardShortcut("i", modifiers: [.command, .shift])

                    Button("Video Studio…") {
                        openWindow(id: "video-studio")
                    }
                    .keyboardShortcut("v", modifiers: [.command, .shift])

                    Button("Music Studio…") {
                        openWindow(id: "music-studio")
                    }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                }

                Button("My Papers…") {
                    openWindow(id: "papers")
                }

                Button("Flyer…") {
                    openWindow(id: "flyer")
                }

                Button("AutoLoop…") {
                    openWindow(id: "autoloop")
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])

                Divider()

                Button("Memory Files (.md)…") {
                    activeVM.refreshMemoryFiles()
                    activeVM.showMemorySheet = true
                }
                .keyboardShortcut("m", modifiers: .command)

                Button("Open Memory Folder in Finder") {
                    activeVM.openMemoryFolderInFinder()
                }

                Divider()

                Toggle("Enable Local Tool-Calling", isOn: Binding(
                    get: { activeVM.enableTools },
                    set: { activeVM.enableTools = $0 }
                ))
                Toggle("Enable Thinking / Reasoning Mode", isOn: Binding(
                    get: { activeVM.enableThinking },
                    set: { activeVM.enableThinking = $0 }
                ))
                Toggle("Auto-Approve Markdown Memory Saves", isOn: Binding(
                    get: { activeVM.autoApproveMemory },
                    set: { activeVM.autoApproveMemory = $0 }
                ))

                Divider()

                Toggle("Spoken Responses (Text-to-Speech)", isOn: Binding(
                    get: { activeVM.voice.spokenResponsesEnabled },
                    set: { activeVM.voice.spokenResponsesEnabled = $0 }
                ))
                Toggle("Voice Input (Microphone)", isOn: Binding(
                    get: { activeVM.voice.microphoneEnabled },
                    set: { activeVM.voice.microphoneEnabled = $0 }
                ))

                Button("Toggle Microphone Listening") {
                    activeVM.voice.toggleListening(existingDraft: activeVM.inputText)
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!activeVM.voice.microphoneEnabled || activeVM.isLoadingModel)

                Button("Stop Speaking") {
                    activeVM.voice.stopSpeaking()
                }
                .disabled(!activeVM.voice.isSpeaking)

                Divider()

                Button("Reset Session Tool Approvals") {
                    activeVM.resetSessionToolApprovals()
                }

                Divider()

                Button("Stop Generating") {
                    activeVM.stopGenerating()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!activeVM.isGenerating)
            }

            // Help Menu: Native Help Guide + GitHub Wiki
            CommandGroup(replacing: .help) {
                Button("Zigvee Help") {
                    activeVM.showHelpSheet = true
                }
                .keyboardShortcut("?", modifiers: .command)

                Button("Open GitHub Wiki") {
                    if let url = URL(string: "https://github.com/m4573rn3rd-sketch/zigvee/wiki") {
                        NSWorkspace.shared.open(url)
                    }
                }

                Button("Open Zigvee Memory Folder") {
                    activeVM.openMemoryFolderInFinder()
                }
            }
        }

        Window("LLM Trainer — Swift .gguf Studio", id: "llm-trainer") {
            LLMTrainerWindowView(chatViewModel: registry.primaryViewModel)
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 920, height: 640)

        Window("Model Optimizer & Local RAG", id: "model-optimizer") {
            ModelOptimizerWindowView(chatViewModel: registry.primaryViewModel)
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 920, height: 660)

        Window("World Model & Hot Modules", id: "zigvee-runtime") {
            RuntimeWindowView(databaseURL: registry.primaryViewModel.memoryStore.databaseURL)
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 720, height: 560)

        Window("AutoLoop", id: "autoloop") {
            AutoLoopWindowView(registry: registry)
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 900, height: 760)

        Window("My Papers", id: "papers") {
            PapersWindowView(database: try? ZigveeDatabase.shared(at: registry.primaryViewModel.memoryStore.databaseURL))
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 620, height: 460)

        Window("Flyer", id: "flyer") {
            FlyerWindowView()
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 500, height: 440)

        Window("Picture Studio", id: "media-manager") {
            MediaManagerWindowView(media: registry.sharedMediaManager)
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 960, height: 640)

        Window("Video Studio", id: "video-studio") {
            VideoStudioWindowView(viewModel: registry.sharedVideoStudio)
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 1120, height: 760)

        Window("Music Studio", id: "music-studio") {
            MusicStudioWindowView(viewModel: registry.sharedMusicStudio)
                .preferredColorScheme(registry.primaryViewModel.appearance.colorScheme)
        }
        .defaultSize(width: 1120, height: 760)

        WindowGroup("Sub-Conversation", id: "subchat-window", for: SubchatWindowRequest.self) { $req in
            if let req, let targetVM = registry.viewModel(for: req.windowID) {
                SubConversationWindowView(
                    parentMessageID: req.parentMessageID,
                    viewModel: targetVM,
                    voice: targetVM.voice,
                    externalAPIs: targetVM.externalAPIs,
                    mcpStore: targetVM.mcpStore,
                    onReturnToMain: {
                        registry.bringMainWindowToFront(windowID: req.windowID)
                    }
                )
                .preferredColorScheme(targetVM.appearance.colorScheme)
            } else {
                Text("Sub-Conversation parent chat is no longer open.")
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 400, minHeight: 240)
            }
        }
        .defaultSize(width: 780, height: 620)
    }
}

@MainActor
private enum ScreenshotExporter {
    static func renderAll(to outputDir: URL) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let tempRoot = fm.temporaryDirectory.appendingPathComponent("localai-shot-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempRoot) }

        let memStore = MemoryStore(directory: tempRoot.appendingPathComponent("memory"))
        _ = try? memStore.appendEntry(topic: nil, entry: "Developer: Brandon McClain — prefers native Swift & Apple Silicon Metal.")
        _ = try? memStore.appendEntry(topic: nil, entry: "Runs 8 GB Apple Silicon Mac with Qwen3.5-4B, Phi-4-mini, and Gemma 3n.")
        _ = try? memStore.appendEntry(topic: "projects", entry: "Building zigvee (SwiftUI + llama.cpp) and MOPy Fish macOS.")

        let histStore = ChatHistoryStore(directory: tempRoot.appendingPathComponent("history"))
        let (workFolder, _) = histStore.createFolder(name: "Coding", icon: "terminal", colorHex: "#2F80ED")
        let (researchFolder, _) = histStore.createFolder(name: "Research", icon: "sparkles", colorHex: "#AF52DE")
        let (mediaFolder, _) = histStore.createFolder(name: "Media", icon: "star", colorHex: "#30A46C")

        let mainSession = SavedChatSession(
            title: "Summarize release notes & check git status",
            createdAt: Date().addingTimeInterval(-900),
            updatedAt: Date().addingTimeInterval(-60),
            modelName: "Qwen3.5-4B-Q4_K_M.gguf",
            messages: [
                PersistedChatMessage(role: .user, content: "Summarize the attached notes and check my git branch."),
                PersistedChatMessage(role: .tool, content: "exit 0 — main (clean working tree)", toolName: "run_command"),
                PersistedChatMessage(
                    role: .assistant,
                    content: "You're on branch **main** with a clean working tree.\n\n**Summary of `release-notes.md`:**\n- Nested color-coded **Folders & `#tag` Grouping** (`⌘\\`)\n- Adaptive right **Model & Media Controls** (`⌥⌘\\`)\n- Native **Sub-Conversation Windows** & **Multi-Window (`⌘N`)**\n- **Antigravity (`agy` CLI)**, **MCP Server**, and **Media Manager (`⇧⌘I`)**",
                    thinking: "Checked the current git branch and summarized the attached Markdown file concisely.",
                    stats: "[92 tok @ 21.4 tok/s | prompt 418 tok @ 265 tok/s]",
                    subMessages: [
                        PersistedChatMessage(role: .user, content: "Which tests cover the MCP image server?"),
                        PersistedChatMessage(role: .assistant, content: "MemoryStoreTests verifies MCP initialize, tools/list, generate_image, and /v1/images/generations.")
                    ],
                    sources: [.init(number: 1, kind: "paper", title: "release-notes.docx", link: ""), .init(number: 2, kind: "web", title: "Swift.org", link: "https://www.swift.org")]
                )
            ],
            folderID: workFolder.id,
            isPinned: true,
            tags: ["swift", "release", "metal"]
        )
        let s2 = SavedChatSession(
            title: "Compare Gemma 3n E4B vs Gemini 2.5 Flash",
            createdAt: Date().addingTimeInterval(-3600),
            updatedAt: Date().addingTimeInterval(-1800),
            modelName: "Gemini: gemini-2.5-flash",
            messages: [
                PersistedChatMessage(role: .user, content: "Compare Gemma 3n E4B locally vs Gemini 2.5 Flash in the cloud."),
                PersistedChatMessage(role: .assistant, content: "Gemma 3n E4B runs 100% offline on Metal; Gemini 2.5 Flash adds fast multimodal vision & large context.")
            ],
            folderID: researchFolder.id,
            tags: ["models", "benchmarks"]
        )
        let s3 = SavedChatSession(
            title: "Sunset mountain landscape art concepts",
            createdAt: Date().addingTimeInterval(-5400),
            updatedAt: Date().addingTimeInterval(-3000),
            modelName: "Local: stable-diffusion-v1-5-Q4_0.gguf",
            messages: [
                PersistedChatMessage(role: .user, content: "Create a watercolor painting of alpine peaks at golden hour."),
                PersistedChatMessage(role: .assistant, content: "Generated 512×512 image via Local Metal Diffusion.")
            ],
            folderID: mediaFolder.id,
            tags: ["art", "metal"]
        )
        let s4 = SavedChatSession(
            title: "Quick scratchpad notes",
            createdAt: Date().addingTimeInterval(-7200),
            updatedAt: Date().addingTimeInterval(-5400),
            modelName: "Antigravity (agy CLI)",
            messages: [
                PersistedChatMessage(role: .user, content: "Check the Swift build status."),
                PersistedChatMessage(role: .assistant, content: "All 56 XCTest unit tests passed with 0 warnings.")
            ],
            folderID: nil,
            tags: ["swift"]
        )
        _ = histStore.upsertSession(s4)
        _ = histStore.upsertSession(s3)
        _ = histStore.upsertSession(s2)
        _ = histStore.upsertSession(mainSession)
        _ = histStore.recordTokenUsage(isCloud: false, providerKey: nil, promptTokens: 4820, completionTokens: 1640)
        _ = histStore.recordTokenUsage(isCloud: true, providerKey: "gemini", promptTokens: 2150, completionTokens: 890)
        _ = histStore.recordTokenUsage(isCloud: true, providerKey: "claude", promptTokens: 960, completionTokens: 410)

        let apiStore = ExternalAPISettingsStore(storageURL: tempRoot.appendingPathComponent("api_keys.json"))
        apiStore.geminiKey = "demo-masked-key-placeholder"
        apiStore.claudeKey = "demo-masked-key-placeholder"
        apiStore.geminiModel = "gemini-2.5-flash"
        apiStore.openaiModel = "gpt-4o-mini"
        apiStore.claudeModel = "claude-sonnet-4-20250514"

        let demoMCP = MCPSettingsStore(storageURL: tempRoot.appendingPathComponent("mcp_servers.json"))
        _ = demoMCP.addServer(name: "MCP Server", url: "http://mcp-host.local:8090/mcp", modelName: "qwen2.5:0.5b")

        let vm = ChatViewModel(
            memoryStore: memStore,
            historyStore: histStore,
            externalAPIs: apiStore,
            mcpStore: demoMCP,
            autoLoadModel: false
        )
        vm.refreshHistory()
        vm.refreshMemoryFiles()
        vm.restoreSession(mainSession)
        let demoModelURL = vm.modelsDir.appendingPathComponent("Qwen3.5-4B-Q4_K_M.gguf")
        vm.activeSelection = .local(demoModelURL)
        vm.selectedModelURL = demoModelURL
        vm.isLoadingModel = false
        vm.modelStatus = "Qwen3.5-4B-Q4_K_M.gguf (qwen35 4B Q4_K_M, ctx 4096) — Metal ready"
        vm.showSidebar = true
        vm.showInspector = true
        vm.pendingAttachments = [
            ChatAttachment(
                filename: "architecture.pdf",
                fileExtension: "pdf",
                byteCount: 48_200,
                originalPath: "/tmp/architecture.pdf",
                kind: .text("Demo PDF")
            )
        ]

        // 1. Dark Mode 3-pane Chat Window (Nested Color Folders, #Tags, Sub-chat pill, Controls)
        await renderView(
            ContentView(viewModel: vm, voice: vm.voice, externalAPIs: vm.externalAPIs, mcpStore: vm.mcpStore),
            size: NSSize(width: 1240, height: 720),
            appearance: .darkAqua,
            to: outputDir.appendingPathComponent("zigvee-chat.png")
        )

        // 2. Light Mode 3-pane Chat Window
        await renderView(
            ContentView(viewModel: vm, voice: vm.voice, externalAPIs: vm.externalAPIs, mcpStore: vm.mcpStore),
            size: NSSize(width: 1240, height: 720),
            appearance: .aqua,
            to: outputDir.appendingPathComponent("zigvee-chat-light.png")
        )

        if let demoDatabase = try? ZigveeDatabase(url: tempRoot.appendingPathComponent("papers.db")) {
            for name in ["Garden plan.txt", "Bee study.txt"] { try? PaperLibrary.add(name: name, data: Data("Sample text about \(name).".utf8), database: demoDatabase) }
            await renderView(PapersWindowView(database: demoDatabase), size: NSSize(width: 620, height: 460), appearance: .darkAqua, to: outputDir.appendingPathComponent("zigvee-papers.png"))
        }
        await renderView(FlyerWindowView(), size: NSSize(width: 500, height: 440), appearance: .darkAqua, to: outputDir.appendingPathComponent("zigvee-flyer.png"))

        // 3. Media Mode Active + Inline Generated Artwork Preview + Media Manager Studio
        let demoMediaDir = tempRoot.appendingPathComponent("demo_media")
        let demoMediaStore = MediaLibraryStore(directory: demoMediaDir)
        try? demoMediaStore.ensureDirectory()
        let art1URL = demoMediaDir.appendingPathComponent("demo-sunset-peaks.png")
        let art2URL = demoMediaDir.appendingPathComponent("demo-neon-reef.png")
        writeDemoArtwork(to: art1URL, topColor: NSColor(calibratedRed: 0.14, green: 0.22, blue: 0.48, alpha: 1), bottomColor: NSColor(calibratedRed: 0.94, green: 0.48, blue: 0.24, alpha: 1), accent: NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.45, alpha: 0.92))
        writeDemoArtwork(to: art2URL, topColor: NSColor(calibratedRed: 0.04, green: 0.18, blue: 0.34, alpha: 1), bottomColor: NSColor(calibratedRed: 0.08, green: 0.66, blue: 0.68, alpha: 1), accent: NSColor(calibratedRed: 0.68, green: 0.38, blue: 0.95, alpha: 0.85))
        let item1 = MediaItem(filename: art1URL.lastPathComponent, prompt: "Golden hour alpine mountain reflection, watercolor painting", backend: "Local Metal", modelName: "stable-diffusion-v1-5-Q4_0.gguf", aspectRatio: "1:1", width: 512, height: 512)
        let item2 = MediaItem(filename: art2URL.lastPathComponent, prompt: "Bioluminescent coral reef under moonlight, digital art", backend: "MCP Server", modelName: "stable-diffusion-v1-5-Q4_0.gguf", aspectRatio: "1:1", width: 256, height: 256)
        _ = demoMediaStore.addItem(item2)
        _ = demoMediaStore.addItem(item1)

        vm.mediaManager.store = demoMediaStore
        vm.mediaManager.refreshLibrary()
        vm.mediaManager.selectedItemID = item1.id
        vm.mediaManager.selectedBackend = .localMetal
        vm.isMediaMode = true
        vm.pendingAttachments = []
        vm.messages = [
            ChatMessageItem(role: .user, content: "Golden hour alpine mountain reflection, watercolor painting"),
            ChatMessageItem(
                role: .assistant,
                content: "Generated 512×512 image via **Local Metal** (`stable-diffusion-v1-5-Q4_0.gguf`). Double-click the image to open it, or manage all images in **Tools → Media → Manager (⇧⌘I)**.",
                stats: "512×512 • 44.2s • Local Metal",
                modelLabel: "Local: stable-diffusion-v1-5-Q4_0.gguf",
                generatedImagePaths: [art1URL.path]
            )
        ]
        await renderView(
            ContentView(viewModel: vm, voice: vm.voice, externalAPIs: vm.externalAPIs, mcpStore: vm.mcpStore),
            size: NSSize(width: 1240, height: 720),
            appearance: .darkAqua,
            to: outputDir.appendingPathComponent("zigvee-media-mode.png")
        )

        // 4. Media Manager Studio Window (⇧⌘I)
        await renderView(
            MediaManagerWindowView(media: vm.mediaManager),
            size: NSSize(width: 1020, height: 660),
            appearance: .darkAqua,
            to: outputDir.appendingPathComponent("zigvee-media-manager.png")
        )

        // 5. Settings Sheet (Storage & Save Locations, Appearance, Voice, External APIs, MCP, Downloader)
        vm.isMediaMode = false
        await renderView(
            SettingsSheetView(viewModel: vm, downloader: vm.downloader, voice: vm.voice, externalAPIs: vm.externalAPIs, mcpStore: vm.mcpStore),
            size: NSSize(width: 720, height: 680),
            appearance: .darkAqua,
            to: outputDir.appendingPathComponent("zigvee-settings.png")
        )

        // 6. Persistent Markdown Memory Manager Sheet
        await renderView(
            MemoryManagerSheet(viewModel: vm),
            size: NSSize(width: 740, height: 520),
            appearance: .darkAqua,
            to: outputDir.appendingPathComponent("zigvee-memory.png")
        )
    }

    private static func writeDemoArtwork(to url: URL, topColor: NSColor, bottomColor: NSColor, accent: NSColor) {
        let size = NSSize(width: 512, height: 512)
        let img = NSImage(size: size)
        img.lockFocus()
        let grad = NSGradient(starting: bottomColor, ending: topColor)
        grad?.draw(in: NSRect(origin: .zero, size: size), angle: 90)
        accent.setFill()
        NSBezierPath(ovalIn: NSRect(x: 186, y: 270, width: 140, height: 140)).fill()
        NSColor(calibratedWhite: 0.08, alpha: 0.72).setFill()
        let ridge = NSBezierPath()
        ridge.move(to: NSPoint(x: 0, y: 0))
        ridge.line(to: NSPoint(x: 0, y: 185))
        ridge.line(to: NSPoint(x: 145, y: 295))
        ridge.line(to: NSPoint(x: 260, y: 215))
        ridge.line(to: NSPoint(x: 385, y: 310))
        ridge.line(to: NSPoint(x: 512, y: 195))
        ridge.line(to: NSPoint(x: 512, y: 0))
        ridge.close()
        ridge.fill()
        img.unlockFocus()
        if let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url, options: .atomic)
        }
    }

    private static func renderView<V: View>(
        _ view: V,
        size: NSSize,
        appearance name: NSAppearance.Name,
        to url: URL
    ) async {
        let nsApp = NSAppearance(named: name)
        NSApplication.shared.appearance = nsApp
        let scheme: ColorScheme = (name == .darkAqua) ? .dark : .light

        let wrapped = view
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, scheme)

        let hosting = NSHostingView(rootView: wrapped)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = nsApp

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = nsApp
        window.backgroundColor = .windowBackgroundColor
        window.title = "Zigvee"
        window.contentView = hosting
        window.orderFront(nil)

        // Let SwiftUI complete layout & state updates
        for _ in 0..<5 {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        hosting.layoutSubtreeIfNeeded()

        let bounds = hosting.bounds
        let scale: CGFloat = 2.0
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width * scale),
            pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            window.orderOut(nil)
            return
        }
        rep.size = bounds.size

        // Paint opaque window background first so transparent ScrollView/Sheet regions never turn white
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            nsApp?.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                bounds.fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        hosting.cacheDisplay(in: bounds, to: rep)

        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url, options: .atomic)
        }
        window.orderOut(nil)
    }
}
