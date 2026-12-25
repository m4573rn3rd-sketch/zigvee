import AppKit
import SwiftUI

/// Dedicated native SwiftUI studio window opened via **Tools → LLM → Train Custom .gguf…** (`⇧⌘T`).
/// Trains a real Llama-architecture `.gguf` model in 100% pure Swift + Apple Accelerate BLAS
/// and exports a standard GGUF v3 file via `llama.xcframework`.
struct LLMTrainerWindowView: View {
    @ObservedObject var chatViewModel: ChatViewModel
    @StateObject private var trainer = GGUFTrainerViewModel()

    var body: some View {
        VStack(spacing: 0) {
            // Header bar
            HStack(spacing: 12) {
                Image(systemName: "cpu.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Swift .gguf Model Trainer")
                        .font(.title3.weight(.semibold))
                    Text("100% Native Swift + Accelerate BLAS • Exports standard Llama GGUF v3 loadable on Apple Silicon Metal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if trainer.isTraining {
                    Button(role: .destructive) {
                        trainer.stopTraining()
                    } label: {
                        Label("Stop & Save", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        trainer.startTraining { _ in
                            chatViewModel.refreshModels()
                        }
                    } label: {
                        Label("Start Training .gguf", systemImage: "play.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(trainer.datasetText.trimmingCharacters(in: .whitespacesAndNewlines).count < 32)
                }
            }
            .padding(14)
            .background(.bar)

            Divider()

            HSplitView {
                // Left Pane: Architecture, Hyperparameters & Training Dataset
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        GroupBox("Model Architecture & Output") {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Text("Model Name")
                                        .font(.caption)
                                        .frame(width: 92, alignment: .leading)
                                    TextField("my-custom-llama", text: $trainer.config.modelName)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption.monospaced())
                                        .disabled(trainer.isTraining)
                                }

                                HStack(spacing: 8) {
                                    Text("Size Preset")
                                        .font(.caption)
                                        .frame(width: 92, alignment: .leading)
                                    Picker("Preset", selection: $trainer.config.preset) {
                                        ForEach(GGUFModelPreset.allCases) { p in
                                            Text(p.label).tag(p)
                                        }
                                    }
                                    .labelsHidden()
                                    .disabled(trainer.isTraining)
                                }

                                HStack(spacing: 8) {
                                    Text("Context / Seq")
                                        .font(.caption)
                                        .frame(width: 92, alignment: .leading)
                                    Picker("Context", selection: $trainer.config.contextLength) {
                                        Text("128 ctx").tag(128)
                                        Text("256 ctx").tag(256)
                                        Text("512 ctx").tag(512)
                                    }
                                    .labelsHidden()
                                    .frame(width: 95)
                                    .disabled(trainer.isTraining)

                                    Picker("Seq", selection: $trainer.config.seqLen) {
                                        Text("32 tok").tag(32)
                                        Text("64 tok").tag(64)
                                        Text("128 tok").tag(128)
                                    }
                                    .labelsHidden()
                                    .frame(width: 95)
                                    .disabled(trainer.isTraining)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text("Training Steps")
                                            .font(.caption)
                                        Spacer()
                                        Text("\(trainer.config.steps) steps")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Slider(
                                        value: Binding(
                                            get: { Double(trainer.config.steps) },
                                            set: { trainer.config.steps = Int(($0 / 10).rounded()) * 10 }
                                        ),
                                        in: 20...500,
                                        step: 10
                                    )
                                    .disabled(trainer.isTraining)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text("Learning Rate")
                                            .font(.caption)
                                        Spacer()
                                        Text(String(format: "%.4f", trainer.config.learningRate))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Slider(
                                        value: Binding(
                                            get: { Double(trainer.config.learningRate) },
                                            set: { trainer.config.learningRate = Float($0) }
                                        ),
                                        in: 0.0005...0.01,
                                        step: 0.0005
                                    )
                                    .disabled(trainer.isTraining)
                                }

                                HStack(spacing: 8) {
                                    Text("Export Quant")
                                        .font(.caption)
                                        .frame(width: 92, alignment: .leading)
                                    Picker("Export Quant", selection: $trainer.config.exportQuantization) {
                                        Text("F32 (Full)").tag(ModelQuantizationFormat.f32)
                                        Text("F16 (2× smaller)").tag(ModelQuantizationFormat.f16)
                                        Text("Q8_0 (3.8× smaller)").tag(ModelQuantizationFormat.q8_0)
                                    }
                                    .labelsHidden()
                                    .disabled(trainer.isTraining)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text("Weight Pruning")
                                            .font(.caption)
                                        Spacer()
                                        Text(String(format: "%.0f%%", trainer.config.pruneRatio * 100))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Slider(
                                        value: Binding(
                                            get: { Double(trainer.config.pruneRatio) },
                                            set: { trainer.config.pruneRatio = Float($0) }
                                        ),
                                        in: 0.0...0.4,
                                        step: 0.05
                                    )
                                    .disabled(trainer.isTraining)
                                }

                                HStack(spacing: 8) {
                                    Text("Resume GGUF")
                                        .font(.caption)
                                        .frame(width: 92, alignment: .leading)
                                    Text(trainer.config.resumeFromGGUF?.lastPathComponent ?? "From scratch")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Button("Choose…") {
                                        trainer.pickResumeGGUF()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(trainer.isTraining)
                                    if trainer.config.resumeFromGGUF != nil {
                                        Button {
                                            trainer.config.resumeFromGGUF = nil
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(.secondary)
                                    }
                                }

                                Text("Output: \(trainer.config.outputURL.path)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(2)
                                    .textSelection(.enabled)
                            }
                            .padding(6)
                        }

                        GroupBox("Training Dataset (.txt, .md, .jsonl, Memory, or History)") {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Button {
                                        trainer.loadDatasetFile()
                                    } label: {
                                        Label("Import File…", systemImage: "doc.badge.plus")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(trainer.isTraining)

                                    Button {
                                        trainer.importFromMemoryStore(chatViewModel.memoryStore)
                                    } label: {
                                        Label("From Memory", systemImage: "doc.text")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(trainer.isTraining)

                                    Button {
                                        trainer.importFromHistory(chatViewModel.historyStore)
                                    } label: {
                                        Label("From Chats", systemImage: "clock")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(trainer.isTraining)

                                    Spacer()

                                    Text("\(trainer.datasetText.utf8.count) bytes")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }

                                TextEditor(text: $trainer.datasetText)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(minHeight: 220)
                                    .padding(4)
                                    .background(Color(nsColor: .controlBackgroundColor))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
                                    )
                                    .disabled(trainer.isTraining)
                            }
                            .padding(6)
                        }
                    }
                    .padding(14)
                }
                .frame(minWidth: 380, idealWidth: 440)

                // Right Pane: Live Loss Curve, Metrics, Preview & Load Button
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // Status & Progress
                        GroupBox("Training Progress") {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    if trainer.isTraining {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: trainer.lastResult != nil ? "checkmark.circle.fill" : "sparkles")
                                            .foregroundStyle(trainer.lastResult != nil ? .green : .accentColor)
                                    }
                                    Text(trainer.statusLine)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                }

                                if let err = trainer.errorMessage {
                                    Label(err, systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }

                                let lastStep = trainer.progressPoints.last?.step ?? 0
                                ProgressView(value: Double(lastStep), total: Double(max(1, trainer.config.steps)))

                                HStack(spacing: 12) {
                                    MetricPill(title: "Step", value: "\(lastStep)/\(trainer.config.steps)")
                                    MetricPill(
                                        title: "Loss",
                                        value: trainer.progressPoints.last.map { String(format: "%.4f", $0.loss) } ?? "—"
                                    )
                                    MetricPill(
                                        title: "Speed",
                                        value: trainer.progressPoints.last.map { String(format: "%.0f tok/s", $0.tokensPerSec) } ?? "—"
                                    )
                                }
                            }
                            .padding(6)
                        }

                        // Loss Curve Chart
                        GroupBox("Cross-Entropy Loss Curve") {
                            LossCurveChartView(points: trainer.progressPoints)
                                .frame(height: 165)
                                .padding(6)
                        }

                        // Live Sample Preview
                        GroupBox("Live Generation Preview") {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Text("Prompt")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("User: Hello!", text: $trainer.liveSamplePrompt)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption.monospaced())
                                        .disabled(trainer.isTraining)
                                }
                                Text(trainer.liveSampleText.isEmpty ? "Sample text generated by your custom model will appear here during training." : trainer.liveSampleText)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(trainer.liveSampleText.isEmpty ? .tertiary : .primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
                                    .padding(8)
                                    .background(Color(nsColor: .controlBackgroundColor))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .padding(6)
                        }

                        // Exported .gguf Action Card
                        if let result = trainer.lastResult {
                            GroupBox("Exported Custom .gguf Ready") {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(result.outputURL.lastPathComponent)
                                        .font(.subheadline.monospaced().weight(.semibold))
                                    Text("\(result.parameterCount.formatted()) params • \(ByteCountFormatter.string(fromByteCount: result.fileSizeBytes, countStyle: .file)) • Final loss \(String(format: "%.4f", result.finalLoss))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)

                                    HStack(spacing: 8) {
                                        Button {
                                            chatViewModel.refreshModels()
                                            chatViewModel.selectModel(.local(result.outputURL))
                                        } label: {
                                            Label("Load in Zigvee", systemImage: "bolt.fill")
                                        }
                                        .buttonStyle(.borderedProminent)

                                        Button {
                                            NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
                                        } label: {
                                            Label("Show in Finder", systemImage: "folder")
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                            }
                        }
                    }
                    .padding(14)
                }
                .frame(minWidth: 360, idealWidth: 440)
            }
        }
        .frame(minWidth: 820, minHeight: 580)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct MetricPill: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

private struct LossCurveChartView: View {
    let points: [TrainingProgressPoint]

