import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Buttons above the message box: lookups in your papers and on the internet, "You decide", and earlier files.
struct AssistBar: View {
    @ObservedObject var viewModel: ChatViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 6) {
            chip("My papers: \(viewModel.libraryMode.label)", icon: "books.vertical", isOn: viewModel.libraryMode != .off) { viewModel.libraryMode = viewModel.libraryMode.next }
                .help("Auto: use your papers when they fit the question. On: always look. Off: never.")
            chip("Internet: \(viewModel.webMode.label)", icon: "globe", isOn: viewModel.webMode != .off) { viewModel.webMode = viewModel.webMode.next }
                .help("Auto: search when a question needs current information. On: always search. Off: never. Only your question is sent.")
            chip("You decide: \(viewModel.youDecide ? "On" : "Off")", icon: "person.crop.circle.badge.checkmark", isOn: viewModel.youDecide) { viewModel.youDecide.toggle() }
                .help("The AI offers drafts and options and leaves big decisions to you.")
            Menu {
                let files = viewModel.pastFiles
                if files.isEmpty { Text("No files in saved chats yet") }
                ForEach(files) { file in
                    Button("\(file.name) — \(file.chat)") { viewModel.attachPastFile(file) }
                }
            } label: {
                Label("Earlier File", systemImage: "clock.arrow.circlepath").font(.caption)
            }
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .fixedSize()
            .help("Attach a file from an earlier chat")
            Button { openWindow(id: "papers") } label: { Image(systemName: "plus.rectangle.on.folder").font(.caption) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Add or remove papers")
            Spacer(minLength: 0)
        }
        .disabled(viewModel.activeSelection == .agyCLI)
    }

    private func chip(_ title: String, icon: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background((isOn ? Color.accentColor : Color.secondary).opacity(isOn ? 0.18 : 0.10))
                .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// The papers and web pages an answer used.
struct SourcesView: View {
    let sources: [ChatAssist.Source]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(sources, id: \.number) { source in
                HStack(spacing: 4) {
                    Image(systemName: source.kind == "paper" ? "doc.text" : source.kind == "web" ? "globe" : "info.circle")
                    if let url = URL(string: source.link), ["http", "https"].contains(url.scheme ?? "") {
                        Link("[\(source.number)] \(source.title)", destination: url)
                    } else {
                        Text(source.kind == "note" ? source.title : "[\(source.number)] \(source.title)")
                    }
                }
                .lineLimit(1)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
}

/// Lets the reasoning model take over for analysis.
struct ReasoningModelPicker: View {
    @ObservedObject var viewModel: ChatViewModel

    var body: some View {
        Toggle("Use a Reasoning Model for Analysis", isOn: $viewModel.autoModel)
            .font(.caption)
        if viewModel.autoModel {
            Picker("Model", selection: $viewModel.reasoningModelKey) {
                Text("Pick one…").tag("")
                ForEach(viewModel.reasoningChoices, id: \.key) { Text($0.name).tag($0.key) }
            }
            .font(.caption)
            Text("Everyday questions use the model you picked. Analysis, long questions and attached documents switch to this one.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

struct PapersWindowView: View {
    let database: ZigveeDatabase?
    @State private var papers: [String] = []
    @State private var passages: [String: Int] = [:]
    @State private var status = ""
    @State private var isBusy = false
    @State private var meaningReady = MeaningModel.isReady

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("My Papers").font(.title2.weight(.semibold))
                Spacer()
                if isBusy { ProgressView().controlSize(.small) }
                Button("Add Papers…", action: pick).buttonStyle(.borderedProminent).disabled(isBusy || database == nil)
            }
            Text("Add PDF, Word and text files to ask questions about. Their text is kept on this Mac. If you chat with a cloud model, the passages that fit your question are sent to it.")
                .font(.callout)
                .foregroundStyle(.secondary)
            GroupBox {
                HStack {
                    VStack(alignment: .leading) {
                        Text("Search by Meaning").font(.headline)
                        Text(meaningReady ? "On. Finds passages that say the same thing in other words." : "Needs a small model (25 MB, downloaded once from Hugging Face). Without it, papers are searched by words.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !meaningReady { Button("Download") { run("Downloading…") { _ in try MeaningModel.download(); return [] } }.disabled(isBusy) }
                }
                .padding(4)
            }
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            List {
                ForEach(papers, id: \.self) { title in
                    HStack {
                        Label(title, systemImage: "doc.text")
                        Spacer()
                        Text("\(passages[title] ?? 0) passage\(passages[title] == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                        Button(role: .destructive) { run("Removing…") { try PaperLibrary.remove(title: title, database: $0); return [] } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .disabled(isBusy)
                            .help("Remove from My Papers. The file itself is not deleted.")
                    }
                }
            }
            .overlay { if papers.isEmpty { Text("No papers yet. Drop files here or press Add Papers.").foregroundStyle(.secondary) } }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 380)
        .onAppear(perform: reload)
        .dropDestination(for: URL.self) { urls, _ in
            guard !isBusy, database != nil else { return false }
            add(urls)
            return true
        }
    }

    private func reload() {
        let rows = database.map { PaperLibrary.list(database: $0) } ?? []
        papers = rows.compactMap { $0["title"] as? String }
        passages = Dictionary(rows.compactMap { row in (row["title"] as? String).map { ($0, (row["passages"] as? Int) ?? 0) } }, uniquingKeysWith: { first, _ in first })
        meaningReady = MeaningModel.isReady
        if database == nil { status = "The Zigvee database could not be opened." }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.title = "Add Papers (PDF, Word, Text)"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { add(panel.urls) }
    }

    private func add(_ urls: [URL]) {
        run("Reading \(urls.count) \(urls.count == 1 ? "file" : "files")…") { database in
            var problems: [String] = []
            for url in urls {
                do {
                    let size = (try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
                    guard size <= DocumentText.maxFileBytes else { throw DocumentText.ReadError(message: "\(url.lastPathComponent) is larger than 40 MB.") }
                    try PaperLibrary.add(name: url.lastPathComponent, data: Data(contentsOf: url), path: url.path, database: database)
                } catch { problems.append(error.localizedDescription) }
            }
            return problems
        }
    }

    /// Does the work off the main thread, then makes meaning vectors for anything new.
    private func run(_ text: String, _ work: @escaping @Sendable (ZigveeDatabase) throws -> [String]) {
        guard let database else { return }
        isBusy = true
        status = text
        Task {
            let problem = await Task.detached(priority: .userInitiated) { () -> String in
                do { return try work(database).joined(separator: " ") } catch { return error.localizedDescription }
            }.value
            reload()
            status = meaningReady && problem.isEmpty ? "Preparing search by meaning…" : problem
            if meaningReady { _ = await Task.detached(priority: .utility) { PaperLibrary.prepareMeanings(database: database) }.value }
            status = problem
            isBusy = false
        }
    }
}

struct FlyerWindowView: View {
    @State private var title = ""
    @State private var text = ""
    @State private var contact = ""
    @State private var color = Color(red: 0.18, green: 0.5, blue: 0.93)
    @State private var picture: URL?
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Flyer").font(.title2.weight(.semibold))
            TextField("Title", text: $title, prompt: Text("Yard Sale"))
            Text("What, when and where").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                .accessibilityLabel("Text")
            TextField("Contact line", text: $contact, prompt: Text("Phone, email or website"))
            HStack {
                ColorPicker("Color", selection: $color, supportsOpacity: false)
                Spacer()
                Button(picture.map { "Picture: \($0.lastPathComponent)" } ?? "Add Picture…", action: pickPicture)
                if picture != nil { Button("Remove") { picture = nil } }
            }
            HStack {
                Text(status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Save as PDF…", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(16)
        .frame(minWidth: 460, minHeight: 380)
    }

    private func pickPicture() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK { picture = panel.url }
    }

    private func save() {
        do {
            var jpeg: Data?
            if let picture {
                guard let image = NSImage(contentsOf: picture), let made = Self.jpeg(image) else { throw DocumentText.ReadError(message: "That picture could not be opened.") }
                jpeg = made
            }
            let rgb = NSColor(color).usingColorSpace(.sRGB) ?? .systemBlue
            let hex = String(format: "#%02X%02X%02X", Int(rgb.redComponent * 255), Int(rgb.greenComponent * 255), Int(rgb.blueComponent * 255))
            let made = try ZigveePDF.flyer(title: title, body: text, footer: contact, colorHex: hex, picture: jpeg)
            status = try ChatViewModel.savePDF(made.data, missing: made.missing, name: title) ?? status
        } catch { status = error.localizedDescription }
    }

    /// At most 1600 px, on white, as JPEG.
    private static func jpeg(_ image: NSImage) -> Data? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = min(1, 1600 / Double(max(source.width, source.height)))
        let width = max(1, Int(Double(source.width) * scale)), height = max(1, Int(Double(source.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(area)
        context.interpolationQuality = .high
        context.draw(source, in: area)
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.85]) }
    }
}

// MARK: - Chat model additions

/// A text file attached in a saved chat.
struct PastFile: Identifiable {
    let id = UUID()
    let name: String, text: String, chat: String
}

extension ChatViewModel {
    /// Newest chats first, each file once.
    var pastFiles: [PastFile] {
        var out: [PastFile] = [], seen = Set<String>()
        for session in savedSessions.sorted(by: { $0.updatedAt > $1.updatedAt }) where out.count < 40 {
            for message in session.messages.reversed() where message.role == .user {
                for file in ChatAssist.attachedFiles(in: message.contextContent ?? "") where seen.insert("\(file.name)|\(file.text.utf8.count)").inserted {
                    out.append(PastFile(name: file.name, text: file.text, chat: session.title))
                }
            }
        }
        return out
    }

    func attachPastFile(_ file: PastFile) {
        pendingAttachments.append(ChatAttachment(filename: file.name, fileExtension: (file.name as NSString).pathExtension.lowercased(), byteCount: file.text.utf8.count, originalPath: file.name, kind: .text(file.text)))
    }

    var reasoningChoices: [(key: String, name: String)] {
        availableModels.map { ("local:" + $0.path, $0.lastPathComponent) }
            + ExternalAPIProvider.allCases.filter { externalAPIs.hasKey(for: $0) }.map { ("external:" + $0.rawValue, $0.displayName) }
            + mcpStore.servers.map { ("mcp:" + $0.id.uuidString, $0.name) }
    }

    var reasoningSelection: ModelSelection? {
        guard reasoningChoices.contains(where: { $0.key == reasoningModelKey }), let colon = reasoningModelKey.firstIndex(of: ":") else { return nil }
        let value = String(reasoningModelKey[reasoningModelKey.index(after: colon)...])
        switch reasoningModelKey[..<colon] {
        case "local": return availableModels.first { $0.path == value }.map { .local($0) }
        case "external": return ExternalAPIProvider(rawValue: value).map { .external($0) }
        case "mcp": return UUID(uuidString: value).map { .mcp($0) }
        default: return nil
        }
    }

    /// Asks where to save. Returns a line to show, or nil if the user cancelled.
    static func savePDF(_ data: Data, missing: Int, name: String) throws -> String? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = name.replacingOccurrences(of: "[/:\\n]", with: "-", options: .regularExpression).prefix(60) + ".pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        try data.write(to: url, options: .atomic)
        return missing == 0 ? "Saved." : "Saved. \(missing) character\(missing == 1 ? "" : "s") (such as emoji or non-Latin letters) had to be replaced with \"?\"."
    }

    func saveChatAsPDF(messages items: [PersistedChatMessage], title: String) {
        let turns = items.compactMap { message -> ZigveePDF.Turn? in
            guard message.role == .user || message.role == .assistant, !message.content.isEmpty else { return nil }
            let names = ChatAssist.attachedFiles(in: message.contextContent ?? "").map { "\n[Attached file: \($0.name)]" }.joined()
            let sources = message.sources.filter { $0.kind != "note" }.map { "\n[\($0.number)] \($0.title)\($0.link.isEmpty ? "" : " - " + $0.link)" }.joined()
            return ZigveePDF.Turn(speaker: message.role == .user ? "You" : "Zigvee", text: message.content + names + sources)
        }
        guard !turns.isEmpty else { return }
        let made = ZigveePDF.chat(title: title, subtitle: Date().formatted(date: .long, time: .shortened), turns: turns)
        do {
            if let line = try Self.savePDF(made.data, missing: made.missing, name: title), made.missing > 0 {
                let alert = NSAlert()
                alert.messageText = "Chat Saved"
                alert.informativeText = line
                alert.runModal()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    func saveCurrentChatAsPDF() {
        persistCurrentSession()
        guard let session = savedSessions.first(where: { $0.id == currentSessionID }) else { return }
        saveChatAsPDF(messages: session.messages, title: session.title)
    }
}
