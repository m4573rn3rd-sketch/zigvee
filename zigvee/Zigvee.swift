#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Dispatch
import Foundation

func exitProcess(_ code: Int32) -> Never {
#if canImport(Darwin)
    Darwin.exit(code)
#elseif canImport(Glibc)
    Glibc.exit(code)
#else
    exit(code)
#endif
}

#if os(Windows)
/// Windows has no POSIX signals / DispatchSourceSignal: Control+C, Control+Break and console-close
/// are delivered through a console control handler instead.
private nonisolated(unsafe) var activeSignalController: SignalController?

final class SignalController {
    private let lock = NSLock()
    private var activeTask: Task<Void, Never>?
    private var onTerminate: (() -> Void)?

    func install(onTerminate: @escaping () -> Void) {
        self.onTerminate = onTerminate
        activeSignalController = self
        SetConsoleCtrlHandler({ event in
            guard let controller = activeSignalController else { return false }
            return WindowsBool(controller.handle(event: event))
        }, true)
    }

    private func handle(event: DWORD) -> Bool {
        if event == DWORD(CTRL_C_EVENT) {
            lock.lock()
            let task = activeTask
            lock.unlock()
            if let task {
                task.cancel()
                return true
            }
            onTerminate?()
            exitProcess(130)
        }
        onTerminate?()
        exitProcess(143)
    }

    func setActiveTask(_ task: Task<Void, Never>?) {
        lock.lock()
        activeTask = task
        lock.unlock()
    }
}
#else
final class SignalController {
    private var sigintSource: DispatchSourceSignal?
    private var sigtermSource: DispatchSourceSignal?
    private var sighupSource: DispatchSourceSignal?
    private let lock = NSLock()
    private var activeTask: Task<Void, Never>?
    private var onTerminate: (() -> Void)?

    func install(onTerminate: @escaping () -> Void) {
        self.onTerminate = onTerminate
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        intSrc.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let task = self.activeTask
            self.lock.unlock()
            if let task {
                task.cancel()
            } else {
                self.onTerminate?()
                exitProcess(130)
            }
        }
        intSrc.resume()
        sigintSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        termSrc.setEventHandler { [weak self] in
            self?.onTerminate?()
            exitProcess(143)
        }
        termSrc.resume()
        sigtermSource = termSrc

        let hupSrc = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global())
        hupSrc.setEventHandler { [weak self] in
            self?.onTerminate?()
            exitProcess(129)
        }
        hupSrc.resume()
        sighupSource = hupSrc
    }

    func setActiveTask(_ task: Task<Void, Never>?) {
        lock.lock()
        activeTask = task
        lock.unlock()
    }
}
#endif

@main
struct LocalAI {
    static func printInteractiveHelp() {
        let help = """
        \(ANSI.style(ANSI.bold, "Commands:"))
          \(ANSI.style(ANSI.cyan, "/help"))                 Show this help
          \(ANSI.style(ANSI.cyan, "/clear"))                Clear conversation history & KV cache
          \(ANSI.style(ANSI.cyan, "/system [text]"))        Show or set the system prompt
          \(ANSI.style(ANSI.cyan, "/tools [on|off]"))       Toggle local tool-calling (run_command, read/write/list)
          \(ANSI.style(ANSI.cyan, "/think [on|off|hide]"))  Toggle reasoning/thinking mode
          \(ANSI.style(ANSI.cyan, "/temp <0.0-2.0>"))       Set sampling temperature
          \(ANSI.style(ANSI.cyan, "/models"))               List .gguf models in the models directory
          \(ANSI.style(ANSI.cyan, "/memory [topic|open]"))  View .md memory files or open memory folder in Finder
          \(ANSI.style(ANSI.cyan, "/remember <note>"))      Save a note to MEMORY.md (or '/remember topic: note')
          \(ANSI.style(ANSI.cyan, "/forget <text>"))        Remove matching lines from MEMORY.md
          \(ANSI.style(ANSI.cyan, "/save [file.md]"))       Save conversation to Markdown
          \(ANSI.style(ANSI.cyan, "exit")) / \(ANSI.style(ANSI.cyan, "/exit")) / \(ANSI.style(ANSI.cyan, "/quit"))  Exit (or Control+C / Control+D)
          \(ANSI.style(ANSI.dim, "Tip: Press Control+C while generating to stop just the current reply."))
        """
        TerminalIO.writeOut(help + "\n")
    }

