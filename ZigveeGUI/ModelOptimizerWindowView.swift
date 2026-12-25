import AppKit
import SwiftUI

/// Native macOS SwiftUI studio window opened via **LLM → Model Optimizer & RAG…** (`⇧⌘O`).
/// Provides: (1) GGUF Inspector & Hardware Fit + Pure-Swift F16/Q8_0 Quantizer & Pruner,
/// (2) Local Speed Benchmarker persisted in `zigvee.db`, and
/// (3) Instant SQLite FTS5 Local RAG Search across chats, Markdown memory, and local folders.
@MainActor
final class ModelOptimizerViewModel: ObservableObject {
    @Published var availableModels: [URL] = []
    @Published var selectedModelURL: URL? = nil
    @Published var inspection: GGUFInspectionReport? = nil
    @Published var inspectError: String? = nil

    @Published var targetFormat: ModelQuantizationFormat = .q8_0
    @Published var prunePercent: Double = 0
    @Published var isOptimizing: Bool = false
    @Published var optimizeProgress: Double = 0
    @Published var optimizeStage: String = ""
    @Published var lastOptimization: ModelOptimizationResult? = nil
    @Published var optimizeError: String? = nil

    @Published var isBenchmarking: Bool = false
    @Published var benchmarkCtx: Int = 4096
    @Published var benchmarks: [ModelBenchmarkRecord] = []
    @Published var benchmarkError: String? = nil

    @Published var ragQuery: String = ""
    @Published var ragSourceFilter: String = "all"
    @Published var ragHits: [RAGSearchHit] = []
    @Published var ragDocsCount: Int = 0
    @Published var ragChunksCount: Int = 0
    @Published var ragFTS5Available: Bool = true
    @Published var ragStatusMessage: String = ""
    @Published var isIndexingRAG: Bool = false

    func refreshAll() {
        let dir = StorageLocations.directory(for: .llmModels)
        let models = ModelStore.listGGUFModels(in: dir)
        availableModels = models
        if selectedModelURL == nil || !models.contains(selectedModelURL!) {
            selectedModelURL = models.first
        }
        if let sel = selectedModelURL {
            inspectSelectedModel(sel)
        }
        refreshBenchmarks()
        refreshRAGStats()
    }

