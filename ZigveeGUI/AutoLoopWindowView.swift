import AppKit
import SwiftUI

/// Tools → AutoLoop… (⇧⌘A): starts and stops this Mac's MCP server and shows the loop running on this Mac.
struct AutoLoopWindowView: View {
    let registry: AppWindowRegistry
    /// The chat window whose server is shown. Each window can own one, so follow whichever is running.
    @State private var owner: ChatViewModel

    init(registry: AppWindowRegistry) {
        self.registry = registry
        _owner = State(initialValue: registry.mcpServerOwner)
    }

    var body: some View {
        AutoLoopControls(viewModel: owner)
            .task {
                while !Task.isCancelled {
                    let current = registry.mcpServerOwner
                    if current !== owner { owner = current }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

private struct AutoLoopControls: View {
    @ObservedObject var viewModel: ChatViewModel
    @State private var status = AutoLoop.LoopStatus()
    @State private var message = ""

    private var address: String {
        let host = viewModel.mcpServerHost == "0.0.0.0" ? "127.0.0.1" : viewModel.mcpServerHost
        return "http://\(host):\(viewModel.mcpServerPortText)"
    }

    var body: some View {
        Form {
            Section {
                Toggle("MCP server", isOn: Binding(
                    get: { viewModel.mcpServerRunning },
                    set: { $0 ? viewModel.startBuiltInMCPServer() : viewModel.stopBuiltInMCPServer() }
                ))
                .toggleStyle(.switch)
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(viewModel.mcpServerRunning ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 8, height: 8)
                        Text(viewModel.mcpServerStatusMessage.isEmpty ? "Off" : viewModel.mcpServerStatusMessage)
                            .textSelection(.enabled)
                    }
                }
                Picker("Who can connect", selection: $viewModel.mcpServerHost) {
                    Text("Only this Mac").tag("127.0.0.1")
                    Text("Devices on my network").tag("0.0.0.0")
                }
                .disabled(viewModel.mcpServerRunning)
                TextField("Port", text: $viewModel.mcpServerPortText)
                    .disabled(viewModel.mcpServerRunning)
                SecureField("API key (optional)", text: $viewModel.mcpServerAPIKey)
                    .disabled(viewModel.mcpServerRunning)
                Button("Open Console in Browser") {
                    if let url = URL(string: address) { NSWorkspace.shared.open(url) }
                }
                .disabled(!viewModel.mcpServerRunning)
            } header: {
                Text("MCP server")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Off each time Zigvee opens. The console is where you add requests and approve ideas.")
                    if viewModel.mcpServerHost == "0.0.0.0", viewModel.mcpServerAPIKey.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("Without an API key, anyone on your network can use the server while it is on.")
                            .foregroundStyle(.orange)
                    }
                }
            }

            Section {
                LabeledContent("Status", value: status.summary)
                if !status.task.isEmpty { LabeledContent("Working on", value: status.task) }
                LabeledContent("Waiting for approval", value: "\(status.waiting)")
                LabeledContent("Queued", value: "\(status.queued)")
                if status.isActive || status.isPaused {
                    Button(status.isPaused ? "Resume" : "Pause") { setPaused(!status.isPaused) }
                }
                if !message.isEmpty { Text(message).foregroundStyle(.red) }
            } header: {
                Text("AutoLoop on this Mac")
            } footer: {
                Text("A loop on another computer is controlled from that computer's console.")
            }
        }
        .formStyle(.grouped)
        .task(id: viewModel.windowID) {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func refresh() async {
        let url = viewModel.memoryStore.databaseURL
        let latest = await Task.detached { (try? ZigveeDatabase.shared(at: url)).map { AutoLoop.loopStatus(database: $0) } }.value
        if let latest, latest != status { status = latest }
    }

    private func setPaused(_ paused: Bool) {
        do {
            try ZigveeDatabase.shared(at: viewModel.memoryStore.databaseURL).setKV(namespace: "autoloop", key: "paused", json: paused ? "true" : "false")
            message = ""
        } catch { message = error.localizedDescription }
        Task { await refresh() }
    }
}