    static func main() async {
        let options: CLIOptions
        do {
            options = try CLIOptions.parse(CommandLine.arguments)
        } catch {
            TerminalIO.writeErr("Error: \(error.localizedDescription)\n")
            exitProcess(2)
        }

        if options.showHelp {
            TerminalIO.writeOut(CLIOptions.usageText() + "\n")
            return
        }

        if options.showVersion {
            TerminalIO.writeOut(AppMetadata.versionLine + "\n")
            return
        }

        if options.listModels {
            let models = ModelStore.listGGUFModels(in: options.modelsDir)
            if models.isEmpty {
                TerminalIO.writeOut("No .gguf models found in \(options.modelsDir.path)\n")
                exitProcess(1)
            }
            for m in models {
                let bytes = (try? m.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let gib = Double(bytes) / pow(1024.0, 3.0)
                TerminalIO.writeOut(String(format: "%@  (%.2f GiB)  %@\n", m.lastPathComponent, gib, m.path))
            }
            return
        }

        if options.serveMCP {
            await runMCPServerMode(options: options)
            return
        }

        if options.serveWeb {
            await runWebServerMode(options: options)
            return
        }

        if options.gui {
            await DesktopLauncher.run(options: options)
            return
        }

        let pipedInput = TerminalIO.readAllPipedStdin()
        let cliPrompt = options.promptParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let singleShotPrompt: String?
        if !cliPrompt.isEmpty, let piped = pipedInput {
            singleShotPrompt = "\(cliPrompt)\n\n\(piped)"
        } else if !cliPrompt.isEmpty {
            singleShotPrompt = cliPrompt
        } else {
            singleShotPrompt = pipedInput
        }

        var nativeEngine: NativeLlamaActor?
        let signals = SignalController()
        signals.install(onTerminate: {
            nativeEngine?.releaseResourcesSync()
            NativeLlamaActor.shutdownBackend()
        })
        defer {
            nativeEngine?.releaseResourcesSync()
            NativeLlamaActor.shutdownBackend()
        }

        let backend: ChatBackend
        let modelLabel: String
        let modeNote: String

        do {
            if let existingURL = options.url {
                modelLabel = options.model.map { "\($0) @ \(existingURL.absoluteString)" } ?? existingURL.absoluteString
                modeNote = "HTTP"
                backend = ChatClient(
                    baseURL: existingURL,
                    temperature: options.temperature,
                    maxTokens: options.maxTokens,
                    showThinking: !(options.noThink || options.hideThinking),
                    enableThinking: !options.noThink,
                    enableTools: !options.noTools,
                    modelName: options.model
                )
            } else {
                let modelPath = try ModelStore.resolveModelPath(modelArg: options.model, modelsDir: options.modelsDir)
                modelLabel = modelPath.lastPathComponent
                #if os(macOS)
                modeNote = "in-process Metal"
                let defaultGPULayers: Int32 = 99
                #else
                modeNote = "in-process CPU"
                let defaultGPULayers: Int32 = 0
                #endif
                let showLoading = isatty(STDERR_FILENO) != 0 && !options.verbose
                if showLoading {
                    TerminalIO.writeErr(ANSI.style(ANSI.dim, "Loading \(modelLabel) (\(modeNote))..."))
                }
                let loaded = try NativeLlamaActor(
                    modelPath: modelPath,
                    ctxSize: options.ctxSize,
                    gpuLayers: defaultGPULayers,
                    verbose: options.verbose
                )
                if showLoading {
                    TerminalIO.writeErr("\r\u{001B}[K")
                }
                nativeEngine = loaded
                backend = NativeLlamaBackend(
                    engine: loaded,
                    temperature: options.temperature,
                    maxTokens: options.maxTokens,
                    showThinking: !(options.noThink || options.hideThinking),
                    enableThinking: !options.noThink,
                    enableTools: !options.noTools
                )
            }
        } catch {
            TerminalIO.writeErr("\nError: \(error.localizedDescription)\n")
            exitProcess(1)
        }

        let memoryStore = MemoryStore.shared
        var baseSystemPrompt = options.systemPrompt
        var messages: [[String: Any]] = [
            ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore)
        ]
        var approvedTools = Set<String>()

        if let prompt = singleShotPrompt {
            messages.append(["role": "user", "content": prompt])
            do {
                let (timings, interrupted) = try await TurnRunner.runTurnWithTools(
                    client: backend,
                    messages: &messages,
                    printPrefix: false,
                    autoApproveAll: options.autoApprove,
                    approvedTools: &approvedTools,
                    onTaskChange: { signals.setActiveTask($0) }
                )
                if options.showStats && isatty(STDERR_FILENO) != 0 {
                    let s = formatStats(timings: timings)
                    if !s.isEmpty { TerminalIO.writeErr(s + "\n") }
                }
                if interrupted {
                    nativeEngine?.releaseResourcesSync()
                    NativeLlamaActor.shutdownBackend()
                    exitProcess(130)
                }
                return
            } catch {
                TerminalIO.writeErr("Error: \(error.localizedDescription)\n")
                nativeEngine?.releaseResourcesSync()
                NativeLlamaActor.shutdownBackend()
                exitProcess(1)
            }
        }

        // Interactive REPL
        let thinkState = options.noThink ? "off" : (options.hideThinking ? "hidden" : "on")
        let toolsState = backend.enableTools ? "on" : "off"
        TerminalIO.writeOut(
            ANSI.style("\(ANSI.bold);\(ANSI.magenta)", "zigvee")
                + ANSI.style(ANSI.dim, " (\(modeNote))  model=\(modelLabel)  ctx=\(options.ctxSize)  thinking=\(thinkState)  tools=\(toolsState)\n")
        )
        TerminalIO.writeOut(ANSI.style(ANSI.dim, "Type a message to chat, /help for commands, or 'exit' (or Control+C) to quit.\n\n"))

        while let rawInput = TerminalIO.promptLine(ANSI.style("\(ANSI.bold);\(ANSI.cyan)", "You> ")) {
            let input = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if input.isEmpty { continue }

            let lower = input.lowercased()
            if lower == "exit" || lower == "quit" {
                return
            }

            if input.hasPrefix("/") {
                let split = input.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                let cmd = split.first.map { String($0).lowercased() } ?? ""
                let rest = split.count > 1 ? String(split[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""

                switch cmd {
                case "/exit", "/quit", "/q":
                    return
                case "/help", "/h":
                    printInteractiveHelp()
                case "/clear":
                    messages = [ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore)]
                    approvedTools.removeAll()
                    if let eng = nativeEngine {
                        await eng.resetCache()
                    }
                    TerminalIO.writeOut(ANSI.style(ANSI.dim, "Conversation cleared (KV cache and tool approvals reset).\n\n"))
                case "/system":
                    if !rest.isEmpty {
                        baseSystemPrompt = rest
                        messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore)
                        TerminalIO.writeOut(ANSI.style(ANSI.dim, "System prompt updated.\n\n"))
                    } else {
                        TerminalIO.writeOut(ANSI.style(ANSI.dim, "System prompt: \(baseSystemPrompt)\n\n"))
                    }
                case "/tools":
                    switch rest.lowercased() {
                    case "on", "true", "1": backend.enableTools = true
                    case "off", "false", "0": backend.enableTools = false
                    default: backend.enableTools.toggle()
                    }
                    messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore)
                    TerminalIO.writeOut(ANSI.style(ANSI.dim, "Tools: \(backend.enableTools ? "on" : "off")\n\n"))
                case "/think":
                    switch rest.lowercased() {
                    case "on", "true", "1":
                        backend.enableThinking = true
                        backend.showThinking = true
                    case "off", "false", "0":
                        backend.enableThinking = false
                        backend.showThinking = false
                    case "hide":
                        backend.enableThinking = true
                        backend.showThinking = false
                    default:
                        backend.enableThinking.toggle()
                        backend.showThinking = backend.enableThinking
                    }
                    let state = backend.showThinking ? "on" : (backend.enableThinking ? "hidden" : "off")
                    TerminalIO.writeOut(ANSI.style(ANSI.dim, "Thinking mode: \(state)\n\n"))
                case "/temp":
                    if let val = Double(rest), val >= 0.0, val <= 2.0 {
                        backend.temperature = val
                        TerminalIO.writeOut(ANSI.style(ANSI.dim, "Temperature set to \(val)\n\n"))
                    } else {
                        TerminalIO.writeOut(ANSI.style(ANSI.yellow, "Usage: /temp <0.0-2.0>\n\n"))
                    }
                case "/models":
                    let models = ModelStore.listGGUFModels(in: options.modelsDir)
                    if models.isEmpty {
                        TerminalIO.writeOut(ANSI.style(ANSI.yellow, "No .gguf models found in \(options.modelsDir.path)\n\n"))
                    } else {
                        for m in models {
                            let bytes = (try? m.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                            let gib = Double(bytes) / pow(1024.0, 3.0)
                            let marker = m.lastPathComponent == modelLabel ? ANSI.style(ANSI.green, " (active)") : ""
                            TerminalIO.writeOut(String(format: "  %@  (%.2f GiB)%@\n", m.lastPathComponent, gib, marker))
                        }
                        TerminalIO.writeOut("\n")
                    }
                case "/memory":
                    if rest.lowercased() == "open" {
                        try? memoryStore.ensureDirectory()
                        #if os(macOS)
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                        p.arguments = [memoryStore.directory.path]
                        try? p.run()
                        TerminalIO.writeOut(ANSI.style(ANSI.dim, "Opened \(memoryStore.directory.path) in Finder.\n\n"))
                        #elseif os(Windows)
                        let p = Process()
                        let winRoot = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
                        p.executableURL = URL(fileURLWithPath: winRoot + "\\explorer.exe")
                        p.arguments = [memoryStore.directory.path.replacingOccurrences(of: "/", with: "\\")]
                        try? p.run()
                        TerminalIO.writeOut(ANSI.style(ANSI.dim, "Opened \(memoryStore.directory.path) in File Explorer.\n\n"))
                        #else
                        if FileManager.default.isExecutableFile(atPath: "/usr/bin/xdg-open") {
                            let p = Process()
                            p.executableURL = URL(fileURLWithPath: "/usr/bin/xdg-open")
                            p.arguments = [memoryStore.directory.path]
                            try? p.run()
                        }
                        TerminalIO.writeOut(ANSI.style(ANSI.dim, "Memory directory: \(memoryStore.directory.path)\n\n"))
                        #endif
                    } else if !rest.isEmpty {
                        do {
                            let content = try memoryStore.read(topic: rest)
                            TerminalIO.writeOut(content + "\n\n")
                        } catch {
                            TerminalIO.writeOut(ANSI.style(ANSI.yellow, "\(error.localizedDescription)\n\n"))
                        }
                    } else {
                        let files = memoryStore.listFiles()
                        if files.isEmpty {
                            TerminalIO.writeOut(ANSI.style(ANSI.dim, "No memory files yet in \(memoryStore.directory.path). Use /remember <note> or ask the AI to remember something.\n\n"))
                        } else {
                            TerminalIO.writeOut(ANSI.style(ANSI.bold, "Memory files (\(memoryStore.directory.path)):\n"))
                            for f in files {
                                TerminalIO.writeOut("  - \(f.name) (\(f.bytes) bytes)\n")
                            }
                            if let main = try? memoryStore.read(topic: nil) {
                                TerminalIO.writeOut("\n" + main + "\n")
                            }
                            TerminalIO.writeOut("\n")
                        }
                    }
                case "/remember":
                    if rest.isEmpty {
                        TerminalIO.writeOut(ANSI.style(ANSI.yellow, "Usage: /remember <note>  or  /remember <topic>: <note>\n\n"))
                    } else {
                        var topic: String? = nil
                        var entry = rest
                        if let colon = rest.firstIndex(of: ":") {
                            let candidate = String(rest[..<colon]).trimmingCharacters(in: .whitespaces)
                            let remainder = String(rest[rest.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                            if !candidate.isEmpty && !remainder.isEmpty && candidate.count <= 32 && !candidate.contains(" ") {
                                topic = candidate
                                entry = remainder
                            }
                        }
                        do {
                            let url = try memoryStore.appendEntry(topic: topic, entry: entry)
                            messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore)
                            TerminalIO.writeOut(ANSI.style(ANSI.green, "Saved to \(url.path)\n\n"))
                        } catch {
                            TerminalIO.writeOut(ANSI.style(ANSI.red, "Failed to save memory: \(error.localizedDescription)\n\n"))
                        }
                    }
                case "/forget":
                    if rest.isEmpty {
                        TerminalIO.writeOut(ANSI.style(ANSI.yellow, "Usage: /forget <matching text>\n\n"))
                    } else {
                        do {
                            let count = try memoryStore.forget(topic: nil, matching: rest)
                            messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore)
                            TerminalIO.writeOut(ANSI.style(ANSI.dim, "Removed \(count) matching line(s) from MEMORY.md.\n\n"))
                        } catch {
                            TerminalIO.writeOut(ANSI.style(ANSI.yellow, "\(error.localizedDescription)\n\n"))
                        }
                    }
                case "/save":
                    do {
                        let saved = try ConversationStore.save(messages, filename: rest.isEmpty ? nil : rest)
                        TerminalIO.writeOut(ANSI.style(ANSI.dim, "Saved conversation to \(saved.path)\n\n"))
                    } catch {
                        TerminalIO.writeOut(ANSI.style(ANSI.red, "Failed to save: \(error.localizedDescription)\n\n"))
                    }
                default:
                    TerminalIO.writeOut(ANSI.style(ANSI.yellow, "Unknown command: \(cmd). Type /help for available commands.\n\n"))
                }
                continue
            }

            messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore)
            messages.append(["role": "user", "content": input])
            do {
                let (timings, _) = try await TurnRunner.runTurnWithTools(
                    client: backend,
                    messages: &messages,
                    printPrefix: true,
                    autoApproveAll: options.autoApprove,
                    approvedTools: &approvedTools,
                    onTaskChange: { signals.setActiveTask($0) }
                )
                if options.showStats {
                    let s = formatStats(timings: timings)
                    if !s.isEmpty { TerminalIO.writeOut(s + "\n") }
                }
                TerminalIO.writeOut("\n")
            } catch {
                messages.removeLast()
                TerminalIO.writeOut(ANSI.style(ANSI.red, "Error: \(error.localizedDescription)\n\n"))
            }
        }
        TerminalIO.writeOut("\n")
    }

    static func runMCPServerMode(options: CLIOptions) async {
        var loadedEngine: NativeLlamaActor? = nil
        var loadedModelName: String = ""

        #if os(macOS)
        let defaultGPULayers: Int32 = 99
        let accelLabel = "Metal"
        #else
        let defaultGPULayers: Int32 = 0
        let accelLabel = "CPU"
        #endif

        if options.model != nil || options.mcpUpstreamURL == nil {
            do {
                let modelPath = try ModelStore.resolveModelPath(modelArg: options.model, modelsDir: options.modelsDir)
                TerminalIO.writeOut("Loading \(modelPath.lastPathComponent) on \(accelLabel) for MCP server...\n")
                loadedEngine = try NativeLlamaActor(
                    modelPath: modelPath,
                    ctxSize: options.ctxSize,
                    gpuLayers: defaultGPULayers,
                    verbose: options.verbose
                )
                loadedModelName = modelPath.lastPathComponent
            } catch {
                if options.mcpUpstreamURL == nil {
                    TerminalIO.writeErr("Error: \(error.localizedDescription)\nPass --model /path/to/model.gguf or --mcp-upstream http://127.0.0.1:11434\n")
                    exitProcess(1)
                }
            }
        }

        let cfg = BuiltInMCPServerConfig(
            host: options.mcpHost,
            port: options.mcpPort,
            apiKey: options.mcpAPIKey,
            serverName: "zigvee-mcp",
            upstreamBaseURL: options.mcpUpstreamURL,
            imageModelPath: options.imageModelPath,
            imageModelsDir: options.imageModelsDir
        )
        let capturedEngine = loadedEngine
        let capturedName = loadedModelName
        let server = BuiltInMCPServer(config: cfg, memoryStore: .shared) {
            guard let eng = capturedEngine else { return nil }
            return (eng, capturedName)
        }

        let signals = SignalController()
        signals.install(onTerminate: {
            server.stop()
            capturedEngine?.releaseResourcesSync()
            NativeLlamaActor.shutdownBackend()
        })
        defer {
            server.stop()
            capturedEngine?.releaseResourcesSync()
            NativeLlamaActor.shutdownBackend()
        }

        do {
            try server.start()
        } catch {
            TerminalIO.writeErr("Failed to start MCP server: \(error.localizedDescription)\n")
            exitProcess(1)
        }

        let modelDesc = !loadedModelName.isEmpty
            ? "in-process \(loadedModelName) (\(accelLabel))"
            : "upstream \(options.mcpUpstreamURL?.absoluteString ?? "none")"
        let imgModels = server.availableImageModelURLs().map(\.lastPathComponent)
        let imgDesc = (server.findSDCLIBinary() != nil && !imgModels.isEmpty)
            ? imgModels.joined(separator: ", ")
            : "disabled (install sd-cli + model in ~/models/image_models)"
        TerminalIO.writeOut("Zigvee MCP Server v\(AppMetadata.version) listening on http://\(cfg.host):\(server.boundPort)/\n")
        TerminalIO.writeOut("  Landing page:  http://\(cfg.host):\(server.boundPort)/  (API Console & Docs)\n")
        TerminalIO.writeOut("  Model backend: \(modelDesc)\n")
        TerminalIO.writeOut("  Image backend: \(imgDesc)\n")
        TerminalIO.writeOut("  REST API:      /api/v1/status | /api/v1/models | /api/v1/tools[/:name] | /api/v1/memory[/:topic] | /api/v1/openapi.json\n")
        TerminalIO.writeOut("  MCP & OpenAI:  /mcp | /v1/models | /v1/chat/completions | /v1/images/generations | /health\n")
        TerminalIO.writeOut("  Auth:          \(cfg.apiKey.isEmpty ? "none (LAN/local)" : "Bearer token enabled")\n")
        TerminalIO.writeOut("Press Control+C to stop.\n")

        while server.isRunning {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    static func runWebServerMode(options: CLIOptions) async {
        let env = ProcessInfo.processInfo.environment
        let dbURL: URL? = options.webDBPath ?? env["ZIGVEE_WEB_DB"].flatMap { raw in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : expandPath(t)
        }
        let seedUser = options.apiUser ?? env["ZIGVEE_API_USER"]
        let seedPass = options.apiPassword ?? env["ZIGVEE_API_PASSWORD"]

        let cfg = BuiltInWebServerConfig(
            host: options.webHost,
            port: options.webPort,
            rootDirectory: options.webRoot,
            databasePath: dbURL,
            apiSeedUser: seedUser,
            apiSeedPassword: seedPass
        )
        let server = BuiltInWebServer(config: cfg)

        let signals = SignalController()
        signals.install(onTerminate: {
            server.stop()
        })
        defer {
            server.stop()
        }

        do {
            try server.start()
        } catch {
            TerminalIO.writeErr("Failed to start web server: \(error.localizedDescription)\n")
            exitProcess(1)
        }

        TerminalIO.writeOut("Zigvee Web Server v\(AppMetadata.version) listening on http://\(cfg.host):\(server.boundPort)/\n")
        TerminalIO.writeOut("  Web root:      \(server.resolvedRootDirectory.path)\n")
        TerminalIO.writeOut("  Rendered:      .html, .css, .js, .svg, .json, images & static assets\n")
        if let db = dbURL {
            TerminalIO.writeOut("  SQLite DB:     \(db.path)\n")
            TerminalIO.writeOut("  Data API:      /api/auth/login  |  /api/data[/:collection[/:id]]  |  /api/collections\n")
        }
        TerminalIO.writeOut("  Health check:  http://\(cfg.host):\(server.boundPort)/_health\n")
        TerminalIO.writeOut("Press Control+C to stop.\n")

        while server.isRunning {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
}