    func pickCustomGGUF() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Select a .gguf model file to inspect, quantize, or benchmark"
        if panel.runModal() == .OK, let url = panel.url {
            if !availableModels.contains(url) {
                availableModels.insert(url, at: 0)
            }
            selectedModelURL = url
            inspectSelectedModel(url)
        }
    }

    func inspectSelectedModel(_ url: URL) {
        inspectError = nil
        do {
            inspection = try GGUFInspector.inspect(url: url)
            if let rec = inspection?.recommendedCtxSize {
                benchmarkCtx = min(rec, 4096)
            }
        } catch {
            inspection = nil
            inspectError = error.localizedDescription
        }
    }

    func runOptimization(onComplete: @escaping () -> Void) {
        guard let inputURL = selectedModelURL else { return }
        let format = targetFormat
        let prune = Float(prunePercent / 100.0)
        isOptimizing = true
        optimizeProgress = 0.05
        optimizeStage = "Starting optimization…"
        optimizeError = nil
        lastOptimization = nil

        Task.detached(priority: .userInitiated) {
            do {
                let result = try GGUFOptimizer.optimize(
                    inputURL: inputURL,
                    outputURL: nil,
                    format: format,
                    pruneRatio: prune
                ) { frac, stage in
                    Task { @MainActor in
                        self.optimizeProgress = frac
                        self.optimizeStage = stage
                    }
                }
                await MainActor.run {
                    self.lastOptimization = result
                    self.isOptimizing = false
                    self.optimizeProgress = 1.0
                    self.optimizeStage = "Saved \(URL(fileURLWithPath: result.outputPath).lastPathComponent)"
                    self.refreshAll()
                    onComplete()
                }
            } catch {
                await MainActor.run {
                    self.optimizeError = error.localizedDescription
                    self.isOptimizing = false
                }
            }
        }
    }

    func runBenchmark() {
        guard let url = selectedModelURL else { return }
        let ctx = benchmarkCtx
        isBenchmarking = true
        benchmarkError = nil
        Task {
            do {
                _ = try await ModelBenchmarker.runLocalBenchmark(modelURL: url, ctxSize: ctx)
                refreshBenchmarks()
            } catch {
                benchmarkError = error.localizedDescription
            }
            isBenchmarking = false
        }
    }

    func refreshBenchmarks() {
        let db = try? ZigveeDatabase.shared()
        benchmarks = db?.listModelBenchmarks(limit: 40) ?? []
    }

    func refreshRAGStats() {
        guard let db = try? ZigveeDatabase.shared() else { return }
        let s = db.ragStats()
        ragDocsCount = s.documents
        ragChunksCount = s.chunks
        ragFTS5Available = s.fts5Available
    }

    func syncRAGDatabaseAndOptionalFolder(pickFolder: Bool) {
        var folders: [URL] = []
        if pickFolder {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            panel.message = "Choose a folder or file to index into zigvee.db FTS5 RAG"
            guard panel.runModal() == .OK else { return }
            folders = panel.urls
        }
        isIndexingRAG = true
        ragStatusMessage = "Indexing into zigvee.db FTS5…"
        Task.detached(priority: .userInitiated) {
            do {
                let db = try ZigveeDatabase.shared()
                let summary = try LocalRAG.rebuildIndex(database: db, folders: folders)
                await MainActor.run {
                    self.ragDocsCount = summary.totalDocuments
                    self.ragChunksCount = summary.totalChunks
                    self.ragFTS5Available = summary.fts5Available
                    self.ragStatusMessage = "Indexed \(summary.memoryNotesIndexed) memory notes, \(summary.conversationsIndexed) chats, \(summary.filesIndexed) files (\(summary.totalChunks) chunks)."
                    self.isIndexingRAG = false
                    if !self.ragQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.runRAGSearch()
                    }
                }
            } catch {
                await MainActor.run {
                    self.ragStatusMessage = "Index error: \(error.localizedDescription)"
                    self.isIndexingRAG = false
                }
            }
        }
    }

    func runRAGSearch() {
        let q = ragQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            ragHits = []
            return
        }
        guard let db = try? ZigveeDatabase.shared() else { return }
        let filter: String? = ragSourceFilter == "all" ? nil : ragSourceFilter
        ragHits = LocalRAG.search(query: q, database: db, sourceType: filter, limit: 15)
        refreshRAGStats()
    }
}

