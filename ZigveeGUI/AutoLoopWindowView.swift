import AppKit
import SwiftUI
import WebKit

/// Tools → AutoLoop… (⇧⌘A): this Mac's MCP server and loop, or the console of a loop on another computer.
struct AutoLoopWindowView: View {
    let registry: AppWindowRegistry
    /// The chat window whose server is shown. Each window can own one, so follow whichever is running.
    @State private var owner: ChatViewModel
    @AppStorage("zigvee_autoloop_remote") private var showsRemote = false

    init(registry: AppWindowRegistry) {
        self.registry = registry
        _owner = State(initialValue: registry.mcpServerOwner)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Show the loop on", selection: $showsRemote) {
                Text("This Mac").tag(false)
                Text("Another Computer").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(12)
            if showsRemote { RemoteLoopView() } else { AutoLoopControls(viewModel: owner) }
        }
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
                Text("Choose Another Computer above to watch a loop running somewhere else.")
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

/// The console of a Zigvee MCP server on another computer: live output, approvals and pause.
private struct RemoteLoopView: View {
    @AppStorage("zigvee_autoloop_remote_address") private var saved = ""
    @State private var typed = ""
    @State private var problem = ""
    @State private var reloads = 0

    /// "ideapad.local" becomes "http://ideapad.local:8090". nil if it is not a web address.
    static func consoleURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var parts = URLComponents(string: trimmed.contains("://") ? trimmed : "http://" + trimmed),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), !(parts.host ?? "").isEmpty else { return nil }
        if parts.port == nil, parts.scheme?.lowercased() == "http" { parts.port = 8090 }
        return parts.url
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Address, for example 192.168.1.20:8090", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(connect)
                Button("Connect", action: connect)
            }
            .padding([.horizontal, .bottom], 12)
            if !problem.isEmpty { Text(problem).foregroundStyle(.red).padding([.horizontal, .bottom], 12) }
            if let url = Self.consoleURL(saved) {
                ConsoleWebView(url: url, reloads: reloads, problem: $problem)
            } else {
                Text("Enter the address of the computer running the loop.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { typed = saved }
    }

    private func connect() {
        guard Self.consoleURL(typed) != nil else { problem = "That is not a valid address."; return }
        problem = ""
        saved = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        reloads += 1
    }
}

private struct ConsoleWebView: NSViewRepresentable {
    let url: URL
    let reloads: Int
    @Binding var problem: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        guard context.coordinator.shown?.url != url || context.coordinator.shown?.reloads != reloads else { return }
        context.coordinator.shown = (url, reloads)
        view.load(URLRequest(url: url, timeoutInterval: 15))
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: ConsoleWebView
        var shown: (url: URL, reloads: Int)?
        init(_ parent: ConsoleWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { parent.problem = "" }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { report(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { report(error) }
        private func report(_ error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            parent.problem = "Could not open the console: \(error.localizedDescription)"
        }

        // Links to other sites open in the browser; this window only shows the console.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url, url.host != parent.url.host else { return .allow }
            if ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            return .cancel
        }

        // "Pop out" links ask for a new window: use the browser.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            return nil
        }

        // Without these two, the page's messages never appear and every question is answered "no".
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
            let alert = NSAlert()
            alert.messageText = message
            alert.runModal()
        }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
            let alert = NSAlert()
            alert.messageText = message
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn
        }
    }
}
