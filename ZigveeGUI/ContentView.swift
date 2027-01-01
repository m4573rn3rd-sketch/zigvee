import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var voice: VoiceController
    @ObservedObject var externalAPIs: ExternalAPISettingsStore
    @ObservedObject var mcpStore: MCPSettingsStore
    @Environment(\.openWindow) private var openWindow
    @State private var isDroppingFiles: Bool = false
    @State private var showCurrentChatTagSheet: Bool = false

    var body: some View {
        HSplitView {
            if viewModel.showSidebar {
                ConversationSidebarView(viewModel: viewModel)
                    .frame(minWidth: 225, idealWidth: 260, maxWidth: 340)
            }

            VStack(spacing: 0) {
                statusBar
                Divider()
                messageList
                if let approval = viewModel.pendingApproval {
                    Divider()
                    ToolApprovalBanner(
                        approval: approval,
                        onAllow: { viewModel.resolveApproval(.allow) },
                        onAlwaysAllow: { viewModel.approveAlways() },
                        onDeny: { viewModel.resolveApproval(.deny) }
                    )
                }
                Divider()
                inputBar
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if isDroppingFiles {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                        .background(Color.accentColor.opacity(0.08))
                        .overlay {
                            Label("Drop files to attach to message", systemImage: "paperclip.circle.fill")
                                .font(.headline)
                                .padding(14)
                                .background(.regularMaterial)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [UTType.fileURL], isTargeted: $isDroppingFiles) { providers in
                for provider in providers {
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        guard let data = item as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                        Task { @MainActor in
                            viewModel.addAttachments(urls: [url])
                        }
                    }
                }
                return true
            }

            if viewModel.showInspector {
                ModelInspectorView(
                    viewModel: viewModel,
                    voice: voice,
                    externalAPIs: externalAPIs,
                    mcpStore: mcpStore,
                    media: viewModel.mediaManager
                )
                .frame(minWidth: 245, idealWidth: 280, maxWidth: 360)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.showSidebar.toggle()
                    }
                } label: {
                    Label("Sidebar", systemImage: "sidebar.left")
                }
                .help("Toggle Conversations & Folders Sidebar (⌘\\)")
            }

            ToolbarItemGroup(placement: .automatic) {
                if viewModel.isMediaMode {
                    MediaModeModelMenu(
                        viewModel: viewModel,
                        media: viewModel.mediaManager,
                        externalAPIs: externalAPIs,
                        mcpStore: mcpStore,
                        onOpenMediaManager: { openWindow(id: "media-manager") }
                    )
                } else {
                Menu {
                    Section("Local Models (Apple Silicon Metal)") {
                        if viewModel.availableModels.isEmpty {
                            Text("No local .gguf files found")
                        } else {
                            ForEach(viewModel.availableModels, id: \.self) { url in
                                Button {
                                    viewModel.selectModel(.local(url))
                                } label: {
                                    HStack {
                                        Text(url.lastPathComponent)
                                        if viewModel.activeSelection == .local(url) {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Section("External APIs (Cloud)") {
                        ForEach(ExternalAPIProvider.allCases) { provider in
                            let hasKey = externalAPIs.hasKey(for: provider)
                            let currentModel = externalAPIs.modelName(for: provider)
                            let modelChoices: [String] = {
                                var list = provider.suggestedModels
                                if !list.contains(currentModel) {
                                    list.insert(currentModel, at: 0)
                                }
                                return list
                            }()

                            Menu {
                                ForEach(modelChoices, id: \.self) { modelID in
                                    Button {
                                        viewModel.selectCloudModel(provider: provider, model: modelID)
                                    } label: {
                                        HStack {
                                            Text(modelID)
                                            if viewModel.activeSelection == .external(provider) && currentModel == modelID {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                                Divider()
                                Button("Configure \(provider.shortName) Key & Custom Model…") {
                                    viewModel.showSettingsSheet = true
                                }
                            } label: {
                                Text("\(provider.displayName)\(hasKey ? "" : " (Add Key)")")
                            }
                        }
                    }

                    Section("External MCP Servers") {
                        if mcpStore.servers.isEmpty {
                            Button("Add External MCP Server…") {
                                viewModel.showSettingsSheet = true
                            }
                        } else {
                            ForEach(mcpStore.servers) { srv in
                                let status = mcpStore.statuses[srv.id]
                                let models: [String] = {
                                    var list = status?.discoveredModels ?? []
                                    if !srv.modelName.isEmpty && !list.contains(srv.modelName) {
                                        list.insert(srv.modelName, at: 0)
                                    }
                                    if list.isEmpty { list = ["default"] }
                                    return list
                                }()
                                Menu {
                                    ForEach(models, id: \.self) { m in
                                        Button {
                                            viewModel.selectMCPModel(serverID: srv.id, model: m)
                                        } label: {
                                            HStack {
                                                Text(m)
                                                if viewModel.activeSelection == .mcp(srv.id) && (srv.modelName == m || (srv.modelName.isEmpty && m == "default")) {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                    Divider()
                                    Button("Configure MCP Servers…") {
                                        viewModel.showSettingsSheet = true
                                    }
                                } label: {
                                    Text(srv.name)
                                }
                            }
                        }
                    }

                    Section("Antigravity CLI (agy)") {
                        Menu {
                            ForEach(viewModel.agyModels) { opt in
                                Button {
                                    viewModel.selectAgyCLI(model: opt.id)
                                } label: {
                                    HStack {
                                        Text(opt.displayName)
                                        if viewModel.activeSelection == .agyCLI && viewModel.agySelectedModel == opt.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                            Divider()
                            Button("Refresh agy Models") {
                                viewModel.refreshAgyModels()
                            }
                        } label: {
                            Text("Antigravity CLI (agy)\(viewModel.agyBinaryAvailable ? "" : " — Not Installed")")
                        }
                    }

                    Divider()

                    Button("Open Local .gguf File…") {
                        viewModel.pickModelFile()
                    }
                    Button("Settings, MCP & Download Models…") {
                        viewModel.refreshModels()
                        viewModel.showSettingsSheet = true
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: viewModel.isUsingAgyCLI ? "terminal.fill" : (viewModel.isUsingMCPServer ? "server.rack" : (viewModel.isUsingExternalAPI ? "cloud" : "cpu")))
                        Text(viewModel.activeModelDisplayName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: 230)
                }
                .menuStyle(.borderedButton)
                .help("Switch between local Metal models and Cloud API models (Gemini, ChatGPT, Claude)")
                }

                Toggle(isOn: $viewModel.isMediaMode) {
                    Label("Picture", systemImage: viewModel.isMediaMode ? "wand.and.stars.inverse" : "photo.badge.plus")
                }
                .toggleStyle(.button)
                .tint(.accentColor)
                .help(viewModel.isMediaMode ? "Exit Picture Generation Mode (return to Chat LLMs)" : "Switch to Picture Generation Mode (Nano Banana 3, Local Metal & MCP Image Models)")

                Button {
                    openWindow(id: "video-studio")
                } label: {
                    Label("Video", systemImage: "film.stack")
                }
                .help("Open Video Studio — Swift Metal Storyboard, Image-to-Video, Google Veo, Sora & MCP (⇧⌘V)")

                Button {
                    openWindow(id: "music-studio")
                } label: {
                    Label("Music", systemImage: "music.note.list")
                }
                .help("Open Music Studio — Multi-Model Swift & Cloud Song Generator (⇧⌘M)")

                Button {
                    viewModel.pickModelFile()
                } label: {
                    Label("Open GGUF", systemImage: "folder")
                }
                .help("Open a .gguf model file")
                .disabled(viewModel.isGenerating || viewModel.isLoadingModel)

                Toggle(isOn: $viewModel.enableThinking) {
                    Label("Thinking", systemImage: "brain")
                }
                .toggleStyle(.button)
                .help("Toggle model reasoning/thinking mode")

                Toggle(isOn: $viewModel.enableTools) {
                    Label("Tools", systemImage: "wrench.and.screwdriver")
                }
                .toggleStyle(.button)
                .help("Allow tool calls (with confirmation prompt)")

                Button {
                    viewModel.refreshMemoryFiles()
                    viewModel.showMemorySheet = true
                } label: {
                    Label("Memory", systemImage: "doc.text")
                }
                .help("View, create & edit Markdown (.md) memory files (⌘M)")

                Button {
                    viewModel.toggleLightDarkAppearance()
                } label: {
                    Label("Appearance", systemImage: viewModel.appearance.icon)
                }
                .help("Toggle Light / Dark Mode (⇧⌘D) • Current: \(viewModel.appearance.label)")

                Button {
                    viewModel.refreshModels()
                    viewModel.showSettingsSheet = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Settings & Download GGUF Models (⌘,)")

                Button {
                    viewModel.clearConversation()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .help("Clear conversation (⌘K)")

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.showInspector.toggle()
                    }
                } label: {
                    Label("Controls", systemImage: "sidebar.right")
                }
                .help("Toggle Model Controls Panel (⌥⌘\\)")
            }
        }
        .background {
            EmptyView()
                .sheet(isPresented: $viewModel.showMemorySheet) {
                    MemoryManagerSheet(viewModel: viewModel)
                }
        }
        .background {
            EmptyView()
                .sheet(isPresented: $viewModel.showSettingsSheet) {
                    SettingsSheetView(
                        viewModel: viewModel,
                        downloader: viewModel.downloader,
                        voice: voice,
                        externalAPIs: externalAPIs,
                        mcpStore: mcpStore
                    )
                }
        }
        .background {
            EmptyView()
                .sheet(isPresented: $viewModel.showHistorySheet) {
                    HistorySheetView(viewModel: viewModel)
                }
        }
        .background {
            EmptyView()
                .sheet(isPresented: $viewModel.showHelpSheet) {
                    HelpSheetView(viewModel: viewModel)
                }
        }
        .background {
            EmptyView()
                .sheet(isPresented: $showCurrentChatTagSheet) {
                    TagEditorSheet(
                        conversationTitle: viewModel.savedSessions.first(where: { $0.id == viewModel.currentSessionID })?.title ?? "Current Conversation",
                        initialTags: viewModel.currentSessionTags,
                        suggestedTags: viewModel.allUsedTags.map(\.tag)
                    ) { updatedTags in
                        viewModel.setTags(updatedTags, for: viewModel.currentSessionID)
                    }
                }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if viewModel.isLoadingModel {
                ProgressView()
                    .controlSize(.small)
            } else {
                Circle()
                    .fill(viewModel.isGenerating ? Color.orange : Color.green)
                    .frame(width: 8, height: 8)
            }
            Text(viewModel.modelStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            // Current conversation tag chips + little "+" button to create/add tags
            HStack(spacing: 4) {
                ForEach(viewModel.currentSessionTags.prefix(3), id: \.self) { tag in
                    Button {
                        if viewModel.selectedTagFilter?.caseInsensitiveCompare(tag) == .orderedSame {
                            viewModel.selectedTagFilter = nil
                        } else {
                            viewModel.selectedTagFilter = tag
                            viewModel.showSidebar = true
                        }
                    } label: {
                        Text("#\(tag)")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.accentColor.opacity(0.14))
                            .foregroundStyle(Color.accentColor)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Filter conversations tagged #\(tag)")
                }
                Button {
                    showCurrentChatTagSheet = true
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "plus")
                            .font(.system(size: 9, weight: .bold))
                        Image(systemName: "tag")
                            .font(.system(size: 9))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.14))
                    .foregroundStyle(.secondary)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Add or edit tags for this conversation")
            }

            Spacer(minLength: 4)
            if voice.isSpeaking {
                Button {
                    voice.stopSpeaking()
                } label: {
                    Label("Speaking", systemImage: "speaker.wave.2.fill")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Stop spoken response")
            }
            Text("\(viewModel.isUsingAgyCLI ? "Antigravity (agy)" : (viewModel.isUsingMCPServer ? "External MCP" : (viewModel.isUsingExternalAPI ? "Cloud API" : "In-process Metal")))\(viewModel.contextTurnCount > 0 ? " • Shared Context: \(viewModel.contextTurnCount) msgs" : "") • Local \(TokenUsageLedger.formatCount(viewModel.tokenUsage.local.totalTokens)) tok • Cloud \(TokenUsageLedger.formatCount(viewModel.tokenUsage.cloudTotal.totalTokens)) tok • Memory \(viewModel.memoryFiles.count) .md\(voice.spokenResponsesEnabled ? " • Speech On" : "")\(voice.microphoneEnabled ? " • Mic On" : "")")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if viewModel.messages.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "cpu")
                                .font(.system(size: 36))
                                .foregroundStyle(.secondary)
                            Text(ChatAssist.greeting())
                                .font(.headline)
                            Text("Ask anything, or ask it to inspect files or run scripts (with your approval).")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                    } else {
                        ForEach(viewModel.messages) { msg in
                            let isStreamingThis = viewModel.isGenerating && msg.id == viewModel.messages.last?.id
                            let isSubRunning = viewModel.isSubchatGenerating && viewModel.runningSubchatParentID == msg.id
                            MessageBubble(
                                item: msg,
                                isStreaming: isStreamingThis,
                                isSubchatRunning: isSubRunning,
                                onSpeak: { text in
                                    voice.speakText(text)
                                },
                                onOpenSubchat: msg.role == .assistant && !msg.content.isEmpty ? {
                                    viewModel.openSubchat(for: msg.id)
                                    openWindow(
                                        id: "subchat-window",
                                        value: SubchatWindowRequest(
                                            windowID: viewModel.windowID,
                                            parentMessageID: msg.id
                                        )
                                    )
                                } : nil
                            )
                            .id(msg.id)
                        }
                    }
                }
                .padding(16)
            }
            .onChange(of: viewModel.messages.count) {
                if let last = viewModel.messages.last {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .onChange(of: viewModel.messages.last?.content) {
                if let last = viewModel.messages.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }

    private var inputBar: some View {
        VStack(spacing: 6) {
            if voice.isListening || voice.voiceStatus != nil {
                HStack(spacing: 8) {
                    if voice.isListening {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                        ProgressView(value: Double(voice.audioLevel))
                            .frame(width: 72)
                            .tint(.red)
                    } else {
                        Image(systemName: "waveform")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(voice.voiceStatus ?? "Listening…")
                        .font(.caption)
                        .foregroundStyle(voice.isListening ? .primary : .secondary)
                        .lineLimit(2)
                    Spacer()
                    if voice.isListening {
                        Button("Stop Mic") {
                            voice.stopListening()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    } else {
                        Button {
                            voice.voiceStatus = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 4)
            }

            if !viewModel.pendingAttachments.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(viewModel.pendingAttachments) { att in
                                HStack(spacing: 5) {
                                    Image(systemName: att.iconName)
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                    Text(att.summaryChip)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Button {
                                        viewModel.removeAttachment(id: att.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove \(att.filename)")
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color(nsColor: .controlBackgroundColor))
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule().stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                                )
                            }
                        }
                    }
                    if !viewModel.isUsingExternalAPI && viewModel.pendingAttachments.contains(where: \.isImage) {
                        Text("Tip: Images are analyzed visually on Gemini, ChatGPT, and Claude. Local GGUF models receive file metadata only.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 2)
            }

            if !viewModel.isMediaMode { AssistBar(viewModel: viewModel) }

            HStack(alignment: .bottom, spacing: 10) {
                Button {
                    viewModel.attachFilesPanel()
                } label: {
                    Image(systemName: "paperclip.circle")
                        .font(.system(size: 24))
                        .foregroundStyle(viewModel.pendingAttachments.isEmpty ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isLoadingModel)
                .help("Attach files (Text, Code, PDF, Images) (⌘U)")

                if voice.microphoneEnabled {
                    Button {
                        voice.toggleListening(existingDraft: viewModel.inputText)
                    } label: {
                        Image(systemName: voice.isListening ? "mic.circle.fill" : "mic.circle")
                            .font(.system(size: 24))
                            .foregroundStyle(voice.isListening ? Color.red : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isLoadingModel || viewModel.isGenerating)
                    .help(voice.isListening ? "Stop listening (⌘L)" : "Talk to Zigvee with your microphone (⌘L)")
                }

                TextField(
                    voice.isListening
                        ? "Listening… speak now"
                        : (viewModel.isMediaMode
                            ? "Describe an image to generate with \(viewModel.activeMediaModelDisplayName)…"
                            : "Message Zigvee…"),
                    text: $viewModel.inputText,
                    axis: .vertical
                )
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(voice.isListening ? Color.red.opacity(0.6) : Color.secondary.opacity(0.25), lineWidth: 1)
                    )
                    .onSubmit {
                        viewModel.sendMessage()
                    }
                    .disabled(viewModel.isLoadingModel)

                if voice.isSpeaking {
                    Button {
                        voice.stopSpeaking()
                    } label: {
                        Image(systemName: "speaker.slash.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(Color.orange)
                    }
                    .buttonStyle(.plain)
                    .help("Stop spoken response")
                }

                if viewModel.isGenerating {
                    Button(role: .destructive) {
                        viewModel.stopGenerating()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 24))
                    }
                    .buttonStyle(.plain)
                    .help("Stop generating (⌘.)")
                } else {
                    Button {
                        viewModel.sendMessage()
                    } label: {
                        Image(systemName: viewModel.isMediaMode ? "wand.and.stars.inverse" : "arrow.up.circle.fill")
                            .font(.system(size: viewModel.isMediaMode ? 20 : 24))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
                    .disabled(!canSend)
                    .help(viewModel.isMediaMode ? "Generate Image" : "Send message")
                }
            }
        }
        .padding(12)
        .background(.bar)
    }

    private var canSend: Bool {
        (!viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !viewModel.pendingAttachments.isEmpty)
            && !viewModel.isLoadingModel
            && !viewModel.isGenerating
    }
}

private struct ImageCreationProgressView: View {
    let label: String
    let startedAt: Date
    let estimatedSeconds: Double

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(startedAt))
            let fraction = min(0.95, elapsed / max(1.0, estimatedSeconds))
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                    Image(systemName: "wand.and.stars")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    Text(label)
                        .font(.callout.weight(.medium))
                }
                ProgressView(value: fraction, total: 1.0)
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 320)
                Text(AIImageGenerator.formatETA(elapsed: elapsed, estimatedTotal: estimatedSeconds))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }
}

private struct InlineGeneratedImagesView: View {
    let paths: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(paths, id: \.self) { path in
                let imgURL = URL(fileURLWithPath: path)
                if let nsImg = MediaImageCache.shared.image(for: imgURL) {
                    VStack(alignment: .leading, spacing: 6) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: 360, maxHeight: 360)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                NSWorkspace.shared.open(imgURL)
                            }
                            .help("Double-click to open image in Preview")
                        HStack(spacing: 8) {
                            Button {
                                NSWorkspace.shared.open(imgURL)
                            } label: {
                                Label("Open", systemImage: "arrow.up.right.square")
                                    .font(.caption2)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.writeObjects([nsImg])
                            } label: {
                                Label("Copy Image", systemImage: "doc.on.doc")
                                    .font(.caption2)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)

                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([imgURL])
                            } label: {
                                Label("Show in Finder", systemImage: "folder")
                                    .font(.caption2)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }
            }
        }
    }
}

/// A reply with its Markdown formatting. Everything between code blocks is one `Text`, so it can be selected in one go.
/// Equatable so that streaming one reply does not lay out all the others again.
private struct MarkdownReply: View, Equatable {
    let content: String
    var size: CGFloat = NSFont.preferredFont(forTextStyle: .body).pointSize

    private enum Part {
        case text(AttributedString)
        case code(language: String, text: String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .text(let text):
                    Text(text)
                        .font(.system(size: size))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let language, let text):
                    VStack(alignment: .leading, spacing: 4) {
                        if !language.isEmpty {
                            Text(language)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(text)
                                .font(.system(size: size - 1, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: true, vertical: true)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private var parts: [Part] {
        var out: [Part] = []
        var text = AttributedString()
        var previousWasItem = false
        func flush() {
            if !text.characters.isEmpty { out.append(.text(text)) }
            text = AttributedString()
        }
        for block in ChatMarkdown.blocks(content) {
            var piece: AttributedString
            var isItem = false
            switch block {
            case .code(let language, let code):
                flush()
                out.append(.code(language: language, text: code))
                previousWasItem = false
                continue
            case .paragraph(let words):
                piece = ChatMarkdown.inline(words)
            case .heading(let level, let words):
                piece = ChatMarkdown.inline(words)
                piece.font = .system(size: size + CGFloat(max(0, 4 - level) * 2), weight: .bold)
            case .item(let indent, let marker, let words):
                piece = AttributedString(String(repeating: "    ", count: indent) + marker + " ") + ChatMarkdown.inline(words)
                isItem = true
            case .quote(let words):
                piece = ChatMarkdown.inline(words)
                piece.foregroundColor = .secondary
            case .rule:
                piece = AttributedString("────────")
                piece.foregroundColor = .secondary
            }
            if !text.characters.isEmpty { text += AttributedString(isItem && previousWasItem ? "\n" : "\n\n") }
            text += piece
            previousWasItem = isItem
        }
        flush()
        return out
    }
}

private struct MessageBubble: View {
    let item: ChatMessageItem
    var isStreaming: Bool = false
    var isSubchatRunning: Bool = false
    var onSpeak: ((String) -> Void)? = nil
    var onOpenSubchat: (() -> Void)? = nil
    @State private var showThinking = false

    var body: some View {
        HStack {
            if item.role == .user { Spacer(minLength: 80) }

            VStack(alignment: .leading, spacing: 6) {
                switch item.role {
                case .user:
                    VStack(alignment: .leading, spacing: 6) {
                        if !item.attachmentLabels.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(item.attachmentLabels, id: \.self) { label in
                                    Label(label, systemImage: "paperclip")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.22))
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        Text(item.content)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.18))
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                case .assistant:
                    VStack(alignment: .leading, spacing: 6) {
                        if let label = item.modelLabel, !label.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: label.hasPrefix("MCP ") ? "server.rack" : (label.contains(":") ? "cloud" : "cpu"))
                                    .font(.caption2)
                                Text(label)
                                    .font(.caption2.weight(.medium))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.10))
                            .clipShape(Capsule())
                        }
                        if !item.thinking.isEmpty {
                            DisclosureGroup("Thinking", isExpanded: $showThinking) {
                                Text(item.thinking)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 4)
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        }

                        if item.content.isEmpty && item.thinking.isEmpty && item.generatedImagePaths.isEmpty {
                            if isStreaming, let startedAt = item.imageGenStartedAt {
                                ImageCreationProgressView(
                                    label: item.imageGenProgressLabel ?? "Creating image…",
                                    startedAt: startedAt,
                                    estimatedSeconds: item.imageGenEstimatedSeconds ?? 30.0
                                )
                            } else if isStreaming {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("(empty response)")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        } else {
                            if !item.generatedImagePaths.isEmpty {
                                InlineGeneratedImagesView(paths: item.generatedImagePaths)
                            }
                            if !item.content.isEmpty {
                                MarkdownReply(content: item.content)
                                    .equatable()
                            }
                        }

                        if !item.sources.isEmpty { SourcesView(sources: item.sources) }

                        if !item.stats.isEmpty || onOpenSubchat != nil {
                            HStack(spacing: 8) {
                                if !item.stats.isEmpty {
                                    Text(item.stats)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                                if let onOpenSubchat, !item.content.isEmpty {
                                    let subCount = item.subMessages.filter { $0.role == .user || ($0.role == .assistant && !$0.content.isEmpty) }.count
                                    Button(action: onOpenSubchat) {
                                        HStack(spacing: 3) {
                                            if isSubchatRunning {
                                                ProgressView()
                                                    .controlSize(.mini)
                                                    .scaleEffect(0.7)
                                            } else {
                                                Image(systemName: "bubble.left.and.bubble.right")
                                                    .font(.caption2)
                                            }
                                            Text(isSubchatRunning ? "Sub-chat running…" : (subCount > 0 ? "\(subCount) sub-chat" : "Sub-chat"))
                                                .font(.caption2.weight(.medium))
                                        }
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            isSubchatRunning
                                                ? Color.orange.opacity(0.22)
                                                : (subCount > 0 ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.10))
                                        )
                                        .foregroundStyle(isSubchatRunning ? Color.orange : (subCount > 0 ? Color.accentColor : .secondary))
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .help("Double-click response or click to open a resizable Sub-Conversation window")
                                }
                                if let onSpeak, !item.content.isEmpty {
                                    Button {
                                        onSpeak(item.content)
                                    } label: {
                                        Image(systemName: "speaker.wave.2")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .help("Read reply aloud")
                                }
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(item.content, forType: .string)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.caption2)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .help("Copy reply")
                            }
                        }
                    }
                    .padding(12)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(
                                item.subMessages.isEmpty ? Color.secondary.opacity(0.15) : Color.accentColor.opacity(0.35),
                                lineWidth: 1
                            )
                    )
                    .simultaneousGesture(
                        TapGesture(count: 2).onEnded {
                            if item.generatedImagePaths.isEmpty {
                                onOpenSubchat?()
                            }
                        }
                    )

                case .tool:
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: item.toolName == "generate_image" ? "wand.and.stars" : "terminal")
                                .font(.caption)
                                .foregroundStyle(item.toolName == "generate_image" ? Color.accentColor : .secondary)
                            Text("\(item.toolName ?? "tool"): \(item.content)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if !item.generatedImagePaths.isEmpty {
                            InlineGeneratedImagesView(paths: item.generatedImagePaths)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                case .error:
                    Label(item.content, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .padding(10)
                        .background(Color.red.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }

            if item.role != .user { Spacer(minLength: 40) }
        }
    }
}

private struct ToolApprovalBanner: View {
    let approval: PendingToolApproval
    let onAllow: () -> Void
    let onAlwaysAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.title3)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Approve Tool Execution")
                        .font(.subheadline.weight(.semibold))
                    Text("Zigvee wants to run `\(approval.name)` on your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 8) {
                    Button("Deny", role: .cancel, action: onDeny)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Always Allow", action: onAlwaysAllow)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Allow Once", action: onAllow)
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                }
            }

            ScrollView {
                Text(approval.preview)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 44, maxHeight: 130)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.orange.opacity(0.35), lineWidth: 1)
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.08))
    }
}

struct MemoryManagerSheet: View {
    @ObservedObject var viewModel: ChatViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTopic: String = "memory"
    @State private var editorText: String = ""
    @State private var newTopicName: String = ""
    @State private var quickNoteText: String = ""
    @State private var feedbackMessage: String = ""

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Markdown Memory (.md)")
                        .font(.title3.weight(.semibold))
                    Text(viewModel.memoryStore.directory.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button {
                    viewModel.openMemoryFolderInFinder()
                } label: {
                    Label("Open in Finder", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)

            Divider()

            HSplitView {
                // Left sidebar: .md memory files + create new topic
                VStack(spacing: 8) {
                    List(selection: $selectedTopic) {
                        if viewModel.memoryFiles.isEmpty {
                            Text("MEMORY.md (new)")
                                .foregroundStyle(.secondary)
                                .tag("memory")
                        } else {
                            ForEach(viewModel.memoryFiles) { file in
                                HStack {
                                    Image(systemName: file.name == MemoryStore.defaultMainFileName ? "star.fill" : "doc.text")
                                        .foregroundStyle(file.name == MemoryStore.defaultMainFileName ? .yellow : .secondary)
                                        .font(.caption)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(file.name)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                        Text("\(file.bytes) bytes")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .tag(file.topic)
                            }
                        }
                    }

                    Divider()

                    VStack(spacing: 6) {
                        TextField("New topic (e.g. projects)", text: $newTopicName)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button {
                            createNewTopic()
                        } label: {
                            Label("New .md File", systemImage: "plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(newTopicName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .frame(minWidth: 190, maxWidth: 230)

                // Right pane: quick bullet append + full Markdown editor
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField("Quick note to append to \(activeFilename)…", text: $quickNoteText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { appendQuickNote() }
                        Button("Remember") { appendQuickNote() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(quickNoteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    TextEditor(text: $editorText)
                        .font(.system(.body, design: .monospaced))
                        .padding(6)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                        )

                    HStack {
                        Toggle("Auto-approve AI memory saves", isOn: $viewModel.autoApproveMemory)
                            .toggleStyle(.checkbox)
                            .font(.caption)

                        Spacer()

                        if !feedbackMessage.isEmpty {
                            Text(feedbackMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if viewModel.memoryFiles.contains(where: { $0.topic == selectedTopic }) {
                            Button(role: .destructive) {
                                deleteSelectedFile()
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Delete \(activeFilename)")
                        }

                        Button("Save .md") {
                            saveEditorText()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(14)
            }
        }
        .frame(width: 720, height: 480)
        .onAppear {
            viewModel.refreshMemoryFiles()
            if let first = viewModel.memoryFiles.first {
                selectedTopic = first.topic
            } else {
                selectedTopic = "memory"
            }
            loadSelectedTopic()
        }
        .onChange(of: selectedTopic) {
            loadSelectedTopic()
        }
    }

    private var activeFilename: String {
        (try? viewModel.memoryStore.resolveFileURL(topic: selectedTopic).lastPathComponent) ?? "MEMORY.md"
    }

    private func loadSelectedTopic() {
        feedbackMessage = ""
        if let text = try? viewModel.memoryStore.read(topic: selectedTopic) {
            editorText = text
        } else {
            let title = selectedTopic == "memory" ? "Zigvee Memory" : selectedTopic.capitalized
            editorText = "# \(title)\n\n"
        }
    }

    private func appendQuickNote() {
        let note = quickNoteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        do {
            try viewModel.addMemoryNote(topic: selectedTopic, entry: note)
            quickNoteText = ""
            loadSelectedTopic()
            feedbackMessage = "Appended to \(activeFilename)"
        } catch {
            feedbackMessage = error.localizedDescription
        }
    }

    private func saveEditorText() {
        do {
            try viewModel.saveMemoryFile(topic: selectedTopic, content: editorText)
            feedbackMessage = "Saved \(activeFilename)"
        } catch {
            feedbackMessage = error.localizedDescription
        }
    }

    private func createNewTopic() {
        let raw = newTopicName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        do {
            let url = try viewModel.memoryStore.resolveFileURL(topic: raw)
            let topic = url.lastPathComponent == MemoryStore.defaultMainFileName
                ? "memory"
                : url.deletingPathExtension().lastPathComponent
            let title = topic == "memory" ? "Zigvee Memory" : topic.replacingOccurrences(of: "-", with: " ").capitalized
            try viewModel.saveMemoryFile(topic: topic, content: "# \(title)\n\n")
            newTopicName = ""
            selectedTopic = topic
            loadSelectedTopic()
            feedbackMessage = "Created \(url.lastPathComponent)"
        } catch {
            feedbackMessage = error.localizedDescription
        }
    }

    private func deleteSelectedFile() {
        do {
            let removedName = activeFilename
            try viewModel.deleteMemoryFile(topic: selectedTopic)
            selectedTopic = viewModel.memoryFiles.first?.topic ?? "memory"
            loadSelectedTopic()
            feedbackMessage = "Deleted \(removedName)"
        } catch {
            feedbackMessage = error.localizedDescription
        }
    }
}

struct SettingsSheetView: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var downloader: ModelDownloadManager
    @ObservedObject var voice: VoiceController
    @ObservedObject var externalAPIs: ExternalAPISettingsStore
    @ObservedObject var mcpStore: MCPSettingsStore
    @Environment(\.dismiss) private var dismiss

    @State private var customURLText: String = ""
    @State private var statusMessage: String = ""
    @State private var apiStatusMessage: String = ""
    @State private var newMCPName: String = ""
    @State private var newMCPURL: String = ""
    @State private var newMCPModel: String = ""
    @State private var newMCPKey: String = ""
    @State private var mcpStatusMessage: String = ""

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Zigvee Settings & Models")
                        .font(.title3.weight(.semibold))
                    Text("Download Apple Silicon–ready .gguf models and customize chat behavior.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    viewModel.openModelsFolderInFinder()
                } label: {
                    Label("Models Folder", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 1. General Settings
                    GroupBox("Appearance, Chat & Memory Settings") {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Text("Appearance")
                                    .font(.subheadline)
                                    .frame(width: 96, alignment: .leading)
                                Picker("Appearance", selection: $viewModel.appearance) {
                                    ForEach(AppAppearance.allCases) { mode in
                                        Label(mode.label, systemImage: mode.icon).tag(mode)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                            }

                            HStack(spacing: 10) {
                                Text("Temperature")
                                    .font(.subheadline)
                                    .frame(width: 96, alignment: .leading)
                                Slider(value: $viewModel.temperature, in: 0.0...2.0, step: 0.05)
                                Text(String(format: "%.2f", viewModel.temperature))
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 38, alignment: .trailing)
                            }

                            Toggle("Enable Thinking / Reasoning Mode (Qwen3.5)", isOn: $viewModel.enableThinking)
                            Toggle("Enable Local Tool-Calling", isOn: $viewModel.enableTools)
                            Toggle("Auto-approve AI Markdown (.md) Memory Saves", isOn: $viewModel.autoApproveMemory)
                        }
                        .padding(6)
                    }

                    // 1b. Storage & Save Locations
                    GroupBox("Storage & Save Locations") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Choose where Zigvee saves downloaded models, generated images, Markdown memory files, chat history, and default tool work.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            // Trigger SwiftUI refresh whenever any storage folder changes
                            let _ = viewModel.storageRevision

                            ForEach(StorageLocationKind.allCases) { kind in
                                let currentURL = viewModel.storageDirectory(for: kind)
                                let customized = StorageLocations.isCustomized(kind)
                                HStack(spacing: 8) {
                                    Image(systemName: kind.systemImage)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(kind.title)
                                            .font(.subheadline.weight(.medium))
                                        Text(StorageLocations.displayPath(for: currentURL))
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .textSelection(.enabled)
                                    }
                                    Spacer()
                                    Button("Choose…") {
                                        viewModel.chooseStorageLocation(for: kind)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button {
                                        viewModel.openStorageLocationInFinder(for: kind)
                                    } label: {
                                        Image(systemName: "folder")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .help("Reveal in Finder")

                                    if customized {
                                        Button {
                                            viewModel.resetStorageLocation(for: kind)
                                        } label: {
                                            Image(systemName: "arrow.counterclockwise")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .help("Reset to default (\(kind.defaultPathString))")
                                    }
                                }
                                .padding(.vertical, 2)
                            }

                            Divider()

                            // Active Working Folder for Local Tools (run_command / list_dir)
                            HStack(spacing: 8) {
                                Image(systemName: "folder.badge.gearshape")
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Working Folder (Local Tools)")
                                        .font(.subheadline.weight(.medium))
                                    Text(StorageLocations.displayPath(for: viewModel.workingDirectory))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button("Choose…") {
                                    viewModel.chooseWorkingDirectoryPanel()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button {
                                    viewModel.openWorkingDirectoryInFinder()
                                } label: {
                                    Image(systemName: "folder")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("Open Working Folder in Finder")
                            }
                            .padding(.vertical, 2)

                            HStack {
                                Spacer()
                                Button("Reset All Locations to Defaults") {
                                    viewModel.resetAllStorageLocations()
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                                .disabled(!StorageLocationKind.allCases.contains(where: { StorageLocations.isCustomized($0) }))
                            }
                        }
                        .padding(6)
                    }

                    // 2. Voice & Audio (Spoken Responses + Microphone)
                    GroupBox("Voice & Audio (Spoken Responses & Microphone)") {
                        VStack(alignment: .leading, spacing: 10) {
                            Toggle("Spoken Responses (Read AI replies aloud)", isOn: $voice.spokenResponsesEnabled)

                            HStack(spacing: 10) {
                                Text("Voice")
                                    .font(.subheadline)
                                    .frame(width: 96, alignment: .leading)
                                Picker("Voice", selection: $voice.selectedVoiceIdentifier) {
                                    ForEach(voice.availableVoices) { option in
                                        Text(option.displayName).tag(option.id)
                                    }
                                }
                                .labelsHidden()
                                .disabled(!voice.spokenResponsesEnabled)

                                if voice.isSpeaking {
                                    Button("Stop") {
                                        voice.stopSpeaking()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                } else {
                                    Button("Test Voice") {
                                        voice.testVoice()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(!voice.spokenResponsesEnabled)
                                }
                            }

                            HStack(spacing: 10) {
                                Text("Speech Speed")
                                    .font(.subheadline)
                                    .frame(width: 96, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { Double(voice.speechRate) },
                                        set: { voice.speechRate = Float($0) }
                                    ),
                                    in: 0.35...0.65,
                                    step: 0.02
                                )
                                .disabled(!voice.spokenResponsesEnabled)
                                Text(String(format: "%.2fx", Double(voice.speechRate) / 0.5))
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 42, alignment: .trailing)
                            }

                            Divider().padding(.vertical, 2)

                            Toggle("Enable Microphone (Talk to AI with your voice)", isOn: $voice.microphoneEnabled)

                            Toggle("Prefer On-Device Speech Recognition (Private / Offline)", isOn: $voice.preferOnDeviceRecognition)
                                .disabled(!voice.microphoneEnabled)

                            Toggle("Auto-Send Message After Speaking Pause", isOn: $voice.autoSendVoice)
                                .disabled(!voice.microphoneEnabled)

                            if let status = voice.voiceStatus {
                                Label(status, systemImage: "info.circle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if voice.microphoneEnabled {
                                Text("Click the microphone icon in the chat bar (or press ⌘L) to speak. macOS will ask once for Microphone & Speech Recognition permission.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(6)
                    }

                    // 3. External APIs (Gemini, ChatGPT, Claude)
                    GroupBox("External APIs (Google Gemini, OpenAI ChatGPT, Anthropic Claude)") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Keys are saved privately on your Mac (0600 in ~/Documents/Zigvee/zigvee.db) and never uploaded to Git. Select any provider from the top Model dropdown to chat using its API.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            if !apiStatusMessage.isEmpty {
                                Label(apiStatusMessage, systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }

                            ExternalAPIProviderRow(
                                provider: .gemini,
                                apiKey: $externalAPIs.geminiKey,
                                modelName: $externalAPIs.geminiModel,
                                isActive: viewModel.activeSelection == .external(.gemini),
                                onSave: {
                                    externalAPIs.save()
                                    viewModel.refreshExternalAPIStatus()
                                    apiStatusMessage = "Saved Google Gemini API settings."
                                },
                                onUse: {
                                    externalAPIs.save()
                                    viewModel.selectModel(.external(.gemini))
                                    apiStatusMessage = "Switched to Google Gemini (\(externalAPIs.modelName(for: .gemini)))."
                                },
                                onClear: {
                                    externalAPIs.clearKey(for: .gemini)
                                    viewModel.refreshExternalAPIStatus()
                                    apiStatusMessage = "Cleared Google Gemini API key."
                                }
                            )

                            ExternalAPIProviderRow(
                                provider: .openai,
                                apiKey: $externalAPIs.openaiKey,
                                modelName: $externalAPIs.openaiModel,
                                isActive: viewModel.activeSelection == .external(.openai),
                                onSave: {
                                    externalAPIs.save()
                                    viewModel.refreshExternalAPIStatus()
                                    apiStatusMessage = "Saved OpenAI ChatGPT API settings."
                                },
                                onUse: {
                                    externalAPIs.save()
                                    viewModel.selectModel(.external(.openai))
                                    apiStatusMessage = "Switched to OpenAI ChatGPT (\(externalAPIs.modelName(for: .openai)))."
                                },
                                onClear: {
                                    externalAPIs.clearKey(for: .openai)
                                    viewModel.refreshExternalAPIStatus()
                                    apiStatusMessage = "Cleared OpenAI ChatGPT API key."
                                }
                            )

                            ExternalAPIProviderRow(
                                provider: .claude,
                                apiKey: $externalAPIs.claudeKey,
                                modelName: $externalAPIs.claudeModel,
                                isActive: viewModel.activeSelection == .external(.claude),
                                onSave: {
                                    externalAPIs.save()
                                    viewModel.refreshExternalAPIStatus()
                                    apiStatusMessage = "Saved Anthropic Claude API settings."
                                },
                                onUse: {
                                    externalAPIs.save()
                                    viewModel.selectModel(.external(.claude))
                                    apiStatusMessage = "Switched to Anthropic Claude (\(externalAPIs.modelName(for: .claude)))."
                                },
                                onClear: {
                                    externalAPIs.clearKey(for: .claude)
                                    viewModel.refreshExternalAPIStatus()
                                    apiStatusMessage = "Cleared Anthropic Claude API key."
                                }
                            )
                        }
                        .padding(6)
                    }

                    // 4. Built-in MCP Server (host your local GGUF model over MCP)
                    GroupBox("Built-in MCP Server (Host Local Model)") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Serve your currently loaded local GGUF model and Markdown memory tools over Streamable-HTTP MCP (JSON-RPC 2.0 + /v1/chat/completions) directly from Zigvee.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            HStack(spacing: 8) {
                                Picker("Bind", selection: $viewModel.mcpServerHost) {
                                    Text("LAN (0.0.0.0)").tag("0.0.0.0")
                                    Text("Local Only (127.0.0.1)").tag("127.0.0.1")
                                }
                                .frame(width: 195)
                                .disabled(viewModel.mcpServerRunning)

                                TextField("Port", text: $viewModel.mcpServerPortText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption.monospaced())
                                    .frame(width: 72)
                                    .disabled(viewModel.mcpServerRunning)

                                SecureField("Optional Bearer API Key", text: $viewModel.mcpServerAPIKey)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption.monospaced())
                                    .disabled(viewModel.mcpServerRunning)

                                if viewModel.mcpServerRunning {
                                    Button("Stop Server") {
                                        viewModel.stopBuiltInMCPServer()
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(.red)
                                    .controlSize(.small)
                                } else {
                                    Button("Start Server") {
                                        viewModel.startBuiltInMCPServer()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }

                            HStack(spacing: 8) {
                                Circle()
                                    .fill(viewModel.mcpServerRunning ? Color.green : Color.secondary.opacity(0.4))
                                    .frame(width: 8, height: 8)
                                Text(viewModel.mcpServerStatusMessage.isEmpty ? "Stopped" : viewModel.mcpServerStatusMessage)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(viewModel.mcpServerRunning ? .primary : .secondary)
                                Spacer()
                                if viewModel.mcpServerRunning {
                                    Button("Copy URL") {
                                        let host = viewModel.mcpServerHost == "0.0.0.0" ? "127.0.0.1" : viewModel.mcpServerHost
                                        let urlStr = "http://\(host):\(viewModel.mcpServerPortText)/mcp"
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(urlStr, forType: .string)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }
                        .padding(6)
                    }

                    // 5. External MCP Servers
                    GroupBox("External MCP Servers (Model Context Protocol)") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Connect to an external MCP server (for example http://localhost:8090/mcp or a LAN/remote MCP URL) to chat with the model it serves and inspect its MCP tools.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            if !mcpStatusMessage.isEmpty {
                                Label(mcpStatusMessage, systemImage: "info.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                            }

                            ForEach(mcpStore.servers) { srv in
                                let st = mcpStore.statuses[srv.id]
                                let isActive = viewModel.activeSelection == .mcp(srv.id)
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Image(systemName: "server.rack")
                                            .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(srv.name)
                                                    .font(.subheadline.weight(.semibold))
                                                if let st {
                                                    Text(st.isOnline ? "Online • \(st.discoveredTools.count) tools" : "Offline")
                                                        .font(.caption2.weight(.medium))
                                                        .foregroundStyle(st.isOnline ? .green : .red)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 1)
                                                        .background((st.isOnline ? Color.green : Color.red).opacity(0.15))
                                                        .clipShape(Capsule())
                                                }
                                                if isActive {
                                                    Text("Active")
                                                        .font(.caption2.weight(.semibold))
                                                        .foregroundStyle(.blue)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 1)
                                                        .background(Color.blue.opacity(0.15))
                                                        .clipShape(Capsule())
                                                }
                                            }
                                            Text("\(srv.url) • Model: \(srv.modelName.isEmpty ? "auto" : srv.modelName)")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                            if let err = st?.errorMessage {
                                                Text(err)
                                                    .font(.caption2)
                                                    .foregroundStyle(.red)
                                            }
                                        }
                                        Spacer()
                                        Button {
                                            Task {
                                                let res = await mcpStore.testConnection(for: srv.id)
                                                mcpStatusMessage = res.isOnline
                                                    ? "\(res.serverInfo): \(res.discoveredModels.joined(separator: ", ")) (\(res.discoveredTools.count) MCP tools)"
                                                    : "Connection failed: \(res.errorMessage ?? "Unknown error")"
                                            }
                                        } label: {
                                            if mcpStore.testingServerID == srv.id {
                                                ProgressView().controlSize(.mini)
                                            } else {
                                                Text("Test")
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)

                                        Button("Use") {
                                            viewModel.selectMCPModel(serverID: srv.id)
                                            mcpStatusMessage = "Switched to MCP server \(srv.name)."
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .disabled(isActive)

                                        Button(role: .destructive) {
                                            if isActive { viewModel.unloadLocalModel() }
                                            mcpStore.deleteServer(id: srv.id)
                                            mcpStatusMessage = "Removed \(srv.name)."
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                                .padding(10)
                                .background(Color(nsColor: .controlBackgroundColor))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }

                            Divider().padding(.vertical, 2)

                            VStack(alignment: .leading, spacing: 6) {
                                Text("Add External MCP Server")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    TextField("Name (e.g. MCP Server)", text: $newMCPName)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 170)
                                    TextField("http://host:8090/mcp", text: $newMCPURL)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption.monospaced())
                                }
                                HStack(spacing: 8) {
                                    TextField("Model (optional, e.g. qwen2.5:0.5b)", text: $newMCPModel)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption.monospaced())
                                    SecureField("Bearer API Key (optional)", text: $newMCPKey)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption.monospaced())
                                    Button("Add & Test") {
                                        let created = mcpStore.addServer(
                                            name: newMCPName,
                                            url: newMCPURL,
                                            apiKey: newMCPKey,
                                            modelName: newMCPModel
                                        )
                                        newMCPName = ""
                                        newMCPURL = ""
                                        newMCPModel = ""
                                        newMCPKey = ""
                                        Task {
                                            let res = await mcpStore.testConnection(for: created.id)
                                            mcpStatusMessage = res.isOnline
                                                ? "Connected to \(res.serverInfo)!"
                                                : "Added \(created.name) (offline: \(res.errorMessage ?? "check URL"))"
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(newMCPURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }
                        }
                        .padding(6)
                    }

                    // 5. Curated Model Catalog Downloader
                    GroupBox("Download GGUF Models (Saved to ~/Downloads/source/llm_modles)") {
                        VStack(alignment: .leading, spacing: 10) {
                            if let err = downloader.lastError {
                                Label(err, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            } else if !statusMessage.isEmpty {
                                Label(statusMessage, systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }

                            ForEach(DownloadableModel.catalog) { item in
                                ModelCatalogRow(
                                    item: item,
                                    isInstalled: downloader.isInstalled(filename: item.filename),
                                    isActive: viewModel.selectedModelURL?.lastPathComponent == item.filename,
                                    activeDownload: downloader.activeDownloads[item.filename],
                                    onDownload: {
                                        statusMessage = ""
                                        downloader.startDownload(model: item)
                                    },
                                    onCancel: {
                                        downloader.cancelDownload(filename: item.filename)
                                    },
                                    onUse: {
                                        let url = viewModel.modelsDir.appendingPathComponent(item.filename)
                                        viewModel.refreshModels()
                                        viewModel.selectModel(.local(url))
                                        statusMessage = "Switching to \(item.name)…"
                                    },
                                    onDelete: {
                                        do {
                                            if viewModel.selectedModelURL?.lastPathComponent == item.filename {
                                                viewModel.unloadLocalModel()
                                            }
                                            try downloader.deleteModel(filename: item.filename)
                                            statusMessage = "Deleted \(item.filename)"
                                        } catch {
                                            downloader.lastError = error.localizedDescription
                                        }
                                    }
                                )
                            }

                            Divider().padding(.vertical, 4)

                            VStack(alignment: .leading, spacing: 6) {
                                Text("Download Custom .gguf URL (Hugging Face direct link)")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    TextField("https://huggingface.co/.../model-Q4_K_M.gguf", text: $customURLText)
                                        .textFieldStyle(.roundedBorder)
                                    Button("Download") {
                                        statusMessage = ""
                                        downloader.startCustomDownload(urlString: customURLText)
                                        customURLText = ""
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(customURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }
                        }
                        .padding(6)
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 700, height: 640)
        .onDisappear {
            externalAPIs.save()
            viewModel.refreshExternalAPIStatus()
        }
        .onChange(of: downloader.lastCompletedFilename) {
            if let done = downloader.lastCompletedFilename {
                statusMessage = "Downloaded \(done) — ready to use!"
                viewModel.refreshModels()
            }
        }
    }
}

private struct ExternalAPIProviderRow: View {
    let provider: ExternalAPIProvider
    @Binding var apiKey: String
    @Binding var modelName: String
    let isActive: Bool
    let onSave: () -> Void
    let onUse: () -> Void
    let onClear: () -> Void
    @State private var revealKey = false

    private var hasKey: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(provider.displayName)
                    .font(.subheadline.weight(.semibold))
                Text(hasKey ? "Key Saved" : "No Key")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(hasKey ? .green : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background((hasKey ? Color.green : Color.secondary).opacity(0.15))
                    .clipShape(Capsule())
                if isActive {
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.blue.opacity(0.15))
                        .clipShape(Capsule())
                }
                Spacer()
                if hasKey && !isActive {
                    Button("Use \(provider.shortName)", action: onUse)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Text("API Key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)

                Group {
                    if revealKey {
                        TextField(provider.keyPlaceholder, text: $apiKey)
                    } else {
                        SecureField(provider.keyPlaceholder, text: $apiKey)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
                .onSubmit { onSave() }

                Button {
                    revealKey.toggle()
                } label: {
                    Image(systemName: revealKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(revealKey ? "Hide API key" : "Show API key")

                Button("Save", action: onSave)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                if hasKey {
                    Button(role: .destructive, action: onClear) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Clear \(provider.shortName) API key")
                }
            }

            HStack(spacing: 8) {
                Text("Model")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)

                TextField(provider.defaultModel, text: $modelName)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .onSubmit { onSave() }

                Menu("Presets") {
                    ForEach(provider.suggestedModels, id: \.self) { preset in
                        Button(preset) {
                            modelName = preset
                            onSave()
                        }
                    }
                }
                .controlSize(.small)
                .frame(width: 82)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct ModelCatalogRow: View {
    let item: DownloadableModel
    let isInstalled: Bool
    let isActive: Bool
    let activeDownload: ActiveModelDownload?
    let onDownload: () -> Void
    let onCancel: () -> Void
    let onUse: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.name)
                            .font(.subheadline.weight(.semibold))
                        Text(item.sizeLabel)
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.18))
                            .clipShape(Capsule())
                        if isActive {
                            Text("Active")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.15))
                                .clipShape(Capsule())
                        }
                    }
                    Text(item.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if activeDownload != nil {
                    Button("Cancel", role: .destructive, action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else if isInstalled {
                    HStack(spacing: 6) {
                        if !isActive {
                            Button("Use Model", action: onUse)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                        Button(role: .destructive, action: onDelete) {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isActive)
                        .help(isActive ? "Switch to another model before deleting" : "Delete \(item.filename)")
                    }
                } else {
                    Button(action: onDownload) {
                        Label("Download", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            if let dl = activeDownload {
                VStack(alignment: .leading, spacing: 3) {
                    ProgressView(value: dl.fraction)
                    Text(dl.progressLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Tools -> History Sheet (Saved Conversations & Tool Execution Log)

struct HistorySheetView: View {
    @ObservedObject var viewModel: ChatViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("History")
                        .font(.title3.weight(.semibold))
                    Text("Resume past conversations, export transcripts, or review tool calls. • Local \(TokenUsageLedger.formatCount(viewModel.tokenUsage.local.totalTokens)) tok • Cloud \(TokenUsageLedger.formatCount(viewModel.tokenUsage.cloudTotal.totalTokens)) tok")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                    viewModel.importConversationPanel()
                } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)

            Picker("History View", selection: $selectedTab) {
                Text("Conversations (\(viewModel.savedSessions.count))").tag(0)
                Text("Tool Calls (\(viewModel.toolHistory.count))").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider()

            if selectedTab == 0 {
                if viewModel.savedSessions.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No saved conversations yet")
                            .font(.headline)
                        Text("Chats are saved automatically after each reply, or use File → Import to load a .md / .json transcript.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(viewModel.savedSessions) { session in
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(session.title)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        Text("\(session.modelName) • \(session.messages.count) messages • \(session.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Resume") {
                                        viewModel.restoreSession(session)
                                        dismiss()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)

                                    Button {
                                        viewModel.exportConversationPanel(
                                            messagesToExport: session.messages,
                                            defaultTitle: session.title
                                        )
                                    } label: {
                                        Image(systemName: "square.and.arrow.up")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .help("Export session")

                                    Button(role: .destructive) {
                                        viewModel.deleteSavedSession(id: session.id)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .help("Delete session")
                                }
                                .padding(10)
                                .background(Color(nsColor: .controlBackgroundColor))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                        .padding(14)
                    }
                }
            } else {
                if viewModel.toolHistory.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "wrench.and.screwdriver")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No tool calls recorded yet")
                            .font(.headline)
                        Text("Every shell command, file read/write, and Markdown memory update will be logged here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(viewModel.toolHistory) { rec in
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(rec.toolName)
                                                .font(.caption.monospaced().weight(.semibold))
                                            Text(rec.status)
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(statusColor(rec.status))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(statusColor(rec.status).opacity(0.15))
                                                .clipShape(Capsule())
                                            Spacer()
                                            Text(rec.timestamp.formatted(date: .abbreviated, time: .shortened))
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                        Text(rec.summary)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                        if !rec.preview.isEmpty && rec.preview != "{}" {
                                            Text(rec.preview)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                                .textSelection(.enabled)
                                        }
                                    }
                                    .padding(10)
                                    .background(Color(nsColor: .controlBackgroundColor))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            .padding(14)
                        }
                        Divider()
                        HStack {
                            Spacer()
                            Button("Clear Tool Log", role: .destructive) {
                                viewModel.clearToolHistory()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(10)
                    }
                }
            }
        }
        .frame(width: 660, height: 500)
        .onAppear {
            viewModel.refreshHistory()
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "Allowed": return .green
        case "Auto-approved": return .blue
        case "Denied": return .orange
        default: return .secondary
        }
    }
}

// MARK: - Help -> Zigvee Help Sheet

struct HelpSheetView: View {
    @ObservedObject var viewModel: ChatViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 10) {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Zigvee Help & Guide")
                            .font(.title3.weight(.semibold))
                        Text("Native Apple Silicon Metal AI • v\(AppMetadata.version) by \(AppMetadata.developerName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GroupBox("Top Toolbar Controls") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("• Sidebar Toggle (⌘\\): Show or hide the left Conversations, Folders & Tags panel.")
                            Text("• Model / Image Model Selector: In Chat Mode, switch between Local Apple Silicon Metal (.gguf) models, Cloud APIs (Google Gemini, OpenAI ChatGPT, Anthropic Claude), External MCP Servers, and Antigravity CLI (agy). In Media Mode, switches automatically to Image Models (Nano Banana 3/2/Pro, Local Metal Diffusion, and Remote MCP Servers).")
                            Text("• Media Generation Icon (next to Model Selector): Toggles between Chat Mode and Media Generation Mode — automatically swaps both the Model dropdown and right-side Controls panel to Image Generation.")
                            Text("• Open GGUF (⌘O): Open any local .gguf model file directly from Finder.")
                            Text("• Thinking Toggle (brain icon): Enable or disable step-by-step reasoning traces (<think> blocks) on reasoning-capable models.")
                            Text("• Tools Toggle (wrench icon): Enable or disable confirmation-gated local agent tools (run_command, read_file, write_file, list_dir, generate_image, and memory tools).")
                            Text("• Light / Dark Mode Toggle (⇧⌘D): Cycle between Light and Dark appearance (or pick System in View / Settings).")
                            Text("• New Chat (⌘K): Saves the current thread and starts a new conversation in the currently selected folder.")
                            Text("• Memory (⌘M), Settings (⌘,), and Right Controls Toggle (⌥⌘\\): Quick access to Markdown memory files, Settings & Storage Locations, and the collapsible right inspector.")
                        }
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }

                    GroupBox("Left Sidebar Controls — Nested Folders, Colors & Tags (⌘\\)") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("• Nested Collapsible Folders: Conversations appear visually nested under their color-coded parent folders with a disclosure chevron to expand/collapse and a + button on each folder header to start a chat inside it.")
                            Text("• Folder Tab Strip & Colors: Click All, Unfiled, or any folder tab to filter. Double-click or right-click any custom folder tab (or click the palette button) to rename it, pick an icon, or choose from 10 color presets or any custom macOS color. Drag any chat onto a folder tab or header to move it.")
                            Text("• Search & Sort Bar: Search conversation titles, message text, model names, or #tags, and sort by Newest, Oldest, Title A–Z/Z–A, or Message Count.")
                            Text("• + Tag Button & #tag Strip: Click the little + Tag button in the sidebar or top status bar (or right-click any conversation → Edit Tags… / Quick Tag) to tag threads. Click any #tag chip to group and view all conversations sharing that tag.")
                        }
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }

                    GroupBox("Chat Window, Sub-Conversations & Composer Controls") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("• Top Status Bar: Shows active model status, current chat #tag chips + little + Tag button, Speaking stop pill, and live Local vs. Cloud token usage + Memory file count.")
                            Text("• Inline Generated Images & Live ETA: Images generated in Media Mode or via the generate_image tool appear right inside the chat bubble with a live \"Creating image…\" progress bar and time estimate. Double-click any image to open in Preview, or use Open / Copy Image / Show in Finder.")
                            Text("• Native Sub-Conversation Windows: Double-click any assistant reply (or click its Sub-chat pill) to open a resizable, minimizable, maximizable macOS window scoped to that response with full main-chat context. Closing it returns to the main chat while keeping any running sub-chat task active in the background.")
                            Text("• Composer Bar: Paperclip (⌘U) or drag-and-drop attaches Text, Code, PDFs (via PDFKit), and Vision Images; Microphone (⌘L) streams on-device voice dictation; Send / Generate button submits your prompt; red Stop button (⌘.) cancels generation immediately.")
                            Text("• Inline Tool Approval Banner: Shell commands (run_command) and file writes (write_file) pause with Allow, Always Allow, and Deny buttons before executing.")
                        }
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }

                    GroupBox("Right Panel — Adaptive Model & Media Controls (⌥⌘\\)") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("• Chat Mode — Active Model Card: Adapts to your active backend — switch Cloud models or custom IDs (Gemini, ChatGPT, Claude), inspect/refresh External MCP Servers and remote MCP tools, or configure Antigravity CLI (agy) Model, Effort (Low–XHigh), Agent Mode (Auto / Accept Edits / Plan), and Conversation ID resume.")
                            Text("• Working Folder Card: Choose the active Working Directory used as default cwd for run_command, list_dir, and agy CLI (remembered across launches).")
                            Text("• Token Usage Tracker: Tracks exact All-Time and This-Session prompt/output tokens separately for Local Metal vs. Cloud / MCP / agy providers.")
                            Text("• Sampling & Context Parameters: Tune Temperature, Top-P, Top-K (local), Max Output Tokens, Context Window (Auto / 2048 / 4096 / 8192), System Prompt override, Thinking, Tools, and Voice quick toggles.")
                            Text("• Media Mode Controls: When Media Mode is active, the right panel switches to Image Backend/Model, Aspect Ratio (1:1, 16:9, 9:16, 4:3, 3:2), Resolution (256/384/512px for MCP), Sampling Steps slider, Negative Prompt, and Media Manager shortcut.")
                        }
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }

                    GroupBox("Multi-Window, Storage Locations, Studio Windows & Settings (⌘,)") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("• Simultaneous Multi-Window (File → New Window / ⌘N): Open multiple independent windows to chat with different models or generate images in parallel without interrupting another window. Windows sharing the same local .gguf safely share one Metal engine.")
                            Text("• Storage & Save Locations (Settings ⌘,): Choose custom folders (with Reveal in Finder & Reset) for LLM Models, Image Models, Generated Media, Markdown Memory, Chat & Tool History, and Working Folder.")
                            Text("• Dedicated Creative Studios: Open Tools → Media → Picture Studio… (⇧⌘I) to generate, browse, search, and full-screen inspect AI images; open Tools → Media → Video Studio… (⇧⌘V) to render H.264/Metal storyboards & image-to-video clips (combining Picture Studio frames & Music Studio soundtracks) or generate via Google Veo, OpenAI Sora & MCP; open Tools → Media → Music Studio… (⇧⌘M) to compose vocal & instrumental tracks locally in 100% Swift Metal (ACE-Step Turbo/Base/SFT, Stable Audio Open Small, MusicGen Small, DiffRhythm) or via Google Lyria & MCP; open Tools → LLM → Train… (⇧⌘T) to train and export your own .gguf natively in Swift.")
                            Text("• Voice & Audio (Settings ⌘,): Enable/disable Spoken Responses (macOS TTS voice & speed) and Microphone Voice Input (on-device Apple Silicon speech recognition + optional Auto-Send).")
                            Text("• Built-in 100% Swift MCP Server (Settings ⌘, or `local-ai --serve-mcp`): Serve local chat (/v1/chat/completions), MCP JSON-RPC (/mcp), and remote image generation (/v1/images/generations) on macOS or Linux/ARM64.")
                            Text("• Import / Export & History: File → Import (⌘I) / Export (⌘E) .md or .json transcripts; Tools → History (⌘Y) to audit past chats & tool calls; Tools → Memory Files (⌘M) to edit .md memory files.")
                        }
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }

                    GroupBox("Keyboard Shortcuts") {
                        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                            ShortcutRow(keys: "⌘ N", desc: "Open New Independent Zigvee Window (File → New Window)")
                            ShortcutRow(keys: "⇧ ⌘ I", desc: "Open Picture Studio (Tools → Media → Picture Studio)")
                            ShortcutRow(keys: "⇧ ⌘ V", desc: "Open Video Studio (Tools → Media → Video Studio)")
                            ShortcutRow(keys: "⇧ ⌘ M", desc: "Open Music Studio (Tools → Media → Music Studio)")
                            ShortcutRow(keys: "⇧ ⌘ T", desc: "Open Swift .gguf Trainer Window (Tools → LLM → Train)")
                            ShortcutRow(keys: "⌘ \\", desc: "Show / Hide Conversations & Folders Sidebar")
                            ShortcutRow(keys: "⌥ ⌘ \\", desc: "Show / Hide Right Model Controls Panel")
                            ShortcutRow(keys: "⌘ U", desc: "Attach Files (Text, Code, PDF, Images)")
                            ShortcutRow(keys: "⇧ ⌘ N", desc: "Create New Conversation Folder")
                            ShortcutRow(keys: "⇧ ⌘ D", desc: "Toggle Light / Dark Mode")
                            ShortcutRow(keys: "⌘ ,", desc: "Open Settings, Voice & Model Downloads")
                            ShortcutRow(keys: "⌘ L", desc: "Start / Stop Microphone Voice Input")
                            ShortcutRow(keys: "⌘ M", desc: "Open Markdown (.md) Memory Manager")
                            ShortcutRow(keys: "⌘ Y", desc: "Open Conversation & Tool History")
                            ShortcutRow(keys: "⌘ I", desc: "Import Conversation (.md / .json)")
                            ShortcutRow(keys: "⌘ E", desc: "Export Conversation (.md / .json)")
                            ShortcutRow(keys: "⌘ O", desc: "Open Local .gguf Model File")
                            ShortcutRow(keys: "⌘ K", desc: "Start New Conversation (saves current to History)")
                            ShortcutRow(keys: "⌘ .", desc: "Stop Generating Current Reply")
                            ShortcutRow(keys: "⌘ ?", desc: "Show Zigvee Help")
                        }
                        .padding(6)
                    }
                }
                .padding(16)
            }

            Divider()

            HStack {
                Button {
                    if let url = URL(string: "https://github.com/m4573rn3rd-sketch/zigvee/wiki") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Label("Open GitHub Wiki", systemImage: "safari")
                }

                Button {
                    viewModel.openMemoryFolderInFinder()
                } label: {
                    Label("Open Memory Folder", systemImage: "folder")
                }

                Spacer()

                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 640, height: 560)
    }
}

private struct ShortcutRow: View {
    let keys: String
    let desc: String

    var body: some View {
        GridRow {
            Text(keys)
                .font(.caption.monospaced().weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.18))
                .clipShape(RoundedRectangle(cornerRadius: 5))
            Text(desc)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Left Sidebar Panel (Conversation Folders, Tabs, Search & Sorting)

struct ConversationSidebarView: View {
    @ObservedObject var viewModel: ChatViewModel

    @State private var editingFolder: ConversationFolder? = nil
    @State private var renamingSession: SavedChatSession? = nil
    @State private var taggingSessionID: UUID? = nil
    @State private var collapsedFolderIDs: Set<UUID> = []
    @State private var isUnfiledCollapsed: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // 1. Sidebar Header
            HStack(spacing: 6) {
                Text("Conversations")
                    .font(.headline)
                Spacer()
                Button {
                    viewModel.showNewFolderSheet = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .buttonStyle(.borderless)
                .help("New Folder (⇧⌘N)")

                Button {
                    viewModel.clearConversation()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .help("New Chat in Current Tab (⌘K)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            // 2. Folder Tabs Strip (scrollable pills with drag-and-drop)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    FolderTabPill(
                        title: "All",
                        icon: "tray.2",
                        count: viewModel.sessionCount(for: .all),
                        isSelected: viewModel.selectedFolderFilter == .all,
                        acceptsDrop: false,
                        onSelect: { viewModel.selectedFolderFilter = .all },
                        onDropSessionID: { _ in }
                    )

                    FolderTabPill(
                        title: "Unfiled",
                        icon: "tray",
                        count: viewModel.sessionCount(for: .unfiled),
                        isSelected: viewModel.selectedFolderFilter == .unfiled,
                        acceptsDrop: true,
                        onSelect: { viewModel.selectedFolderFilter = .unfiled },
                        onDropSessionID: { id in viewModel.moveSession(id: id, toFolder: nil) }
                    )

                    if viewModel.sessionCount(for: .archived) > 0 || viewModel.selectedFolderFilter == .archived {
                        FolderTabPill(
                            title: "Archived",
                            icon: "archivebox",
                            count: viewModel.sessionCount(for: .archived),
                            isSelected: viewModel.selectedFolderFilter == .archived,
                            acceptsDrop: false,
                            onSelect: { viewModel.selectedFolderFilter = .archived },
                            onDropSessionID: { _ in }
                        )
                    }

                    ForEach(viewModel.folders) { folder in
                        FolderTabPill(
                            title: folder.name,
                            icon: folder.icon,
                            count: viewModel.sessionCount(for: .folder(folder.id)),
                            tintColor: folderTintColor(from: folder.colorHex),
                            isSelected: viewModel.selectedFolderFilter == .folder(folder.id),
                            acceptsDrop: true,
                            onSelect: { viewModel.selectedFolderFilter = .folder(folder.id) },
                            onDoubleClick: { editingFolder = folder },
                            onDropSessionID: { id in viewModel.moveSession(id: id, toFolder: folder.id) }
                        )
                        .help("Click to filter • Double-click or right-click to rename & set tab color")
                        .contextMenu {
                            Button {
                                viewModel.clearConversation(inFolder: folder.id)
                            } label: {
                                Label("New Chat in \"\(folder.name)\"", systemImage: "square.and.pencil")
                            }
                            Button {
                                editingFolder = folder
                            } label: {
                                Label("Rename & Edit Tab…", systemImage: "pencil")
                            }
                            Menu {
                                Button {
                                    viewModel.setFolderColor(id: folder.id, colorHex: nil)
                                } label: {
                                    HStack {
                                        Text("Default Accent")
                                        if folder.colorHex == nil {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                                Divider()
                                ForEach(FolderTabColorPreset.presets) { preset in
                                    Button {
                                        viewModel.setFolderColor(id: folder.id, colorHex: preset.hex)
                                    } label: {
                                        HStack {
                                            Text(preset.name)
                                            if folder.colorHex?.uppercased() == preset.hex.uppercased() {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                                Divider()
                                Button("Custom Color…") {
                                    editingFolder = folder
                                }
                            } label: {
                                Label("Tab Color", systemImage: "paintpalette")
                            }
                            Divider()
                            Button(role: .destructive) {
                                viewModel.deleteFolder(id: folder.id)
                            } label: {
                                Label("Delete Folder (Keep Chats)", systemImage: "trash")
                            }
                        }
                    }

                    if case .folder(let activeID) = viewModel.selectedFolderFilter,
                       let activeFolder = viewModel.folders.first(where: { $0.id == activeID }) {
                        Button {
                            editingFolder = activeFolder
                        } label: {
                            Image(systemName: "paintpalette")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.14))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Rename & set color for \"\(activeFolder.name)\" tab")
                    }

                    Button {
                        viewModel.showNewFolderSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.14))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Create a new folder tab")
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            // 3. Search & Sort Bar
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search chats…", text: $viewModel.sidebarSearchText)
                        .textFieldStyle(.plain)
                        .font(.caption)
                    if !viewModel.sidebarSearchText.isEmpty {
                        Button {
                            viewModel.sidebarSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                )

                Menu {
                    ForEach(ConversationSortOrder.allCases) { order in
                        Button {
                            viewModel.conversationSortOrder = order
                        } label: {
                            HStack {
                                Text(order.label)
                                if viewModel.conversationSortOrder == order {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.caption)
                        .frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Sort conversations (\(viewModel.conversationSortOrder.label))")
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)

            // 3b. Tag Filter & Quick "+" Tag Bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    Button {
                        taggingSessionID = viewModel.currentSessionID
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                            Image(systemName: "tag")
                                .font(.system(size: 9))
                            if viewModel.allUsedTags.isEmpty {
                                Text("Add Tag")
                                    .font(.caption2.weight(.medium))
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.14))
                        .foregroundStyle(.secondary)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Create or edit tags for the current conversation")

                    if let activeTag = viewModel.selectedTagFilter {
                        Button {
                            viewModel.selectedTagFilter = nil
                        } label: {
                            HStack(spacing: 3) {
                                Text("#\(activeTag)")
                                    .font(.caption2.weight(.semibold))
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor)
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Clear #\(activeTag) tag filter")
                    }

                    ForEach(viewModel.allUsedTags, id: \.tag) { entry in
                        let isSelected = viewModel.selectedTagFilter?.caseInsensitiveCompare(entry.tag) == .orderedSame
                        if !isSelected {
                            Button {
                                viewModel.selectedTagFilter = entry.tag
                            } label: {
                                HStack(spacing: 3) {
                                    Text("#\(entry.tag)")
                                        .font(.caption2.weight(.medium))
                                    Text("\(entry.count)")
                                        .font(.system(size: 9).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.12))
                                .foregroundStyle(Color.accentColor)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("Group conversations tagged #\(entry.tag)")
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 7)
            }

            Divider()

            // 4. Conversation List (Nested under Folders)
            let items = viewModel.filteredSessions
            let hasFolders = !viewModel.folders.isEmpty
            let isSearching = !viewModel.sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if items.isEmpty && !(viewModel.selectedFolderFilter == .all && hasFolders && !isSearching) {
                VStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(emptyStateTitle)
                        .font(.subheadline.weight(.medium))
                    Text(emptyStateSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                    Button {
                        viewModel.clearConversation()
                    } label: {
                        Label("New Chat", systemImage: "square.and.pencil")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        switch viewModel.selectedFolderFilter {
                        case .all where hasFolders:
                            // Show every folder with its conversations nested cleanly underneath
                            ForEach(viewModel.folders) { folder in
                                let folderSessions = items.filter { $0.folderID == folder.id }
                                if !isSearching || !folderSessions.isEmpty {
                                    let tint = folderTintColor(from: folder.colorHex)
                                    let isExpanded = !collapsedFolderIDs.contains(folder.id) || isSearching
                                    SidebarFolderSectionHeader(
                                        title: folder.name,
                                        icon: folder.icon,
                                        count: folderSessions.count,
                                        tintColor: tint,
                                        isExpanded: isExpanded,
                                        onToggle: {
                                            withAnimation(.easeInOut(duration: 0.14)) {
                                                if collapsedFolderIDs.contains(folder.id) {
                                                    collapsedFolderIDs.remove(folder.id)
                                                } else {
                                                    collapsedFolderIDs.insert(folder.id)
                                                }
                                            }
                                        },
                                        onNewChat: { viewModel.clearConversation(inFolder: folder.id) },
                                        onDoubleClick: { editingFolder = folder },
                                        onDropSessionID: { id in viewModel.moveSession(id: id, toFolder: folder.id) }
                                    )
                                    .contextMenu {
                                        folderContextMenu(folder)
                                    }

                                    if isExpanded {
                                        VStack(alignment: .leading, spacing: 4) {
                                            if folderSessions.isEmpty {
                                                Text("No chats yet — drag a chat here or click +")
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                                    .padding(.horizontal, 8)
                                                    .padding(.vertical, 4)
                                            } else {
                                                ForEach(folderSessions) { session in
                                                    sessionRowView(session, showFolderBadge: false)
                                                }
                                            }
                                        }
                                        .padding(.leading, 14)
                                        .overlay(alignment: .leading) {
                                            Rectangle()
                                                .fill((tint ?? Color.accentColor).opacity(0.40))
                                                .frame(width: 2)
                                                .padding(.leading, 6)
                                                .padding(.vertical, 2)
                                        }
                                    }
                                }
                            }

                            // Unfiled conversations grouped cleanly underneath
                            let unfiledSessions = items.filter { s in
                                s.folderID == nil || !viewModel.folders.contains(where: { $0.id == s.folderID })
                            }
                            if !unfiledSessions.isEmpty {
                                let unfiledExpanded = !isUnfiledCollapsed || isSearching
                                SidebarFolderSectionHeader(
                                    title: "Unfiled",
                                    icon: "tray",
                                    count: unfiledSessions.count,
                                    tintColor: nil,
                                    isExpanded: unfiledExpanded,
                                    onToggle: {
                                        withAnimation(.easeInOut(duration: 0.14)) {
                                            isUnfiledCollapsed.toggle()
                                        }
                                    },
                                    onNewChat: { viewModel.clearConversation(inFolder: nil) },
                                    onDoubleClick: nil,
                                    onDropSessionID: { id in viewModel.moveSession(id: id, toFolder: nil) }
                                )

                                if unfiledExpanded {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(unfiledSessions) { session in
                                            sessionRowView(session, showFolderBadge: false)
                                        }
                                    }
                                    .padding(.leading, 14)
                                    .overlay(alignment: .leading) {
                                        Rectangle()
                                            .fill(Color.secondary.opacity(0.28))
                                            .frame(width: 2)
                                            .padding(.leading, 6)
                                            .padding(.vertical, 2)
                                    }
                                }
                            }

                        case .folder(let fid):
                            if let folder = viewModel.folders.first(where: { $0.id == fid }) {
                                let tint = folderTintColor(from: folder.colorHex)
                                SidebarFolderSectionHeader(
                                    title: folder.name,
                                    icon: folder.icon,
                                    count: items.count,
                                    tintColor: tint,
                                    isExpanded: true,
                                    onToggle: {},
                                    onNewChat: { viewModel.clearConversation(inFolder: folder.id) },
                                    onDoubleClick: { editingFolder = folder },
                                    onDropSessionID: { id in viewModel.moveSession(id: id, toFolder: folder.id) }
                                )
                                .contextMenu {
                                    folderContextMenu(folder)
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(items) { session in
                                        sessionRowView(session, showFolderBadge: false)
                                    }
                                }
                                .padding(.leading, 14)
                                .overlay(alignment: .leading) {
                                    Rectangle()
                                        .fill((tint ?? Color.accentColor).opacity(0.40))
                                        .frame(width: 2)
                                        .padding(.leading, 6)
                                        .padding(.vertical, 2)
                                }
                            } else {
                                ForEach(items) { session in
                                    sessionRowView(session, showFolderBadge: false)
                                }
                            }

                        default:
                            ForEach(items) { session in
                                sessionRowView(session, showFolderBadge: false)
                            }
                        }
                    }
                    .padding(8)
                }
            }

            Divider()

            // 5. Compact Footer Tip
            HStack {
                Text("\(items.count) \(items.count == 1 ? "chat" : "chats") • \(viewModel.conversationSortOrder.label)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                if case .folder(let fid) = viewModel.selectedFolderFilter,
                   let folder = viewModel.folders.first(where: { $0.id == fid }) {
                    Button {
                        editingFolder = folder
                    } label: {
                        Image(systemName: "pencil")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Rename folder \"\(folder.name)\"")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $viewModel.showNewFolderSheet) {
            FolderEditorSheet(
                title: "New Folder Tab",
                initialName: "",
                initialIcon: "folder",
                initialColorHex: nil,
                confirmLabel: "Create"
            ) { name, icon, colorHex in
                viewModel.createFolder(name: name, icon: icon, colorHex: colorHex)
            }
        }
        .sheet(item: $editingFolder) { folder in
            FolderEditorSheet(
                title: "Edit Folder Tab",
                initialName: folder.name,
                initialIcon: folder.icon,
                initialColorHex: folder.colorHex,
                confirmLabel: "Save"
            ) { name, icon, colorHex in
                viewModel.renameFolder(id: folder.id, name: name, icon: icon, colorHex: .some(colorHex))
            }
        }
        .sheet(item: $renamingSession) { session in
            RenameSessionSheet(initialTitle: session.title) { newTitle in
                viewModel.renameSession(id: session.id, title: newTitle)
            }
        }
        .sheet(isPresented: Binding(
            get: { taggingSessionID != nil },
            set: { if !$0 { taggingSessionID = nil } }
        )) {
            if let sid = taggingSessionID {
                let targetSession = viewModel.savedSessions.first(where: { $0.id == sid })
                TagEditorSheet(
                    conversationTitle: targetSession?.title ?? "Current Conversation",
                    initialTags: targetSession?.tags ?? [],
                    suggestedTags: viewModel.allUsedTags.map(\.tag)
                ) { updatedTags in
                    viewModel.setTags(updatedTags, for: sid)
                }
            }
        }
    }

    @ViewBuilder
    private func folderContextMenu(_ folder: ConversationFolder) -> some View {
        Button {
            viewModel.clearConversation(inFolder: folder.id)
        } label: {
            Label("New Chat in \"\(folder.name)\"", systemImage: "square.and.pencil")
        }
        Button {
            editingFolder = folder
        } label: {
            Label("Rename & Edit Tab…", systemImage: "pencil")
        }
        Menu {
            Button {
                viewModel.setFolderColor(id: folder.id, colorHex: nil)
            } label: {
                HStack {
                    Text("Default Accent")
                    if folder.colorHex == nil { Image(systemName: "checkmark") }
                }
            }
            Divider()
            ForEach(FolderTabColorPreset.presets) { preset in
                Button {
                    viewModel.setFolderColor(id: folder.id, colorHex: preset.hex)
                } label: {
                    HStack {
                        Text(preset.name)
                        if folder.colorHex?.uppercased() == preset.hex.uppercased() {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            Divider()
            Button("Custom Color…") {
                editingFolder = folder
            }
        } label: {
            Label("Tab Color", systemImage: "paintpalette")
        }
        Divider()
        Button(role: .destructive) {
            viewModel.deleteFolder(id: folder.id)
        } label: {
            Label("Delete Folder (Keep Chats)", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func sessionRowView(_ session: SavedChatSession, showFolderBadge: Bool) -> some View {
        let isActive = session.id == viewModel.currentSessionID
        let folderBadge = showFolderBadge ? viewModel.folderName(for: session.folderID) : nil
        let folderBadgeColor = showFolderBadge
            ? folderTintColor(from: viewModel.folderColorHex(for: session.folderID))
            : nil

        SidebarSessionRow(
            session: session,
            isActive: isActive,
            folderBadge: folderBadge,
            folderBadgeColor: folderBadgeColor,
            onSelect: { viewModel.restoreSession(session) },
            onSelectTag: { tag in
                if viewModel.selectedTagFilter?.caseInsensitiveCompare(tag) == .orderedSame {
                    viewModel.selectedTagFilter = nil
                } else {
                    viewModel.selectedTagFilter = tag
                }
            }
        )
        .draggable(session.id.uuidString)
        .contextMenu {
            Menu("Move to Folder") {
                Button {
                    viewModel.moveSession(id: session.id, toFolder: nil)
                } label: {
                    HStack {
                        Label("Unfiled", systemImage: "tray")
                        if session.folderID == nil { Image(systemName: "checkmark") }
                    }
                }
                if !viewModel.folders.isEmpty {
                    Divider()
                    ForEach(viewModel.folders) { folder in
                        Button {
                            viewModel.moveSession(id: session.id, toFolder: folder.id)
                        } label: {
                            HStack {
                                Label(folder.name, systemImage: folder.icon)
                                if session.folderID == folder.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            }

            Button {
                taggingSessionID = session.id
            } label: {
                Label("Edit Tags…", systemImage: "tag")
            }

            if !viewModel.allUsedTags.isEmpty {
                Menu {
                    ForEach(viewModel.allUsedTags, id: \.tag) { entry in
                        let hasTag = session.tags.contains(where: { $0.caseInsensitiveCompare(entry.tag) == .orderedSame })
                        Button {
                            viewModel.toggleTag(entry.tag, for: session.id)
                        } label: {
                            HStack {
                                Text("#\(entry.tag)")
                                if hasTag { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    Label("Quick Tag", systemImage: "number")
                }
            }

            Button {
                viewModel.togglePinSession(id: session.id)
            } label: {
                Label(session.isPinned ? "Unpin" : "Pin to Top", systemImage: session.isPinned ? "pin.slash" : "pin")
            }

            Button {
                renamingSession = session
            } label: {
                Label("Rename…", systemImage: "pencil")
            }

            Button {
                viewModel.exportConversationPanel(
                    messagesToExport: session.messages,
                    defaultTitle: session.title
                )
            } label: {
                Label("Export…", systemImage: "square.and.arrow.up")
            }

            Button {
                viewModel.saveChatAsPDF(messages: session.messages, title: session.title)
            } label: {
                Label("Save as PDF…", systemImage: "doc.richtext")
            }

            Button {
                viewModel.toggleArchiveSession(id: session.id)
            } label: {
                Label(session.isArchived ? "Unarchive" : "Archive", systemImage: session.isArchived ? "tray.and.arrow.up" : "archivebox")
            }

            Divider()

            Button(role: .destructive) {
                viewModel.deleteSavedSession(id: session.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private var emptyStateTitle: String {
        if !viewModel.sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No Matching Chats"
        }
        switch viewModel.selectedFolderFilter {
        case .all: return "No Conversations Yet"
        case .unfiled: return "No Unfiled Chats"
        case .archived: return "No Archived Chats"
        case .folder(let id):
            let name = viewModel.folderName(for: id) ?? "Folder"
            return "\"\(name)\" is Empty"
        }
    }

    private var emptyStateSubtitle: String {
        if !viewModel.sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Try a different search term or switch to the All tab."
        }
        switch viewModel.selectedFolderFilter {
        case .all:
            return "Start chatting and your conversations will be saved automatically."
        case .unfiled:
            return "Every saved chat is currently organized into a folder."
        case .archived:
            return "Right-click a chat and choose Archive to put it here."
        case .folder:
            return "Start a new chat here or drag any conversation onto this folder tab."
        }
    }
}

private func folderTintColor(from hex: String?) -> Color? {
    guard let rgb = FolderTabColorPreset.parseRGB(from: hex) else { return nil }
    return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
}

private func hexFromSwiftUIColor(_ color: Color) -> String {
    let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.systemBlue
    return FolderTabColorPreset.hexString(
        r: Double(ns.redComponent),
        g: Double(ns.greenComponent),
        b: Double(ns.blueComponent)
    )
}

private struct FolderTabPill: View {
    let title: String
    let icon: String
    let count: Int
    var tintColor: Color? = nil
    let isSelected: Bool
    let acceptsDrop: Bool
    let onSelect: () -> Void
    var onDoubleClick: (() -> Void)? = nil
    let onDropSessionID: (UUID) -> Void

    @State private var isDropTargeted = false

    private var activeFillColor: Color {
        tintColor ?? Color.accentColor
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(isSelected ? Color.white : (tintColor ?? Color.primary))
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .lineLimit(1)
            Text("\(count)")
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 4)
                .background(
                    isSelected
                        ? Color.white.opacity(0.24)
                        : (tintColor?.opacity(0.22) ?? Color.secondary.opacity(0.16))
                )
                .clipShape(Capsule())
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .background(
            Capsule().fill(
                isDropTargeted
                    ? activeFillColor.opacity(0.48)
                    : (isSelected
                        ? activeFillColor
                        : (tintColor?.opacity(0.16) ?? Color.secondary.opacity(0.14)))
            )
        )
        .overlay(
            Capsule().stroke(
                isDropTargeted
                    ? activeFillColor
                    : (!isSelected && tintColor != nil ? tintColor!.opacity(0.55) : Color.clear),
                lineWidth: isDropTargeted ? 1.5 : 1.0
            )
        )
        .contentShape(Capsule())
        .onTapGesture(count: 2) {
            if let onDoubleClick {
                onDoubleClick()
            } else {
                onSelect()
            }
        }
        .onTapGesture(count: 1) {
            onSelect()
        }
        .dropDestination(for: String.self) { items, _ in
            guard acceptsDrop, let first = items.first, let uuid = UUID(uuidString: first) else { return false }
            onDropSessionID(uuid)
            return true
        } isTargeted: { targeted in
            isDropTargeted = acceptsDrop && targeted
        }
    }
}

private struct SidebarFolderSectionHeader: View {
    let title: String
    let icon: String
    let count: Int
    let tintColor: Color?
    let isExpanded: Bool
    let onToggle: () -> Void
    let onNewChat: () -> Void
    let onDoubleClick: (() -> Void)?
    let onDropSessionID: (UUID) -> Void

    @State private var isDropTargeted = false

    private var accent: Color {
        tintColor ?? Color.accentColor
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 10)

            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tintColor ?? .secondary)

            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text("\(count)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background((tintColor ?? Color.secondary).opacity(0.16))
                .clipShape(Capsule())

            Spacer(minLength: 4)

            Button(action: onNewChat) {
                Image(systemName: "plus")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("New chat inside \(title)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(
                    isDropTargeted
                        ? accent.opacity(0.32)
                        : (tintColor?.opacity(0.12) ?? Color.secondary.opacity(0.08))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(
                    isDropTargeted ? accent : (tintColor?.opacity(0.35) ?? Color.clear),
                    lineWidth: isDropTargeted ? 1.5 : 1.0
                )
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if let onDoubleClick {
                onDoubleClick()
            } else {
                onToggle()
            }
        }
        .onTapGesture(count: 1) {
            onToggle()
        }
        .dropDestination(for: String.self) { items, _ in
            guard let first = items.first, let uuid = UUID(uuidString: first) else { return false }
            onDropSessionID(uuid)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }
}

private struct SidebarSessionRow: View {
    let session: SavedChatSession
    let isActive: Bool
    let folderBadge: String?
    var folderBadgeColor: Color? = nil
    let onSelect: () -> Void
    var onSelectTag: ((String) -> Void)? = nil

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    if session.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Text(session.title)
                        .font(.subheadline.weight(isActive ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(session.updatedAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: 5) {
                    if let folderBadge {
                        Label(folderBadge, systemImage: "folder.fill")
                            .font(.caption2)
                            .foregroundStyle(folderBadgeColor ?? Color.accentColor)
                            .lineLimit(1)
                    }
                    Text(session.modelName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(session.messages.count) msg")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                if !session.tags.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(session.tags.prefix(4), id: \.self) { tag in
                            Text("#\(tag)")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14))
                                .foregroundStyle(Color.accentColor)
                                .clipShape(Capsule())
                                .onTapGesture {
                                    onSelectTag?(tag)
                                }
                        }
                        if session.tags.count > 4 {
                            Text("+\(session.tags.count - 4)")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isActive ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor).opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isActive ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.12), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct FolderEditorSheet: View {
    let title: String
    let confirmLabel: String
    let onCommit: (String, String, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedIcon: String
    @State private var selectedColorHex: String?
    @State private var customColor: Color

    init(
        title: String,
        initialName: String,
        initialIcon: String,
        initialColorHex: String?,
        confirmLabel: String,
        onCommit: @escaping (String, String, String?) -> Void
    ) {
        self.title = title
        self.confirmLabel = confirmLabel
        self.onCommit = onCommit
        _name = State(initialValue: initialName)
        _selectedIcon = State(initialValue: initialIcon)
        _selectedColorHex = State(initialValue: initialColorHex)
        _customColor = State(initialValue: folderTintColor(from: initialColorHex) ?? Color.accentColor)
    }

    private var previewTint: Color? {
        folderTintColor(from: selectedColorHex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                // Live Tab Preview
                HStack(spacing: 4) {
                    Image(systemName: selectedIcon)
                        .font(.caption2)
                    Text(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Preview" : name)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .foregroundStyle(.white)
                .background(Capsule().fill(previewTint ?? Color.accentColor))
            }

            TextField("Folder tab name (e.g. Coding, Research, Personal)", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { saveAndClose() }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Tab Color")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ColorPicker("Custom", selection: $customColor, supportsOpacity: false)
                        .labelsHidden()
                        .help("Pick any custom tab color")
                        .onChange(of: customColor) { _, newColor in
                            selectedColorHex = hexFromSwiftUIColor(newColor)
                        }
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 8) {
                    // Default Accent swatch
                    Button {
                        selectedColorHex = nil
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 24, height: 24)
                            if selectedColorHex == nil {
                                Image(systemName: "checkmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(2)
                        .overlay(
                            Circle().stroke(selectedColorHex == nil ? Color.primary : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Default Accent Color")

                    ForEach(FolderTabColorPreset.presets) { preset in
                        let isPicked = selectedColorHex?.uppercased() == preset.hex.uppercased()
                        let swatch = folderTintColor(from: preset.hex) ?? Color.accentColor
                        Button {
                            selectedColorHex = preset.hex
                            customColor = swatch
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(swatch)
                                    .frame(width: 24, height: 24)
                                if isPicked {
                                    Image(systemName: "checkmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .padding(2)
                            .overlay(
                                Circle().stroke(isPicked ? Color.primary : Color.clear, lineWidth: 1.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(preset.name)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Icon")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                    ForEach(ConversationFolder.availableIcons, id: \.self) { icon in
                        let accent = previewTint ?? Color.accentColor
                        Button {
                            selectedIcon = icon
                        } label: {
                            Image(systemName: icon)
                                .font(.body)
                                .frame(width: 34, height: 28)
                                .background(selectedIcon == icon ? accent.opacity(0.22) : Color.secondary.opacity(0.1))
                                .foregroundStyle(selectedIcon == icon ? accent : Color.primary)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirmLabel) { saveAndClose() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 340)
    }

    private func saveAndClose() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onCommit(trimmed, selectedIcon, selectedColorHex)
        dismiss()
    }
}

private struct RenameSessionSheet: View {
    let onCommit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var titleText: String

    init(initialTitle: String, onCommit: @escaping (String) -> Void) {
        self.onCommit = onCommit
        _titleText = State(initialValue: initialTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Conversation")
                .font(.headline)
            TextField("Conversation title", text: $titleText)
                .textFieldStyle(.roundedBorder)
                .onSubmit { saveAndClose() }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { saveAndClose() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 320)
    }

    private func saveAndClose() {
        let trimmed = titleText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onCommit(trimmed)
        dismiss()
    }
}

private struct TagEditorSheet: View {
    let conversationTitle: String
    let suggestedTags: [String]
    let onCommit: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var tags: [String]
    @State private var newTagText: String = ""

    init(
        conversationTitle: String,
        initialTags: [String],
        suggestedTags: [String],
        onCommit: @escaping ([String]) -> Void
    ) {
        self.conversationTitle = conversationTitle
        self.suggestedTags = suggestedTags
        self.onCommit = onCommit
        _tags = State(initialValue: ChatHistoryStore.normalizeTags(initialTags))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Conversation Tags")
                    .font(.headline)
                Text(conversationTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                TextField("Add tag (e.g. swift, pi, research — comma separated)", text: $newTagText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addFromInput() }
                Button {
                    addFromInput()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(newTagText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !tags.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Assigned Tags")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(tags, id: \.self) { tag in
                                HStack(spacing: 4) {
                                    Text("#\(tag)")
                                        .font(.caption.weight(.medium))
                                    Button {
                                        tags.removeAll { $0.caseInsensitiveCompare(tag) == .orderedSame }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.18))
                                .foregroundStyle(Color.accentColor)
                                .clipShape(Capsule())
                            }
                        }
                    }
                }
            }

            let unusedSuggestions = suggestedTags.filter { sug in
                !tags.contains(where: { $0.caseInsensitiveCompare(sug) == .orderedSame })
            }
            if !unusedSuggestions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Existing Workspace Tags (click to add)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(unusedSuggestions, id: \.self) { sug in
                                Button {
                                    tags = ChatHistoryStore.normalizeTags(tags + [sug])
                                } label: {
                                    Text("+ #\(sug)")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.secondary.opacity(0.14))
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Tags") {
                    addFromInput()
                    onCommit(tags)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 380)
    }

    private func addFromInput() {
        let parts = newTagText.split(separator: ",").map(String.init)
        guard !parts.isEmpty else { return }
        tags = ChatHistoryStore.normalizeTags(tags + parts)
        newTagText = ""
    }
}

// MARK: - Right Inspector Panel (Live Model-Specific Controls)

struct MediaModeModelMenu: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var media: MediaManagerViewModel
    @ObservedObject var externalAPIs: ExternalAPISettingsStore
    @ObservedObject var mcpStore: MCPSettingsStore
    var onOpenMediaManager: () -> Void

    var body: some View {
        Menu {
            Section("Cloud Image Models (Google Gemini)") {
                ForEach([ImageGenerationBackend.nanoBanana3, .nanoBanana2, .nanoBananaPro]) { b in
                    Button {
                        media.selectedBackend = b
                    } label: {
                        HStack {
                            Text("\(b.shortName)\(externalAPIs.hasKey(for: .gemini) ? "" : " (Add Gemini Key)")")
                            if media.selectedBackend == b {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Section("Local Metal Diffusion (Offline)") {
                if media.availableLocalModels.isEmpty {
                    Button("Download Local Image Model…") {
                        onOpenMediaManager()
                    }
                } else {
                    ForEach(media.availableLocalModels, id: \.self) { url in
                        Button {
                            media.selectedBackend = .localMetal
                            media.selectedLocalModelURL = url
                            if url.lastPathComponent.lowercased().contains("turbo") {
                                media.localSteps = 4
                            }
                        } label: {
                            HStack {
                                Text(url.lastPathComponent)
                                if media.selectedBackend == .localMetal && media.selectedLocalModelURL == url {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }

            Section("External MCP Servers (Remote Image Gen)") {
                if mcpStore.servers.isEmpty {
                    Button("Add External MCP Server…") {
                        viewModel.showSettingsSheet = true
                    }
                } else {
                    ForEach(mcpStore.servers) { srv in
                        Button {
                            media.selectedBackend = .mcpServer
                            media.selectedMCPServerID = srv.id
                        } label: {
                            HStack {
                                Text(srv.name)
                                if media.selectedBackend == .mcpServer && (media.selectedMCPServerID ?? mcpStore.servers.first?.id) == srv.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }

            Divider()

            Button("Open Picture Studio… (⇧⌘I)") {
                onOpenMediaManager()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: media.selectedBackend == .mcpServer ? "server.rack" : (media.selectedBackend.isCloud ? "sparkles" : "photo.artframe"))
                Text(viewModel.activeMediaModelDisplayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: 230)
        }
        .menuStyle(.borderedButton)
        .help("Select Image Generation model (Nano Banana 3, Local Metal Diffusion, or MCP Server)")
    }
}

struct ModelInspectorView: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var voice: VoiceController
    @ObservedObject var externalAPIs: ExternalAPISettingsStore
    @ObservedObject var mcpStore: MCPSettingsStore
    @ObservedObject var media: MediaManagerViewModel
    @Environment(\.openWindow) private var openWindow

    @State private var customCloudModelInput: String = ""
    @State private var tokenUsageScope: Int = 0   // 0 = All-Time, 1 = Session
    @State private var lastMCPToolOutput: String = ""

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: viewModel.isMediaMode ? "wand.and.stars" : "slider.horizontal.3")
                    .foregroundStyle(Color.accentColor)
                Text(viewModel.isMediaMode ? "Media Controls" : "Model Controls")
                    .font(.headline)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        viewModel.showInspector = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Hide Controls Panel (⌥⌘\\)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                if viewModel.isMediaMode {
                    mediaControlsPanel
                        .padding(12)
                } else {
                VStack(alignment: .leading, spacing: 14) {
                    // 1. Active Model Card & Cloud Model Selector
                    activeModelSection

                    // 1b. Active Working Directory (remembered across launches)
                    workingDirectorySection

                    // 2. Supported Capabilities Badges
                    capabilitiesSection

                    // 3. Local vs Cloud Token Usage Tracker
                    tokenUsageSection

                    // 4. Generation & Sampling Parameters (Adapts per Model)
                    parametersSection

                    // 4. System Prompt Override
                    systemPromptSection

                    // 5. Tools, Attachments & Voice Quick Controls
                    quickTogglesSection
                }
                .padding(12)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            syncCloudModelInput()
            media.refreshLocalModels()
            media.refreshLibrary()
        }
        .onChange(of: viewModel.activeSelection) { syncCloudModelInput() }
    }

    @ViewBuilder
    private var mediaControlsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Image Backend & Model") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Backend", selection: $media.selectedBackend) {
                        ForEach(ImageGenerationBackend.allCases) { b in
                            Text(b.displayName).tag(b)
                        }
                    }
                    .labelsHidden()

                    if media.selectedBackend == .localMetal {
                        if media.availableLocalModels.isEmpty {
                            Text("No local image models installed yet.")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Button("Open Picture Studio to Download…") {
                                openWindow(id: "media-manager")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else {
                            Picker("Local Model", selection: $media.selectedLocalModelURL) {
                                ForEach(media.availableLocalModels, id: \.self) { url in
                                    Text(url.lastPathComponent).tag(Optional(url))
                                }
                            }
                            .labelsHidden()
                        }
                        HStack(spacing: 6) {
                            Circle()
                                .fill(media.sdCLIAvailable ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(media.sdCLIAvailable ? "Metal sd-cli ready" : "sd-cli not found")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else if media.selectedBackend == .mcpServer {
                        if mcpStore.servers.isEmpty {
                            Text("No External MCP servers configured.")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Button("Configure MCP Server…") {
                                viewModel.showSettingsSheet = true
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else {
                            Picker("MCP Server", selection: Binding(
                                get: { media.selectedMCPServerID ?? mcpStore.servers.first?.id },
                                set: { media.selectedMCPServerID = $0 }
                            )) {
                                ForEach(mcpStore.servers) { srv in
                                    Text(srv.name).tag(Optional(srv.id))
                                }
                            }
                            .labelsHidden()
                            if let srv = media.selectedMCPServer() {
                                let st = mcpStore.statuses[srv.id]
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(st?.supportsImageGeneration == true ? Color.green : Color.secondary)
                                        .frame(width: 7, height: 7)
                                    Text(st?.supportsImageGeneration == true
                                         ? "MCP image gen ready (\(st?.discoveredImageModels.first ?? "sd-cli"))"
                                         : "Remote MCP `/v1/images/generations`")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    } else {
                        let hasKey = externalAPIs.hasKey(for: .gemini)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(hasKey ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(hasKey ? "Gemini key ready (`\(media.selectedBackend.rawValue)`)" : "Add Gemini API key in Settings (⌘,)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox("Generation Parameters") {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Aspect Ratio")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("Aspect Ratio", selection: $media.selectedAspectRatio) {
                            ForEach(ImageAspectRatio.allCases) { r in
                                Text(r.label).tag(r)
                            }
                        }
                        .labelsHidden()
                    }

                    if media.selectedBackend == .localMetal {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Sampling Steps")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int(media.localSteps))")
                                    .font(.caption.monospacedDigit())
                            }
                            Slider(value: $media.localSteps, in: 4...30, step: 1)
                        }
                    } else if media.selectedBackend == .mcpServer {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Base Resolution")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("Resolution", selection: $media.mcpResolution) {
                                Text("256 px (Fast)").tag(256)
                                Text("384 px (Balanced)").tag(384)
                                Text("512 px (Detailed)").tag(512)
                            }
                            .labelsHidden()
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Sampling Steps")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int(media.mcpSteps))")
                                    .font(.caption.monospacedDigit())
                            }
                            Slider(value: $media.mcpSteps, in: 4...20, step: 1)
                        }
                    }

                    if media.selectedBackend == .localMetal || media.selectedBackend == .mcpServer {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Negative Prompt")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("e.g. blurry, watermark, low quality", text: $media.negativePromptText)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox("Media Library (\(media.items.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        openWindow(id: "media-manager")
                    } label: {
                        Label("Open Picture Studio (⇧⌘I)", systemImage: "photo.stack")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        viewModel.isMediaMode = false
                    } label: {
                        Label("Return to Chat Mode", systemImage: "bubble.left.and.bubble.right")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
        }
    }

    private func syncCloudModelInput() {
        if let provider = viewModel.activeExternalProvider {
            customCloudModelInput = externalAPIs.modelName(for: provider)
        } else {
            customCloudModelInput = ""
        }
    }

    @ViewBuilder
    private var activeModelSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if let provider = viewModel.activeExternalProvider {
                    let currentModel = externalAPIs.modelName(for: provider)
                    let hasKey = externalAPIs.hasKey(for: provider)

                    HStack {
                        Label(provider.displayName, systemImage: "cloud.fill")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(hasKey ? "API Ready" : "Key Needed")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(hasKey ? .green : .orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((hasKey ? Color.green : Color.orange).opacity(0.15))
                            .clipShape(Capsule())
                    }

                    // Cloud Model Preset Picker
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Cloud Model")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("Cloud Model", selection: Binding(
                            get: { currentModel },
                            set: { newModel in
                                customCloudModelInput = newModel
                                viewModel.selectCloudModel(provider: provider, model: newModel)
                            }
                        )) {
                            let choices: [String] = {
                                var arr = provider.suggestedModels
                                if !arr.contains(currentModel) { arr.insert(currentModel, at: 0) }
                                return arr
                            }()
                            ForEach(choices, id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }
                        .labelsHidden()
                    }

                    // Custom Model ID override
                    HStack(spacing: 6) {
                        TextField("Custom model ID…", text: $customCloudModelInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                            .onSubmit {
                                viewModel.selectCloudModel(provider: provider, model: customCloudModelInput)
                            }
                        Button("Apply") {
                            viewModel.selectCloudModel(provider: provider, model: customCloudModelInput)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(customCloudModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !hasKey {
                        Button("Add \(provider.shortName) API Key…") {
                            viewModel.showSettingsSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else if viewModel.isUsingAgyCLI {
                    HStack {
                        Label("Antigravity CLI (agy)", systemImage: "terminal.fill")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(viewModel.agyBinaryAvailable ? "agy Ready" : "Not Found")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(viewModel.agyBinaryAvailable ? .green : .orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((viewModel.agyBinaryAvailable ? Color.green : Color.orange).opacity(0.15))
                            .clipShape(Capsule())
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("agy Model")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh") {
                                viewModel.refreshAgyModels()
                            }
                            .buttonStyle(.link)
                            .font(.caption2)
                        }
                        Picker("agy Model", selection: $viewModel.agySelectedModel) {
                            ForEach(viewModel.agyModels) { opt in
                                Text(opt.displayName).tag(opt.id)
                            }
                        }
                        .labelsHidden()
                    }

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            let effortPinned = AgyCLIClient.modelEmbedsEffort(viewModel.agySelectedModel)
                            Text(effortPinned ? "Effort (in model)" : "Effort")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("Effort", selection: $viewModel.agyEffort) {
                                ForEach(AgyCLIEffort.allCases) { e in
                                    Text(e.label).tag(e)
                                }
                            }
                            .labelsHidden()
                            .disabled(effortPinned)
                            .help(effortPinned ? "Reasoning effort is already set by the selected model." : "Reasoning effort for default agy model.")
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Agent Mode")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("Mode", selection: $viewModel.agyMode) {
                                ForEach(AgyCLIMode.allCases) { m in
                                    Text(m.label).tag(m)
                                }
                            }
                            .labelsHidden()
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("agy Conversation ID (optional resume)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if !viewModel.currentAgyConversationID.isEmpty {
                                Button("New Thread") {
                                    viewModel.startNewAgyThread()
                                }
                                .buttonStyle(.link)
                                .font(.caption2)
                            }
                        }
                        TextField("Auto-created on first message (or paste ID)", text: $viewModel.currentAgyConversationID)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption2.monospaced())
                            .onSubmit { viewModel.refreshAgyStatus() }
                    }
                } else if let mcp = viewModel.activeMCPServer {
                    let st = mcpStore.statuses[mcp.id]
                    let currentModel = mcp.modelName.isEmpty ? (st?.discoveredModels.first ?? "default") : mcp.modelName

                    HStack {
                        Label(mcp.name, systemImage: "server.rack")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(st?.isOnline == true ? "MCP Online" : "Checking")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(st?.isOnline == true ? .green : .orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((st?.isOnline == true ? Color.green : Color.orange).opacity(0.15))
                            .clipShape(Capsule())
                    }

                    Text(mcp.url)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    let choices: [String] = {
                        var arr = st?.discoveredModels ?? []
                        if !currentModel.isEmpty && !arr.contains(currentModel) { arr.insert(currentModel, at: 0) }
                        if arr.isEmpty { arr = ["default"] }
                        return arr
                    }()

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Served Model")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("MCP Model", selection: Binding(
                            get: { currentModel },
                            set: { newM in
                                viewModel.selectMCPModel(serverID: mcp.id, model: newM)
                            }
                        )) {
                            ForEach(choices, id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }
                        .labelsHidden()
                    }

                    HStack(spacing: 6) {
                        Button("Refresh Server") {
                            Task {
                                _ = await mcpStore.testConnection(for: mcp.id)
                                viewModel.refreshMCPStatus()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let tools = st?.discoveredTools, !tools.isEmpty {
                        Divider()
                        Text("Remote MCP Tools (\(tools.count))")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(tools) { tool in
                            HStack(spacing: 6) {
                                Text(tool.name)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1)
                                Spacer()
                                Button("Run") {
                                    Task {
                                        do {
                                            let out = try await MCPClient.callTool(server: mcp, name: tool.name, arguments: [:])
                                            lastMCPToolOutput = "\(tool.name):\n\(out)"
                                        } catch {
                                            lastMCPToolOutput = "Error: \(error.localizedDescription)"
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        if !lastMCPToolOutput.isEmpty {
                            Text(lastMCPToolOutput)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .padding(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .controlBackgroundColor))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                } else if case .local(let url) = viewModel.activeSelection {
                    HStack {
                        Label("Local Metal GPU", systemImage: "cpu.fill")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("ctx \(viewModel.loadedContextSize)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15))
                            .clipShape(Capsule())
                    }

                    Text(url.lastPathComponent)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    if !viewModel.loadedModelDesc.isEmpty {
                        Text(viewModel.loadedModelDesc)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 6) {
                        Button("Reload") {
                            viewModel.reloadCurrentLocalModel()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.isLoadingModel)

                        Button("Unload") {
                            viewModel.unloadLocalModel()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.isLoadingModel)
                    }
                } else {
                    Text("No model active")
                        .font(.subheadline.weight(.medium))
                    Text("Pick a local .gguf model or a Cloud API from the top toolbar dropdown.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        } label: {
            Text("Active Model")
                .font(.caption.weight(.semibold))
        }
    }

    private var workingDirectorySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    Text(viewModel.workingDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                HStack(spacing: 6) {
                    Button("Change…") {
                        viewModel.chooseWorkingDirectoryPanel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button("Finder") {
                        viewModel.openWorkingDirectoryInFinder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        } label: {
            Text("Working Folder")
                .font(.caption.weight(.semibold))
        }
    }

    private var capabilitiesSection: some View {
        let isCloud = viewModel.isUsingExternalAPI
        let activeCloudModel = viewModel.activeExternalProvider.map { externalAPIs.modelName(for: $0) } ?? ""
        let supportsVision = isCloud
        let supportsReasoning: Bool = {
            if let provider = viewModel.activeExternalProvider {
                return provider.supportsThinkingControl(for: activeCloudModel)
            }
            return viewModel.localModelSupportsThinking
        }()

        return VStack(alignment: .leading, spacing: 6) {
            Text("Capabilities")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 6)], alignment: .leading, spacing: 6) {
                CapabilityBadge(
                    label: viewModel.isUsingMCPServer ? "External MCP" : (isCloud ? "Cloud Streaming" : "Metal GPU"),
                    icon: viewModel.isUsingMCPServer ? "server.rack" : (isCloud ? "cloud" : "bolt.fill"),
                    tint: .blue
                )
                CapabilityBadge(label: "Text & PDF Files", icon: "doc.text", tint: .teal)
                if supportsVision {
                    CapabilityBadge(label: "Image Vision", icon: "photo", tint: .purple)
                }
                if supportsReasoning {
                    CapabilityBadge(label: "Reasoning", icon: "brain", tint: .orange)
                }
                CapabilityBadge(label: "Local Tools", icon: "wrench.and.screwdriver", tint: .green)
            }
        }
    }

    private var tokenUsageSection: some View {
        let ledger = tokenUsageScope == 0 ? viewModel.tokenUsage : viewModel.sessionTokenUsage
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Picker("Scope", selection: $tokenUsageScope) {
                        Text("All-Time").tag(0)
                        Text("Session").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)

                    Button {
                        viewModel.resetTokenUsage()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.tokenUsage.grandTotalTokens == 0 && viewModel.sessionTokenUsage.grandTotalTokens == 0)
                    .help("Reset Local & Cloud token usage counters")
                }

                // Local Metal AI row
                TokenUsageRow(
                    title: "Zigvee (Metal)",
                    icon: "cpu",
                    tint: .green,
                    counters: ledger.local
                )

                Divider()

                // Cloud APIs total row
                TokenUsageRow(
                    title: "Cloud APIs",
                    icon: "cloud",
                    tint: .blue,
                    counters: ledger.cloudTotal
                )

                // Per-provider Cloud & MCP breakdown
                ForEach(ExternalAPIProvider.allCases) { provider in
                    if let c = ledger.cloudByProvider[provider.rawValue], c.totalTokens > 0 {
                        HStack(spacing: 6) {
                            Text("↳ \(provider.shortName)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(TokenUsageLedger.formatCount(c.totalTokens)) tok")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text("(\(TokenUsageLedger.formatCount(c.promptTokens)) in / \(TokenUsageLedger.formatCount(c.completionTokens)) out)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.leading, 8)
                    }
                }
                if let mcpUsage = ledger.cloudByProvider["mcp"], mcpUsage.totalTokens > 0 {
                    HStack(spacing: 6) {
                        Text("↳ MCP Server")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(TokenUsageLedger.formatCount(mcpUsage.totalTokens)) tok")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("(\(TokenUsageLedger.formatCount(mcpUsage.promptTokens)) in / \(TokenUsageLedger.formatCount(mcpUsage.completionTokens)) out)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.leading, 8)
                }
            }
            .padding(4)
        } label: {
            Text("Token Usage")
                .font(.caption.weight(.semibold))
        }
    }

    private var parametersSection: some View {
        let provider = viewModel.activeExternalProvider
        let cloudModel = provider.map { externalAPIs.modelName(for: $0) } ?? ""
        let supportsTemp = provider?.supportsTemperature(for: cloudModel) ?? true
        let supportsTopP = provider?.supportsTopP(for: cloudModel) ?? true
        let isLocal = !viewModel.isUsingRemoteModel
        let maxTokenCeiling: Double = isLocal ? 4096 : 8192

        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                // Temperature
                if supportsTemp {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Temperature")
                                .font(.caption)
                            Spacer()
                            Text(String(format: "%.2f", viewModel.temperature))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $viewModel.temperature, in: 0.0...2.0, step: 0.05)
                    }
                } else {
                    Text("Temperature & Top-P are managed automatically by \(cloudModel).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Top-P
                if supportsTopP {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Top-P")
                                .font(.caption)
                            Spacer()
                            Text(String(format: "%.2f", viewModel.topP))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $viewModel.topP, in: 0.1...1.0, step: 0.05)
                    }
                }

                // Top-K (Local Metal llama.cpp sampler)
                if isLocal {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Top-K (Local Sampler)")
                                .font(.caption)
                            Spacer()
                            Text("\(viewModel.topK)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(viewModel.topK) },
                                set: { viewModel.topK = Int($0.rounded()) }
                            ),
                            in: 1...100,
                            step: 1
                        )
                    }
                }

                // Max Output Tokens
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Max Output Tokens")
                            .font(.caption)
                        Spacer()
                        Text("\(viewModel.maxOutputTokens)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { min(maxTokenCeiling, Double(viewModel.maxOutputTokens)) },
                            set: { viewModel.maxOutputTokens = Int(($0 / 128).rounded()) * 128 }
                        ),
                        in: 256...maxTokenCeiling,
                        step: 128
                    )
                }

                // Local Context Window selector
                if isLocal {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Context Window")
                                .font(.caption)
                            Spacer()
                            Picker("Context", selection: $viewModel.localContextSizeOverride) {
                                Text("Auto").tag(0)
                                Text("2048").tag(2048)
                                Text("4096").tag(4096)
                                Text("8192").tag(8192)
                            }
                            .labelsHidden()
                            .frame(width: 84)
                        }
                        if viewModel.localContextSizeOverride > 0 && viewModel.localContextSizeOverride != viewModel.loadedContextSize {
                            Button("Apply Context & Reload Model") {
                                viewModel.reloadCurrentLocalModel()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        Text("Auto uses 2048 for >3.6 GB models on 8 GB Macs to prevent Metal OOM.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }

                // Thinking / Reasoning toggle where supported
                if viewModel.localModelSupportsThinking || (provider == .gemini && cloudModel.lowercased().contains("2.5-flash")) {
                    Divider()
                    Toggle(
                        provider == .gemini ? "Gemini 2.5 Thinking" : "Thinking / Reasoning Mode",
                        isOn: $viewModel.enableThinking
                    )
                    .font(.caption)
                }
            }
            .padding(4)
        } label: {
            Text("Parameters")
                .font(.caption.weight(.semibold))
        }
    }

    private var systemPromptSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                TextEditor(text: $viewModel.customSystemPrompt)
                    .font(.caption)
                    .frame(minHeight: 68, maxHeight: 110)
                    .padding(4)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
                HStack {
                    Button("Reset Default") {
                        viewModel.resetSystemPrompt()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .padding(4)
        } label: {
            Text("System Prompt")
                .font(.caption.weight(.semibold))
        }
    }

    private var quickTogglesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Local Tool-Calling", isOn: $viewModel.enableTools)
                    .font(.caption)
                Toggle("Auto-Approve Memory (.md)", isOn: $viewModel.autoApproveMemory)
                    .font(.caption)
                Divider()
                ReasoningModelPicker(viewModel: viewModel)
                Divider()
                Toggle("Spoken Responses (TTS)", isOn: $voice.spokenResponsesEnabled)
                    .font(.caption)
                Toggle("Microphone Input (⌘L)", isOn: $voice.microphoneEnabled)
                    .font(.caption)
                Divider()
                Button {
                    viewModel.attachFilesPanel()
                } label: {
                    Label("Attach Files (Text, PDF, Word, Image)…", systemImage: "paperclip")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(4)
        } label: {
            Text("Tools, Voice & Files")
                .font(.caption.weight(.semibold))
        }
    }
}

private struct TokenUsageRow: View {
    let title: String
    let icon: String
    let tint: Color
    let counters: TokenUsageCounters

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Spacer()
                Text("\(TokenUsageLedger.formatCount(counters.totalTokens)) tok")
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            HStack {
                Text("In \(TokenUsageLedger.formatCount(counters.promptTokens)) • Out \(TokenUsageLedger.formatCount(counters.completionTokens))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(counters.requests) \(counters.requests == 1 ? "turn" : "turns")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

private struct CapabilityBadge: View {
    let label: String
    let icon: String
    let tint: Color

    var body: some View {
        Label(label, systemImage: icon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14))
            .clipShape(Capsule())
            .lineLimit(1)
    }
}

struct SubchatWindowRequest: Codable, Hashable {
    let windowID: UUID
    let parentMessageID: UUID
}

/// Native resizable, minimizable, and maximizable macOS window for a threaded Sub-Conversation.
/// Closing this window returns focus to the main chat while allowing any active sub-chat work to keep running in the background.
struct SubConversationWindowView: View {
    let parentMessageID: UUID
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var voice: VoiceController
    @ObservedObject var externalAPIs: ExternalAPISettingsStore
    @ObservedObject var mcpStore: MCPSettingsStore
    var onReturnToMain: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var showParentFull = false

    private var parentMessage: ChatMessageItem? {
        viewModel.subchatParent(for: parentMessageID)
    }

    private var subMessages: [ChatMessageItem] {
        viewModel.subchatMessages(for: parentMessageID)
    }

    private var isThisSubchatRunning: Bool {
        viewModel.isSubchatGenerating && viewModel.runningSubchatParentID == parentMessageID
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sub-Conversation")
                        .font(.headline)
                    Text("Scoped to this response • Full context: \(viewModel.contextTurnCount) main messages")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()

                // Compact model switcher inside sub-conversation
                Menu {
                    Section("Local Models (Metal)") {
                        ForEach(viewModel.availableModels, id: \.self) { url in
                            Button(url.lastPathComponent) {
                                viewModel.selectModel(.local(url))
                            }
                        }
                    }
                    Section("Cloud APIs") {
                        ForEach(ExternalAPIProvider.allCases) { provider in
                            Menu(provider.displayName) {
                                ForEach(provider.suggestedModels, id: \.self) { m in
                                    Button(m) {
                                        viewModel.selectCloudModel(provider: provider, model: m)
                                    }
                                }
                            }
                        }
                    }
                    if !mcpStore.servers.isEmpty {
                        Section("External MCP Servers") {
                            ForEach(mcpStore.servers) { srv in
                                Button(srv.name) {
                                    viewModel.selectMCPModel(serverID: srv.id)
                                }
                            }
                        }
                    }
                    Section("Antigravity CLI (agy)") {
                        ForEach(viewModel.agyModels.prefix(6)) { opt in
                            Button(opt.displayName) {
                                viewModel.selectAgyCLI(model: opt.id)
                            }
                        }
                    }
                } label: {
                    Label(viewModel.activeModelDisplayName, systemImage: "cpu")
                        .font(.caption)
                        .lineLimit(1)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .frame(maxWidth: 210)
                .help("Switch model for this sub-conversation (keeps full context)")

                if !subMessages.isEmpty {
                    Button {
                        viewModel.promoteSubchatToMain(for: parentMessageID)
                        onReturnToMain()
                        dismiss()
                    } label: {
                        Label("Add Recap to Main", systemImage: "arrow.uturn.left.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Insert a summary of this sub-conversation into the main chat")

                    Button(role: .destructive) {
                        viewModel.clearSubchat(for: parentMessageID)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Clear this sub-conversation")
                }

                Button("Return to Main") {
                    viewModel.dismissSubchatWindow(for: parentMessageID)
                    onReturnToMain()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Close this window and return to the main chat (any running task continues in the background)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            // Anchored parent response
            if let parent = parentMessage {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label("Anchored Response", systemImage: "pin.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        if let m = parent.modelLabel, !m.isEmpty {
                            Text(m)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(showParentFull ? "Collapse" : "Expand") {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showParentFull.toggle()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                    }

                    ScrollView {
                        MarkdownReply(content: parent.content, size: NSFont.preferredFont(forTextStyle: .caption1).pointSize)
                            .equatable()
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxHeight: showParentFull ? 200 : 68)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.06))

                Divider()
            }

            // Sub-conversation messages
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if subMessages.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "text.bubble")
                                    .font(.system(size: 30))
                                    .foregroundStyle(.secondary)
                                Text("Ask a follow-up about this response")
                                    .font(.subheadline.weight(.semibold))
                                Text("The AI sees the entire main conversation plus this anchored response. You can minimize, maximize, or close this window anytime — active tasks keep running in the background.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: 440)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 56)
                        } else {
                            ForEach(subMessages) { subMsg in
                                let isStreamingSub = isThisSubchatRunning && subMsg.id == subMessages.last?.id
                                MessageBubble(
                                    item: subMsg,
                                    isStreaming: isStreamingSub,
                                    onSpeak: { text in voice.speakText(text) }
                                )
                                .id(subMsg.id)
                            }
                        }
                    }
                    .padding(16)
                }
                .onChange(of: subMessages.count) {
                    if let last = subMessages.last {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: subMessages.last?.content) {
                    if let last = subMessages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            if let approval = viewModel.pendingApproval {
                Divider()
                ToolApprovalBanner(
                    approval: approval,
                    onAllow: { viewModel.resolveApproval(.allow) },
                    onAlwaysAllow: { viewModel.approveAlways() },
                    onDeny: { viewModel.resolveApproval(.deny) }
                )
            }

            Divider()

            // Sub-conversation input bar
            HStack(spacing: 8) {
                TextField("Ask a follow-up inside this sub-conversation…", text: $viewModel.subchatInputText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        viewModel.sendSubchatMessage(for: parentMessageID)
                    }
                    .disabled(viewModel.isSubchatGenerating || viewModel.isLoadingModel)

                if viewModel.isSubchatGenerating {
                    Button {
                        viewModel.stopSubchatGenerating()
                    } label: {
                        Label("Stop", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        viewModel.sendSubchatMessage(for: parentMessageID)
                    } label: {
                        Label("Send", systemImage: "paperplane.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        viewModel.subchatInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || viewModel.isLoadingModel
                            || viewModel.isGenerating
                    )
                }
            }
            .padding(12)
            .background(.bar)
        }
        .frame(minWidth: 540, minHeight: 440)
        .onAppear {
            viewModel.activeSubchatParentID = parentMessageID
        }
        .onDisappear {
            // Keep any running sub-chat task going in the background and return focus to main chat!
            viewModel.dismissSubchatWindow(for: parentMessageID)
            onReturnToMain()
        }
    }
}
