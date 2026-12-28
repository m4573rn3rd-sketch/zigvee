import AppKit
import SwiftUI

/// Shows and controls the shared JEPA world model and hot-loaded modules (LLM → World Model & Hot Modules…, ⇧⌘J).
@MainActor
final class RuntimeWindowModel: ObservableObject {
    struct Module: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let version: String
        let calls: Int
    }

    @Published var jepaEnabled = true
    @Published var trainingSteps = 0
    @Published var episodes = 0
    @Published var modules: [Module] = []
    @Published var issues: [String] = []
    @Published var message = ""
    @Published var isBusy = false
    @Published var moduleName = ""

    /// Runs off the main thread: compiling a module or training can take several seconds.
    func perform(databaseURL: URL, _ work: @escaping @Sendable (ZigveeRuntime) throws -> String) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (String, [String: Any]) in
                guard let runtime = ZigveeRuntime.existing(databaseURL: databaseURL) ?? ZigveeRuntime.activate(databaseURL: databaseURL) else {
                    return ("Could not open zigvee.db.", [:])
                }
                let text: String
                do { text = try work(runtime) } catch { text = error.localizedDescription }
                return (text, runtime.summary())
            }.value
            message = result.0
            apply(result.1)
            isBusy = false
        }
    }

    func refresh(databaseURL: URL) { perform(databaseURL: databaseURL) { _ in "" } }

    private func apply(_ info: [String: Any]) {
        jepaEnabled = (info["jepa_enabled"] as? Bool) ?? true
        trainingSteps = (info["training_steps"] as? Int) ?? 0
        episodes = (info["memory_episodes"] as? Int) ?? 0
        issues = (info["module_issues"] as? [String]) ?? []
        modules = ((info["modules"] as? [[String: Any]]) ?? []).map { entry in
            let current = (entry["current"] as? [String: Any]) ?? [:]
            return Module(name: (entry["name"] as? String) ?? "", version: (current["version"] as? String) ?? "",
                          calls: (current["total_calls"] as? Int) ?? 0)
        }
    }
}

struct RuntimeWindowView: View {
    let databaseURL: URL
    @StateObject private var model = RuntimeWindowModel()

    var body: some View {
        Form {
            Section("JEPA world model") {
                Toggle("Use JEPA in chat, search and tools", isOn: Binding(
                    get: { model.jepaEnabled },
                    set: { enabled in
                        model.perform(databaseURL: databaseURL) { runtime in
                            runtime.jepaEnabled = enabled
                            return ""
                        }
                    }
                ))
                LabeledContent("Training steps", value: "\(model.trainingSteps)")
                LabeledContent("Recorded episodes", value: "\(model.episodes)")
                Button("Learn from Episodes") {
                    model.perform(databaseURL: databaseURL) { ZigveeRuntime.learnText(try $0.jepa.learnFromEpisodes()) }
                }
            }

            Section {
                if model.modules.isEmpty {
                    Text("No hot modules loaded.").foregroundStyle(.secondary)
                }
                ForEach(model.modules) { module in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(module.name)
                            Text("Version \(module.version), \(module.calls) calls").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove") {
                            model.perform(databaseURL: databaseURL) { runtime in
                                _ = try runtime.hotSwap.moduleManager.unloadModule(name: module.name)
                                return "Removed \(module.name)."
                            }
                        }
                    }
                }
                ForEach(model.issues, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
                HStack {
                    TextField("Module name", text: $model.moduleName, prompt: Text("tool_weather"))
                    Button("Load File…", action: chooseFile)
                        .disabled(model.moduleName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("Hot modules")
            } footer: {
                Text("Modules run inside Zigvee with your permissions and load again at startup. Only load code you trust. Names: tool_<name>, hook_chat, hook_rag.")
            }

            if !model.message.isEmpty { Text(model.message).textSelection(.enabled) }
        }
        .formStyle(.grouped)
        .disabled(model.isBusy)
        .overlay { if model.isBusy { ProgressView() } }
        .onAppear { model.refresh(databaseURL: databaseURL) }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose a Swift source file or a compiled .dylib"
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let name = model.moduleName.trimmingCharacters(in: .whitespaces)
        model.perform(databaseURL: databaseURL) { runtime in
            _ = try runtime.loadModule(name: name, file: url)
            return "Loaded \(name)."
        }
    }
}