    var body: some View {
        if points.count < 2 {
            VStack(spacing: 6) {
                Image(systemName: "chart.xyaxis.line")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
                Text("Start training to plot live cross-entropy loss.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let losses = points.map(\.loss)
            let minL = max(0, (losses.min() ?? 0) * 0.92)
            let maxL = max(minL + 0.1, (losses.max() ?? 5.5) * 1.05)

            ZStack(alignment: .topTrailing) {
                Canvas { context, size in
                    let w = size.width
                    let h = size.height
                    guard w > 10, h > 10 else { return }

                    // Subtle horizontal grid lines
                    for i in 0...3 {
                        let y = h * CGFloat(i) / 3.0
                        var grid = Path()
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: w, y: y))
                        context.stroke(grid, with: .color(.secondary.opacity(0.15)), lineWidth: 1)
                    }

                    // Loss curve path
                    var curve = Path()
                    for (idx, pt) in points.enumerated() {
                        let x = w * CGFloat(idx) / CGFloat(max(1, points.count - 1))
                        let norm = CGFloat((pt.loss - minL) / (maxL - minL))
                        let y = h * (1.0 - min(1.0, max(0.0, norm)))
                        if idx == 0 {
                            curve.move(to: CGPoint(x: x, y: y))
                        } else {
                            curve.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                    context.stroke(curve, with: .color(.accentColor), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                }

                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "Max %.2f", maxL))
                    Text(String(format: "Min %.2f", losses.min() ?? 0))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(4)
            }
        }
    }
}