struct ModelOptimizerWindowView: View {
    @ObservedObject var chatViewModel: ChatViewModel
    @StateObject private var vm = ModelOptimizerViewModel()
    @State private var selectedTab: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI Model Optimizer & Local RAG")
                        .font(.title3.weight(.semibold))
                    Text("GGUF Inspector • Pure-Swift F16/Q8_0 Quantizer & Pruner • Benchmarks • SQLite FTS5 Search (zigvee.db)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $selectedTab) {
                    Text("Inspect & Optimize").tag(0)
                    Text("Benchmarks").tag(1)
                    Text("Local RAG (FTS5)").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 380)
            }
            .padding(14)
            .background(.bar)

            Divider()

            switch selectedTab {
            case 0: inspectAndOptimizeTab
            case 1: benchmarksTab
            default: ragSearchTab
            }
        }
        .onAppear { vm.refreshAll() }
    }

    private var modelPickerRow: some View {
        HStack(spacing: 8) {
            Text("Model")
                .font(.caption.weight(.semibold))
                .frame(width: 60, alignment: .leading)
            Picker("Model", selection: $vm.selectedModelURL) {
                ForEach(vm.availableModels, id: \.self) { url in
                    Text(url.lastPathComponent).tag(Optional(url))
                }
            }
            .labelsHidden()
            .onChange(of: vm.selectedModelURL) { _, newURL in
                if let newURL { vm.inspectSelectedModel(newURL) }
            }
            Button("Choose .gguf…") { vm.pickCustomGGUF() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button { vm.refreshAll() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Refresh models")
        }
    }

    private var inspectAndOptimizeTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Select GGUF Model") {
                    modelPickerRow.padding(6)
                }

                if let err = vm.inspectError {
                    Text(err).foregroundStyle(.red).font(.caption)
                }

                if let r = vm.inspection {
                    GroupBox("GGUF Architecture & Hardware Fit") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label(r.fitRating, systemImage: r.fitRating == "Optimal" ? "checkmark.seal.fill" : (r.fitRating == "Tight" ? "exclamationmark.triangle.fill" : "xmark.octagon.fill"))
                                    .font(.headline)
                                    .foregroundStyle(r.fitRating == "Optimal" ? .green : (r.fitRating == "Tight" ? .orange : .red))
                                Spacer()
                                Text(String(format: "%.1f MB • %@ • %d tensors", Double(r.fileSizeBytes) / (1024 * 1024), r.dominantQuantType, r.tensorCount))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(r.recommendationNote)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Divider()
                            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                                GridRow {
                                    Text("Architecture").font(.caption).foregroundStyle(.secondary)
                                    Text("\(r.architecture) (GGUF v\(r.ggufVersion))").font(.caption.monospaced())
                                    Text("Parameters").font(.caption).foregroundStyle(.secondary)
                                    Text(formatParams(r.totalParameters)).font(.caption.monospaced())
                                }
                                GridRow {
                                    Text("Layers / Embd").font(.caption).foregroundStyle(.secondary)
                                    Text("\(r.blockCount) layers • \(r.embeddingLength) embd").font(.caption.monospaced())
                                    Text("Heads / Max Ctx").font(.caption).foregroundStyle(.secondary)
                                    Text("\(r.headCount)/\(r.headCountKV) • \(r.contextLength) ctx").font(.caption.monospaced())
                                }
                                GridRow {
                                    Text("Est. RAM @ 4K").font(.caption).foregroundStyle(.secondary)
                                    Text(String(format: "%.2f GB / %.1f GB host", Double(r.estimatedTotalRAMBytes) / 1_073_741_824.0, Double(r.hostRAMBytes) / 1_073_741_824.0)).font(.caption.monospaced())
                                    Text("Auto-Tuned").font(.caption).foregroundStyle(.secondary)
                                    Text("--ctx-size \(r.recommendedCtxSize) • threads \(r.recommendedThreads) • gpu \(r.recommendedGPULayers)").font(.caption.monospaced())
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                GroupBox("Quantize & Prune Model") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Target Format").font(.caption).frame(width: 100, alignment: .leading)
                            Picker("Format", selection: $vm.targetFormat) {
                                ForEach(ModelQuantizationFormat.allCases) { fmt in
                                    Text(fmt.displayName).tag(fmt)
                                }
                            }
                            .labelsHidden()
                            .disabled(vm.isOptimizing)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Magnitude Weight Pruning").font(.caption)
                                Spacer()
                                Text(String(format: "%.0f%%", vm.prunePercent))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $vm.prunePercent, in: 0...40, step: 5)
                                .disabled(vm.isOptimizing)
                        }

                        HStack {
                            Button {
                                vm.runOptimization { chatViewModel.refreshModels() }
                            } label: {
                                Label(vm.isOptimizing ? "Optimizing…" : "Optimize & Export .gguf", systemImage: "wand.and.stars")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.selectedModelURL == nil || vm.isOptimizing)

                            if vm.isOptimizing {
                                ProgressView(value: vm.optimizeProgress)
                                    .frame(maxWidth: 240)
                                Text(vm.optimizeStage)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        if let err = vm.optimizeError {
                            Text(err).font(.caption).foregroundStyle(.red)
                        }

                        if let res = vm.lastOptimization {
                            let origMB = Double(res.originalBytes) / (1024 * 1024)
                            let optMB = Double(res.optimizedBytes) / (1024 * 1024)
                            let pct = res.originalBytes > 0 ? (1.0 - Double(res.optimizedBytes) / Double(res.originalBytes)) * 100.0 : 0
                            Text(String(format: "Saved %@ — %.2f MB → %.2f MB (%.1f%% smaller, %.2f×, %lld weights pruned in %.2fs)",
                                        URL(fileURLWithPath: res.outputPath).lastPathComponent, origMB, optMB, pct, res.compressionRatio, res.weightsPruned, res.elapsedSeconds))
                                .font(.caption.monospaced())
                                .foregroundStyle(.green)
                        }
                    }
                    .padding(6)
                }
            }
            .padding(14)
        }
    }

    private var benchmarksTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Run Local Speed Benchmark (saved in zigvee.db)") {
                VStack(alignment: .leading, spacing: 10) {
                    modelPickerRow
                    HStack(spacing: 12) {
                        Text("Context").font(.caption).frame(width: 60, alignment: .leading)
                        Picker("Context", selection: $vm.benchmarkCtx) {
                            Text("1024").tag(1024)
                            Text("2048").tag(2048)
                            Text("4096").tag(4096)
                            Text("8192").tag(8192)
                        }
                        .labelsHidden()
                        .frame(width: 100)
                        Button {
                            vm.runBenchmark()
                        } label: {
                            Label(vm.isBenchmarking ? "Benchmarking…" : "Run Benchmark", systemImage: "speedometer")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.selectedModelURL == nil || vm.isBenchmarking)
                        if vm.isBenchmarking { ProgressView().controlSize(.small) }
                        Spacer()
                    }
                    if let err = vm.benchmarkError {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }
                }
                .padding(6)
            }

            GroupBox("Saved Benchmark History (\(vm.benchmarks.count) runs in zigvee.db)") {
                if vm.benchmarks.isEmpty {
                    Text("No benchmarks yet. Select a local GGUF model and click Run Benchmark.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    List(vm.benchmarks) { b in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(b.modelName).font(.subheadline.weight(.semibold))
                                Text("\(b.quantType) • ctx \(b.ctxSize) • \(String(b.createdAt.prefix(19)))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(String(format: "%.1f tok/s gen • %.1f tok/s prompt", b.genTokPerSec, b.promptTokPerSec))
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.green)
                                Text(String(format: "TTFT %.0f ms • %.2fs", b.ttftMs, b.elapsedSeconds))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
    }

    private var ragSearchTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("SQLite FTS5 Local Knowledge Base (zigvee.db)") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField("Search across chats, Markdown memory, and indexed files…", text: $vm.ragQuery)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { vm.runRAGSearch() }

                        Picker("Source", selection: $vm.ragSourceFilter) {
                            Text("All").tag("all")
                            Text("Memory").tag("memory")
                            Text("Chats").tag("chat")
                            Text("Files").tag("file")
                        }
                        .labelsHidden()
                        .frame(width: 96)
                        .onChange(of: vm.ragSourceFilter) { _, _ in vm.runRAGSearch() }

                        Button("Search") { vm.runRAGSearch() }
                            .buttonStyle(.borderedProminent)
                    }

                    HStack(spacing: 10) {
                        Text("Indexed: \(vm.ragDocsCount) docs / \(vm.ragChunksCount) chunks • Engine: \(vm.ragFTS5Available ? "SQLite FTS5 BM25" : "LIKE Fallback")")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Sync Chats & Memory") {
                            vm.syncRAGDatabaseAndOptionalFolder(pickFolder: false)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(vm.isIndexingRAG)

                        Button("Index Folder…") {
                            vm.syncRAGDatabaseAndOptionalFolder(pickFolder: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(vm.isIndexingRAG)
                    }

                    if !vm.ragStatusMessage.isEmpty {
                        Text(vm.ragStatusMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(6)
            }

            GroupBox("Results (\(vm.ragHits.count))") {
                if vm.ragHits.isEmpty {
                    Text(vm.ragQuery.isEmpty ? "Enter keywords above to search zigvee.db using SQLite FTS5 BM25." : "No matching chunks found.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(vm.ragHits) { hit in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(hit.sourceType.uppercased())
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.15))
                                    .clipShape(Capsule())
                                Text(hit.title).font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(String(format: "score %.2f", hit.score))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(hit.snippet)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(4)
                            Text(hit.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .padding(14)
    }

    private func formatParams(_ n: Int64) -> String {
        if n >= 1_000_000_000 { return String(format: "%.2fB", Double(n) / 1e9) }
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1e6) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1e3) }
        return "\(n)"
    }
}
