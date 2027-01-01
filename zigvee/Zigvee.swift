#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
          \(ANSI.style(ANSI.cyan, "/memory [topic|open]"))  View .md memory files or open the memory folder
          \(ANSI.style(ANSI.cyan, "/remember <note>"))      Save a note to MEMORY.md (or '/remember topic: note')
          \(ANSI.style(ANSI.cyan, "/forget <text>"))        Remove matching lines from MEMORY.md
          \(ANSI.style(ANSI.cyan, "/jepa [on|off|learn]"))  Show the JEPA world model, toggle it, or train it on recorded episodes
          \(ANSI.style(ANSI.cyan, "/hot [load|unload]"))    List hot modules; '/hot load <name> <file>' or '/hot unload <name>'
          \(ANSI.style(ANSI.cyan, "/save [file.md]"))       Save conversation to Markdown
          \(ANSI.style(ANSI.cyan, "exit")) / \(ANSI.style(ANSI.cyan, "/exit")) / \(ANSI.style(ANSI.cyan, "/quit"))  Exit (or Control+C / Control+D)
          \(ANSI.style(ANSI.dim, "Tip: Press Control+C while generating to stop just the current reply."))
        """
        TerminalIO.writeOut(help + "\n")
    }

    static func runJEPACommand(_ argument: String, runtime: ZigveeRuntime?) -> String {
        guard let runtime else { return "zigvee.db is unavailable." }
        switch argument.lowercased() {
        case "": return runtime.summaryText()
        case "on", "off":
            runtime.jepaEnabled = argument.lowercased() == "on"
            return "JEPA \(runtime.jepaEnabled ? "on" : "off")."
        case "learn":
            do { return ZigveeRuntime.learnText(try runtime.jepa.learnFromEpisodes()) } catch { return "Error: \(error.localizedDescription)" }
        default: return "Error: Invalid command. Usage: /jepa [on|off|learn]"
        }
    }

    static func runHotCommand(_ argument: String, runtime: ZigveeRuntime?) -> String {
        guard let runtime else { return "zigvee.db is unavailable." }
        let parts = argument.split(separator: " ", maxSplits: 2).map(String.init)
        do {
            switch (parts.first?.lowercased(), parts.count) {
            case (nil, _), ("list", 1): return runtime.summaryText()
            case ("load", 3):
                let res = try runtime.loadModule(name: parts[1], file: expandPath(parts[2]))
                return "Loaded \(parts[1]) v\((res["current"] as? [String: Any])?["version"] ?? "?")."
            case ("unload", 2):
                _ = try runtime.hotSwap.moduleManager.unloadModule(name: parts[1])
                return "Removed \(parts[1])."
            default: return "Usage: /hot [list] | /hot load <name> <file.swift|.dylib|.so> | /hot unload <name>"
            }
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }

    /// Hands over to the camera window of the Linux desktop app. Returns only if that is not possible.
    private static func openCameraWindow() -> Int32 {
        #if os(Linux)
        let own = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")).map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
        let places = [own, "/opt/zigvee"].compactMap { $0.map { $0 + "/ZigveeApp" } }
        guard let app = places.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            TerminalIO.writeErr("The camera window is part of the Zigvee desktop app, which is not installed in /opt/zigvee.\n")
            return 1
        }
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(app), strdup("--camera"), nil]
        execv(app, &arguments)
        TerminalIO.writeErr("The camera window could not be opened: \(String(cString: strerror(errno)))\n")
        return 1
        #else
        TerminalIO.writeErr("The camera window is only available on Linux for now.\n")
        return 1
        #endif
    }

    static func main() async {
        // Intercept standalone Interactive Chat (`-chat`), AIML GGUF Packs (`-aiml`),
        // and Pure-Swift Neural Model Builder (`-model -create|-train|-chat|-run|-info|-gradcheck`)
        // before standard flag parsing (preserving `-m` / `--model <gguf>` for normal LLM chat).
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        if rawArgs.contains(where: { $0.caseInsensitiveCompare("-aiml") == .orderedSame || $0.caseInsensitiveCompare("--aiml") == .orderedSame }) {
            exitProcess(ZigveeAIMLPack.runCLI(rawArgs))
        }
        let isModelBuilder: Bool = {
            if rawArgs.contains(where: { $0.caseInsensitiveCompare("-model") == .orderedSame }) { return true }
            let doubleDashSubs = ["--model-create", "--model-info", "--model-run", "--model-train", "--model-chat", "--model-gradcheck"]
            return rawArgs.contains(where: { arg in doubleDashSubs.contains { $0.caseInsensitiveCompare(arg) == .orderedSame } })
        }()
        if isModelBuilder {
            let rc = await ZigveeModelBuilder.runCLI(rawArgs)
            exitProcess(rc)
        }
        if rawArgs.contains(where: { $0.caseInsensitiveCompare("-chat") == .orderedSame || $0.caseInsensitiveCompare("--chat") == .orderedSame })
            || rawArgs.first?.caseInsensitiveCompare("chat") == .orderedSame {
            let rc = await ZigveeAIMLChatConsole.run(rawArgs)
            exitProcess(rc)
        }

        if CLIOptions.wantsCamera(rawArgs) {
            exitProcess(openCameraWindow())
        }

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

        if options.noHotModules { ZigveeRuntime.safeMode = true }

        if let name = options.hotUnloadName {
            do {
                let db = try ZigveeDatabase.shared(at: MemoryStore.shared.databaseURL)
                _ = try ZigveeRuntime.shared(database: db, storageDir: options.hotStorageDir).hotSwap.moduleManager.unloadModule(name: name)
                TerminalIO.writeOut("Removed hot module '\(name)'.\n")
            } catch {
                TerminalIO.writeErr("Error: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if options.jepaLearn {
            do {
                let res = try JEPAEngine(database: try ZigveeDatabase.shared(at: MemoryStore.shared.databaseURL)).learnFromEpisodes()
                TerminalIO.writeOut((options.jsonOutput ? LocalTools.jsonString(res) : ZigveeRuntime.learnText(res)) + "\n")
            } catch {
                TerminalIO.writeErr("Error: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if options.showJEPAStatus {
            do {
                let db = try ZigveeDatabase.shared()
                let engine = JEPAEngine(database: db)
                let snap = engine.statusSnapshot()
                if options.jsonOutput,
                   let data = try? JSONSerialization.data(withJSONObject: snap, options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: data, encoding: .utf8) {
                    TerminalIO.writeOut(str + "\n")
                } else {
                    let dim = (snap["latent_dim"] as? Int) ?? JEPAEngine.latentDim
                    let tau = (snap["ema_decay"] as? Double) ?? 0.99
                    let steps = (snap["training_steps"] as? Int) ?? 0
                    let avgE = (snap["avg_prediction_energy"] as? Double) ?? 0.0
                    let mems = (snap["memory_episodes"] as? Int) ?? 0
                    TerminalIO.writeOut("Zigvee JEPA World Model (100% Swift):\n")
                    TerminalIO.writeOut("  Latent Space  : \(dim)-dim unit hypersphere (256-dim perception)\n")
                    TerminalIO.writeOut("  Target Encoder: stop-gradient EMA (tau=\(tau))\n")
                    TerminalIO.writeOut(String(format: "  Training      : %d steps | avg prediction energy %.4f | %d episodic memories\n", steps, avgE, mems))
                }
            } catch {
                TerminalIO.writeErr("JEPA status failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if let candidate = options.jepaCriticCandidate {
            do {
                let db = try ZigveeDatabase.shared()
                let engine = JEPAEngine(database: db)
                let ctx = options.jepaContextText ?? options.promptParts.joined(separator: " ")
                let res = try engine.evaluateCritic(context: ctx, candidate: candidate, useMemory: true)
                if options.jsonOutput,
                   let data = try? JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: data, encoding: .utf8) {
                    TerminalIO.writeOut(str + "\n")
                } else {
                    let verdict = (res["verdict"] as? String) ?? ""
                    let cost = (res["total_cost"] as? Double) ?? 0
                    let conf = (res["confidence"] as? Double) ?? 0
                    let predE = (res["prediction_energy"] as? Double) ?? 0
                    let gndE = (res["grounding_energy"] as? Double) ?? 0
                    TerminalIO.writeOut(String(format: "JEPA Critic Verdict: %@ (confidence=%.3f, cost=%.3f, pred_energy=%.3f, grounding_energy=%.3f)\n",
                                               verdict.uppercased(), conf, cost, predE, gndE))
                }
            } catch {
                TerminalIO.writeErr("JEPA critic failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if let trainURL = options.jepaTrainPath {
            do {
                let db = try ZigveeDatabase.shared()
                let engine = JEPAEngine(database: db)
                let data = try Data(contentsOf: trainURL)
                let obj = try JSONSerialization.jsonObject(with: data)
                let rawPairs: [[String: Any]]
                var epochs = 3
                if let dict = obj as? [String: Any] {
                    rawPairs = (dict["pairs"] as? [[String: Any]]) ?? []
                    if let ep = dict["epochs"] as? Int { epochs = ep }
                } else if let arr = obj as? [[String: Any]] {
                    rawPairs = arr
                } else {
                    throw JEPAError.invalidInput("Expected JSON array of {context, action?, target} or {\"pairs\": [...]}.")
                }
                let pairs = rawPairs.compactMap { p -> JEPATrainingPair? in
                    guard let c = p["context"] as? String, let t = p["target"] as? String else { return nil }
                    return JEPATrainingPair(context: c, action: (p["action"] as? String) ?? "", target: t)
                }
                let res = try engine.train(pairs: pairs, epochs: epochs)
                if options.jsonOutput,
                   let d = try? JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted, .sortedKeys]),
                   let s = String(data: d, encoding: .utf8) {
                    TerminalIO.writeOut(s + "\n")
                } else {
                    let e0 = (res["initial_energy"] as? Double) ?? 0
                    let e1 = (res["final_energy"] as? Double) ?? 0
                    let steps = (res["total_training_steps"] as? Int) ?? 0
                    TerminalIO.writeOut(String(format: "JEPA EMA Training Complete: %d pairs x %d epochs | energy %.4f -> %.4f | total steps=%d\n",
                                               pairs.count, epochs, e0, e1, steps))
                }
            } catch {
                TerminalIO.writeErr("JEPA train failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if options.runSanityCheck {
            do {
                let db = try ZigveeDatabase.shared()
                let coord = HotCodeSwapCoordinator(
                    storageDir: options.hotStorageDir ?? HotSwapRuntimeInfo.defaultStorageDir(),
                    database: db
                )
                let result = coord.patchManager.sanityCheck()
                if options.jsonOutput,
                   let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: data, encoding: .utf8) {
                    TerminalIO.writeOut(str + "\n")
                } else {
                    let healthy = (result["healthy"] as? Bool) ?? false
                    TerminalIO.writeOut("Zigvee System Sanity Check: \(healthy ? "HEALTHY" : "UNHEALTHY") (v\(AppMetadata.version), \(HotSwapRuntimeInfo.osName)/\(HotSwapRuntimeInfo.archName))\n")
                    if let checks = result["checks"] as? [[String: Any]] {
                        for c in checks {
                            let ok = (c["ok"] as? Bool) ?? false
                            let name = (c["name"] as? String) ?? ""
                            let detail = (c["detail"] as? String) ?? ""
                            TerminalIO.writeOut("  [\(ok ? "PASS" : "FAIL")] \(name): \(detail)\n")
                        }
                    }
                }
                if ((result["healthy"] as? Bool) ?? false) == false {
                    exitProcess(1)
                }
            } catch {
                TerminalIO.writeErr("Sanity check failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if let patchURL = options.patchApplyPath {
            do {
                let db = try ZigveeDatabase.shared()
                let coord = HotCodeSwapCoordinator(
                    storageDir: options.hotStorageDir ?? HotSwapRuntimeInfo.defaultStorageDir(),
                    database: db
                )
                let result = try coord.patchManager.applyPatchBundle(bundleDir: patchURL)
                if options.jsonOutput,
                   let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: data, encoding: .utf8) {
                    TerminalIO.writeOut(str + "\n")
                } else {
                    let pid = (result["patch_id"] as? String) ?? ""
                    let ver = (result["version"] as? String) ?? ""
                    let root = (result["install_root"] as? String) ?? ""
                    TerminalIO.writeOut("Applied system patch \(pid) (v\(ver)) -> \(root) [sanity_check=HEALTHY]\n")
                }
            } catch {
                TerminalIO.writeErr("Patch apply failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if options.showAutoloopReport {
            do {
                let db = try ZigveeDatabase.shared()
                AutoLoop.printReport(database: db, jsonOutput: options.jsonOutput)
            } catch {
                TerminalIO.writeErr("AutoLoop report failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if options.autoloop {
            await AutoLoop.run(options: options)
            return
        }

        if options.wikiLoop {
            await AutoLoop.runWikiLoop(options: options)
            return
        }

        if let inspectURL = options.inspectModelPath {
            do {
                let r = try GGUFInspector.inspect(url: inspectURL)
                let sizeMB = String(format: "%.1f MB", Double(r.fileSizeBytes) / (1024.0 * 1024.0))
                
                if options.jsonOutput,
                   let jsonData = try? JSONSerialization.data(withJSONObject: r.toJSON(), options: [.prettyPrinted, .sortedKeys]),
                   let jsonStr = String(data: jsonData, encoding: .utf8) {
                    TerminalIO.writeOut(jsonStr + "\n")
                    return
                }
                let estRAM = String(format: "%.2f GB", Double(r.estimatedTotalRAMBytes) / (1024.0 * 1024.0 * 1024.0))
                let hostGB = String(format: "%.1f GB", Double(r.hostRAMBytes) / (1024.0 * 1024.0 * 1024.0))
                TerminalIO.writeOut("""
                GGUF Model Inspection — \(r.fileName)
                  Architecture : \(r.architecture) (GGUF v\(r.ggufVersion))
                  Model Name   : \(r.modelName)
                  File Size    : \(sizeMB) (\(r.dominantQuantType), \(r.tensorCount) tensors, \(r.totalParameters) params)
                  Dimensions   : \(r.blockCount) layers, \(r.embeddingLength) embd, \(r.headCount)/\(r.headCountKV) heads, \(r.contextLength) max ctx
                  Host Hardware: \(r.hostPlatform) — \(hostGB) RAM, \(r.hostCPUCores) cores
                  Memory Fit   : \(r.fitRating) (est. \(estRAM) @ 4K ctx)
                  Auto-Tuned   : --ctx-size \(r.recommendedCtxSize)  threads=\(r.recommendedThreads)  gpu_layers=\(r.recommendedGPULayers)
                  Note         : \(r.recommendationNote)\n
                """)
            } catch {
                TerminalIO.writeErr("Inspect failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if let optimizeURL = options.optimizeModelPath {
            guard let format = ModelQuantizationFormat(rawValue: options.quantizeFormat) else {
                TerminalIO.writeErr("Unknown --quantize format '\(options.quantizeFormat)'. Use: f32, f16, q8_0, q5_k_m, q4_k_m, q3_k_m\n")
                exitProcess(2)
            }
            do {
                let res = try GGUFOptimizer.optimize(
                    inputURL: optimizeURL,
                    outputURL: options.outputPath,
                    format: format,
                    pruneRatio: options.pruneRatio
                ) { frac, stage in
                    TerminalIO.writeErr(String(format: "\r[%3d%%] %@", Int((frac * 100).rounded()), stage))
                }
                TerminalIO.writeErr("\n")
                let origMB = Double(res.originalBytes) / (1024.0 * 1024.0)
                let optMB = Double(res.optimizedBytes) / (1024.0 * 1024.0)
                let pct = res.originalBytes > 0 ? (1.0 - Double(res.optimizedBytes) / Double(res.originalBytes)) * 100.0 : 0.0
                TerminalIO.writeOut(String(format: "Optimized -> %@ (%.2f MB -> %.2f MB, %.1f%% smaller, %.2fx, %lld weights pruned, %.2fs via %@)\n",
                                           res.outputPath, origMB, optMB, pct, res.compressionRatio, res.weightsPruned, res.elapsedSeconds, res.engineUsed))
            } catch {
                TerminalIO.writeErr("\nOptimization failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if let benchURL = options.benchmarkModelPath {
            do {
                TerminalIO.writeErr("Benchmarking \(benchURL.lastPathComponent)…\n")
                let rec = try await ModelBenchmarker.runLocalBenchmark(modelURL: benchURL, ctxSize: options.ctxSize)
                TerminalIO.writeOut(String(format: "Benchmark saved to zigvee.db (%@):\n  Model      : %@ (%@)\n  Prompt     : %d tok @ %.1f tok/s\n  Generation : %d tok @ %.1f tok/s\n  TTFT       : %.0f ms | Elapsed: %.2fs | Ctx: %d\n",
                                           rec.id, rec.modelName, rec.quantType, rec.promptTokens, rec.promptTokPerSec, rec.generatedTokens, rec.genTokPerSec, rec.ttftMs, rec.elapsedSeconds, rec.ctxSize))
            } catch {
                TerminalIO.writeErr("Benchmark failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if options.showDBStats {
            do {
                let db = try ZigveeDatabase.shared()
                let counts = db.tableCounts()
                let rag = db.ragStats()
                let savings = db.localTokenSavingsSummary()
                let attrs = try? FileManager.default.attributesOfItem(atPath: db.databaseURL.path)
                let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                if options.jsonOutput {
                    let payload: [String: Any] = [
                        "path": db.databaseURL.path,
                        "sizeBytes": sizeBytes,
                        "tables": counts,
                        "rag": [
                            "documents": rag.documents,
                            "chunks": rag.chunks,
                            "fts5Available": rag.fts5Available
                        ],
                        "localTokenSavings": [
                            "requests": savings.requests,
                            "promptTokens": savings.promptTokens,
                            "completionTokens": savings.completionTokens,
                            "totalTokens": savings.totalTokens,
                            "estimatedUSDSaved": Double(String(format: "%.4f", savings.estimatedUSDSaved)) ?? savings.estimatedUSDSaved
                        ]
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                       let str = String(data: data, encoding: .utf8) {
                        TerminalIO.writeOut(str + "\n")
                    }
                } else {
                    let sizeMB = Double(sizeBytes) / (1024.0 * 1024.0)
                    TerminalIO.writeOut("Zigvee Unified SQLite Database (`zigvee.db`):\n")
                    TerminalIO.writeOut(String(format: "  Path          : %@ (%.2f MB)\n", db.databaseURL.path, sizeMB))
                    TerminalIO.writeOut("  FTS5 Local RAG: \(rag.documents) docs / \(rag.chunks) chunks (FTS5=\(rag.fts5Available))\n")
                    TerminalIO.writeOut(String(format: "  Local Savings : %d tokens across %d runs (est. ~$%.2f saved)\n",
                                               savings.totalTokens, savings.requests, savings.estimatedUSDSaved))
                    TerminalIO.writeOut("  Table Row Counts:\n")
                    for key in counts.keys.sorted() {
                        TerminalIO.writeOut(String(format: "    %-20@ : %d\n", key, counts[key] ?? 0))
                    }
                }
            } catch {
                TerminalIO.writeErr("Database stats failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if options.showBenchmarkHistory {
            let db = try? ZigveeDatabase.shared()
            let list = db?.listModelBenchmarks(limit: 30) ?? []

            if options.jsonOutput {
                let json: [String: Any] = ["count": list.count, "benchmarks": list.map { $0.toJSON() }]
                if let jsonData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
                   let jsonString = String(data: jsonData, encoding: .utf8) {
                    TerminalIO.writeOut(jsonString + "\n")
                }
                return
            }
            if list.isEmpty {
                TerminalIO.writeOut("No benchmark runs recorded in zigvee.db yet. Run `zigvee --benchmark-model <path.gguf>`.\n")
                return
            }
            for b in list {
                TerminalIO.writeOut(String(format: "%@ | %-28@ | %-6@ | gen %5.1f tok/s | prompt %5.1f tok/s | TTFT %4.0fms | ctx %d\n",
                                           String(b.createdAt.prefix(19)), b.modelName, b.quantType, b.genTokPerSec, b.promptTokPerSec, b.ttftMs, b.ctxSize))
            }
            return
        }

        if let ragPath = options.ragIndexPath {
            do {
                let db = try ZigveeDatabase.shared()
                let summary = try LocalRAG.rebuildIndex(database: db, folders: [ragPath])
                if options.jsonOutput {
                    let payload: [String: Any] = [
                        "memoryNotesIndexed": summary.memoryNotesIndexed,
                        "conversationsIndexed": summary.conversationsIndexed,
                        "filesIndexed": summary.filesIndexed,
                        "totalDocuments": summary.totalDocuments,
                        "totalChunks": summary.totalChunks,
                        "fts5Available": summary.fts5Available
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                       let str = String(data: data, encoding: .utf8) {
                        TerminalIO.writeOut(str + "\n")
                    }
                    return
                }
                TerminalIO.writeOut("Indexed zigvee.db FTS5 RAG: \(summary.memoryNotesIndexed) memory notes, \(summary.conversationsIndexed) chats, \(summary.filesIndexed) files (\(summary.totalDocuments) docs / \(summary.totalChunks) chunks, FTS5=\(summary.fts5Available)).\n")
            } catch {
                TerminalIO.writeErr("RAG index failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if let ragQuery = options.ragSearchQuery {
            do {
                let db = try ZigveeDatabase.shared()
                let hits = LocalRAG.search(query: ragQuery, database: db, limit: 10)
                if options.jsonOutput {
                    let json: [String: Any] = [
                        "query": ragQuery,
                        "count": hits.count,
                        "hits": hits.map { ["title": $0.title, "path": $0.path, "sourceType": $0.sourceType, "snippet": $0.snippet, "score": $0.score, "engine": $0.engine] }
                    ]
                    if let jsonData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
                       let str = String(data: jsonData, encoding: .utf8) {
                        TerminalIO.writeOut(str + "\n")
                    }
                    return
                }
                if hits.isEmpty {
                    TerminalIO.writeOut("No matches found in zigvee.db for \"\(ragQuery)\".\n")
                    return
                }
                for (i, h) in hits.enumerated() {
                    TerminalIO.writeOut("[\(i + 1)] (\(h.sourceType)) \(h.title) — \(h.path)\n    \(h.snippet.replacingOccurrences(of: "\n", with: " "))\n")
                }
            } catch {
                TerminalIO.writeErr("RAG search failed: \(error.localizedDescription)\n")
                exitProcess(1)
            }
            return
        }

        if options.listModels {
            let models = ModelStore.listGGUFModels(in: options.modelsDir)
            if options.jsonOutput {
                let jsonDict: [String: Any] = [
                    "modelsDir": options.modelsDir.path,
                    "count": models.count,
                    "models": models.map { m in
                        [
                            "name": m.lastPathComponent,
                            "path": m.path,
                            "sizeBytes": (try? m.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        ]
                    }
                ]
                if let jsonData = try? JSONSerialization.data(withJSONObject: jsonDict, options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: jsonData, encoding: .utf8) {
                    TerminalIO.writeOut(str + "\n")
                }
                return
            }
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

        if options.fail2banEvent || options.fail2banImportPath != nil || options.fail2banBackfillGeoIP {
            runFail2BanCLI(options: options)
            return
        }

        if options.serveMail {
            await runMailServerMode(options: options)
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

        if options.generateImagePrompt != nil || options.generateMusicPrompt != nil || options.generateVideoPrompt != nil {
            await runMediaGenerationCLI(options: options)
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
        let runtime = ZigveeRuntime.activate(databaseURL: memoryStore.databaseURL, storageDir: options.hotStorageDir)
        let isRemoteModel = options.url.map { ZigveeRuntime.isRemoteEndpoint($0) } ?? false
        func toolRunner(for prompt: String) -> TurnRunner.ExecuteHandler {
            { name, args in
                let outcome = LocalTools.execute(name: name, args: args, memoryStore: memoryStore)
                runtime?.recordTool(prompt: prompt, name: name, args: args, summary: outcome.summary,
                                    isError: LocalTools.isErrorResult(outcome.result, summary: outcome.summary))
                return outcome
            }
        }
        func finishTurn(prompt: String) -> String {
            guard messages.last?["role"] as? String == "assistant", let reply = messages.last?["content"] as? String,
                  let score = runtime?.finishTurn(prompt: prompt, reply: reply) else { return "" }
            return String(format: "JEPA alignment %.0f%%", score * 100)
        }
        var baseSystemPrompt = options.systemPrompt
        var messages: [[String: Any]] = [
            ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore, youDecide: false)
        ]
        var approvedTools = Set<String>()

        if let prompt = singleShotPrompt {
            messages.append(["role": "user", "content": runtime?.prepareTurn(prompt: prompt, isRemote: isRemoteModel) ?? prompt])
            do {
                let (timings, interrupted) = try await TurnRunner.runTurnWithTools(
                    client: backend,
                    messages: &messages,
                    printPrefix: false,
                    autoApproveAll: options.autoApprove,
                    approvedTools: &approvedTools,
                    onTaskChange: { signals.setActiveTask($0) },
                    executeHandler: toolRunner(for: prompt)
                )
                let alignment = interrupted ? "" : finishTurn(prompt: prompt)
                if options.showStats && isatty(STDERR_FILENO) != 0 {
                    let s = [formatStats(timings: timings), ANSI.style(ANSI.dim, alignment)].filter { !$0.isEmpty }.joined(separator: " ")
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
                    messages = [ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore, youDecide: false)]
                    approvedTools.removeAll()
                    if let eng = nativeEngine {
                        await eng.resetCache()
                    }
                    TerminalIO.writeOut(ANSI.style(ANSI.dim, "Conversation cleared (KV cache and tool approvals reset).\n\n"))
                case "/system":
                    if !rest.isEmpty {
                        baseSystemPrompt = rest
                        messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore, youDecide: false)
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
                    messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore, youDecide: false)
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
                            messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore, youDecide: false)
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
                            messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore, youDecide: false)
                            TerminalIO.writeOut(ANSI.style(ANSI.dim, "Removed \(count) matching line(s) from MEMORY.md.\n\n"))
                        } catch {
                            TerminalIO.writeOut(ANSI.style(ANSI.yellow, "\(error.localizedDescription)\n\n"))
                        }
                    }
                case "/jepa":
                    TerminalIO.writeOut(runJEPACommand(rest, runtime: runtime) + "\n\n")
                case "/hot":
                    TerminalIO.writeOut(runHotCommand(rest, runtime: runtime) + "\n\n")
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

            messages[0] = ConversationStore.buildSystemMessage(base: baseSystemPrompt, toolsEnabled: backend.enableTools, memoryStore: memoryStore, youDecide: false)
            messages.append(["role": "user", "content": runtime?.prepareTurn(prompt: input, isRemote: isRemoteModel) ?? input])
            do {
                let (timings, interrupted) = try await TurnRunner.runTurnWithTools(
                    client: backend,
                    messages: &messages,
                    printPrefix: true,
                    autoApproveAll: options.autoApprove,
                    approvedTools: &approvedTools,
                    onTaskChange: { signals.setActiveTask($0) },
                    executeHandler: toolRunner(for: input)
                )
                let alignment = interrupted ? "" : finishTurn(prompt: input)
                if options.showStats {
                    let s = [formatStats(timings: timings), ANSI.style(ANSI.dim, alignment)].filter { !$0.isEmpty }.joined(separator: " ")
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

        let env = ProcessInfo.processInfo.environment
        let mcpUser = options.apiUser ?? env["ZIGVEE_MCP_USER"] ?? env["ZIGVEE_API_USER"] ?? ""
        let mcpPass = options.apiPassword ?? env["ZIGVEE_MCP_PASSWORD"] ?? env["ZIGVEE_API_PASSWORD"] ?? ""
        let mcpKey = !options.mcpAPIKey.isEmpty ? options.mcpAPIKey : (env["ZIGVEE_MCP_KEY"] ?? "")

        let cfg = BuiltInMCPServerConfig(
            host: options.mcpHost,
            port: options.mcpPort,
            apiKey: mcpKey,
            authUsername: mcpUser,
            authPassword: mcpPass,
            serverName: "zigvee-mcp",
            upstreamBaseURL: options.mcpUpstreamURL,
            imageModelPath: options.imageModelPath,
            imageModelsDir: options.imageModelsDir,
            musicEngineDir: options.musicEngineDir,
            musicModelsDir: options.musicModelsDir,
            inheritedListenFD: options.mcpInheritFD,
            hotStorageDir: options.hotStorageDir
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
        let musicCaps = server.availableMusicCapabilities()
        let musicDesc = musicCaps.available
            ? "ready (\(musicCaps.models.count) GGUF parts)"
            : "disabled (build music-engine + models in ~/models/music_models)"
        let videoDesc = server.findFFmpegBinary() != nil
            ? "ready (ffmpeg H.264/AAC)"
            : "disabled (install ffmpeg)"
        TerminalIO.writeOut("Zigvee MCP Server v\(AppMetadata.version) listening on http://\(cfg.host):\(server.boundPort)/\n")
        TerminalIO.writeOut("  Landing page:  http://\(cfg.host):\(server.boundPort)/  (API Console & Docs)\n")
        TerminalIO.writeOut("  Model backend: \(modelDesc)\n")
        TerminalIO.writeOut("  Image backend: \(imgDesc)\n")
        TerminalIO.writeOut("  Music backend: \(musicDesc)\n")
        TerminalIO.writeOut("  Video backend: \(videoDesc)\n")
        TerminalIO.writeOut("  REST API:      /api/v1/status | /api/v1/models | /api/v1/tools[/:name] | /api/v1/memory[/:topic] | /api/v1/openapi.json\n")
        TerminalIO.writeOut("  Media & MCP:   /mcp | /v1/models | /v1/chat/completions | /v1/images/generations | /v1/audio/generations | /v1/videos/generations | /health\n")
        TerminalIO.writeOut("  Auth:          \(cfg.apiKey.isEmpty ? "none (LAN/local)" : "Bearer token enabled")\n")
        TerminalIO.writeOut("Press Control+C to stop.\n")

        while server.isRunning {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    // MARK: - CLI Media Generation (--generate-image / --generate-music / --generate-video)

    private static func normalizedMCPBaseURL(_ url: URL) -> URL {
        var raw = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        if raw.lowercased().hasSuffix("/mcp") {
            raw = String(raw.dropLast(4))
        }
        return URL(string: raw) ?? url
    }

    private static func postMCPJSON(
        baseURL: URL,
        path: String,
        apiKey: String,
        body: [String: Any],
        timeoutSeconds: TimeInterval = 7200
    ) async throws -> [String: Any] {
        let endpoint = baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = timeoutSeconds
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "CLI", code: status, userInfo: [NSLocalizedDescriptionKey: "HTTP \(status): \(text.prefix(400))"])
        }
        if !(200...299).contains(status) {
            let msg = (json["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(status)"
            throw NSError(domain: "CLI", code: status, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return json
    }

    static func runMediaGenerationCLI(options: CLIOptions) async {
        let localHost = BuiltInMCPServer(
            config: BuiltInMCPServerConfig(
                imageModelPath: options.imageModelPath,
                imageModelsDir: options.imageModelsDir,
                musicEngineDir: options.musicEngineDir,
                musicModelsDir: options.musicModelsDir
            ),
            memoryStore: .shared
        ) { nil }

        func writeOutput(_ data: Data, defaultName: String) throws -> URL {
            let outURL = options.outputPath ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(defaultName)
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: outURL, options: .atomic)
            return outURL
        }

        do {
            if let prompt = options.generateImagePrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
                let targetDesc = options.mcpClientURL.map { "MCP \($0.absoluteString)" } ?? "local host"
                TerminalIO.writeOut("Generating picture via \(targetDesc)...\n")
                let pngData: Data
                let meta: String
                if let remote = options.mcpClientURL {
                    var body: [String: Any] = ["prompt": prompt]
                    if let w = options.mediaWidth { body["width"] = w }
                    if let h = options.mediaHeight { body["height"] = h }
                    if let s = options.mediaSteps { body["steps"] = s }
                    if let m = options.model { body["model"] = m }
                    let json = try await postMCPJSON(baseURL: normalizedMCPBaseURL(remote), path: "/v1/images/generations", apiKey: options.mcpAPIKey, body: body)
                    guard let arr = json["data"] as? [[String: Any]],
                          let b64 = arr.first?["b64_json"] as? String,
                          let decoded = Data(base64Encoded: b64) else {
                        throw NSError(domain: "CLI", code: 500, userInfo: [NSLocalizedDescriptionKey: "MCP server returned no image data."])
                    }
                    pngData = decoded
                    let w = (json["width"] as? Int) ?? 0
                    let h = (json["height"] as? Int) ?? 0
                    let model = (json["model"] as? String) ?? "diffusion"
                    meta = "\(w)x\(h) (\(model))"
                } else {
                    let res = try await localHost.generateImageOnHost(
                        prompt: prompt,
                        negativePrompt: "",
                        width: options.mediaWidth,
                        height: options.mediaHeight,
                        steps: options.mediaSteps,
                        cfgScale: nil,
                        requestedModel: options.model
                    )
                    pngData = res.pngData
                    meta = "\(res.width)x\(res.height) (\(res.modelName))"
                }
                let saved = try writeOutput(pngData, defaultName: "zigvee_picture.png")
                TerminalIO.writeOut("Saved picture: \(saved.path) [\(meta), \(pngData.count) bytes]\n")
                return
            }

            if let prompt = options.generateMusicPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
                let inferredFmt: String
                if let explicit = options.audioFormat, !explicit.isEmpty {
                    inferredFmt = explicit
                } else if options.outputPath?.pathExtension.lowercased() == "wav" {
                    inferredFmt = "wav"
                } else {
                    inferredFmt = "mp3"
                }
                let targetDesc = options.mcpClientURL.map { "MCP \($0.absoluteString)" } ?? "local host"
                TerminalIO.writeOut("Generating song (\(options.mediaDuration ?? 30)s \(inferredFmt.uppercased())) via \(targetDesc)...\n")
                let audioData: Data
                let actualFmt: String
                let elapsed: Int
                let lyricsOut: String
                if let remote = options.mcpClientURL {
                    var body: [String: Any] = [
                        "prompt": prompt,
                        "instrumental": options.instrumental,
                        "format": inferredFmt
                    ]
                    if let l = options.lyricsText { body["lyrics"] = l }
                    if let d = options.mediaDuration { body["duration"] = d }
                    let json = try await postMCPJSON(baseURL: normalizedMCPBaseURL(remote), path: "/v1/audio/generations", apiKey: options.mcpAPIKey, body: body)
                    guard let b64 = json["b64_audio"] as? String,
                          let decoded = Data(base64Encoded: b64) else {
                        throw NSError(domain: "CLI", code: 500, userInfo: [NSLocalizedDescriptionKey: "MCP server returned no audio data."])
                    }
                    audioData = decoded
                    actualFmt = (json["format"] as? String) ?? inferredFmt
                    elapsed = (json["seconds"] as? Int) ?? 0
                    lyricsOut = (json["lyrics"] as? String) ?? ""
                } else {
                    let res = try await localHost.generateMusicOnHost(
                        prompt: prompt,
                        lyrics: options.lyricsText ?? "",
                        instrumental: options.instrumental,
                        duration: options.mediaDuration,
                        format: inferredFmt
                    )
                    audioData = res.audioData
                    actualFmt = res.format
                    elapsed = res.elapsedSeconds
                    lyricsOut = res.lyrics
                }
                let saved = try writeOutput(audioData, defaultName: "zigvee_song.\(actualFmt)")
                TerminalIO.writeOut("Saved song: \(saved.path) [\(actualFmt.uppercased()), \(audioData.count) bytes, generated in \(elapsed)s]\n")
                if !lyricsOut.isEmpty {
                    TerminalIO.writeOut("Lyrics:\n\(lyricsOut)\n")
                }
                return
            }

            if let prompt = options.generateVideoPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
                let targetDesc = options.mcpClientURL.map { "MCP \($0.absoluteString)" } ?? "local host"
                TerminalIO.writeOut("Generating video (\(options.mediaDuration ?? 12)s MP4) via \(targetDesc)...\n")
                let imgData = try options.inputImagePath.map { try Data(contentsOf: $0) }
                let audData = try options.inputAudioPath.map { try Data(contentsOf: $0) }
                let audFmt = options.inputAudioPath?.pathExtension.lowercased() == "wav" ? "wav" : "mp3"
                let videoData: Data
                let meta: String
                if let remote = options.mcpClientURL {
                    var body: [String: Any] = ["prompt": prompt]
                    if let d = options.mediaDuration { body["duration"] = d }
                    if let w = options.mediaWidth { body["width"] = w }
                    if let h = options.mediaHeight { body["height"] = h }
                    if let img = imgData { body["image_base64"] = img.base64EncodedString() }
                    if let aud = audData {
                        body["audio_base64"] = aud.base64EncodedString()
                        body["audio_format"] = audFmt
                    }
                    let json = try await postMCPJSON(baseURL: normalizedMCPBaseURL(remote), path: "/v1/videos/generations", apiKey: options.mcpAPIKey, body: body)
                    guard let b64 = json["b64_video"] as? String,
                          let decoded = Data(base64Encoded: b64) else {
                        throw NSError(domain: "CLI", code: 500, userInfo: [NSLocalizedDescriptionKey: "MCP server returned no video data."])
                    }
                    videoData = decoded
                    let w = (json["width"] as? Int) ?? 0
                    let h = (json["height"] as? Int) ?? 0
                    let dur = (json["duration"] as? Int) ?? 0
                    let sec = (json["seconds"] as? Int) ?? 0
                    let hasA = (json["has_audio"] as? Bool) ?? false
                    meta = "\(w)x\(h), \(dur)s, audio=\(hasA), rendered in \(sec)s"
                } else {
                    let res = try await localHost.generateVideoOnHost(
                        prompt: prompt,
                        duration: options.mediaDuration,
                        width: options.mediaWidth,
                        height: options.mediaHeight,
                        imageData: imgData,
                        audioData: audData,
                        audioFormat: audFmt
                    )
                    videoData = res.videoData
                    meta = "\(res.width)x\(res.height), \(res.durationSeconds)s, audio=\(res.hasAudio), rendered in \(res.elapsedSeconds)s"
                }
                let saved = try writeOutput(videoData, defaultName: "zigvee_video.mp4")
                TerminalIO.writeOut("Saved video: \(saved.path) [\(meta), \(videoData.count) bytes]\n")
                return
            }
        } catch {
            TerminalIO.writeErr("Media generation failed: \(error.localizedDescription)\n")
            exitProcess(1)
        }
    }

    static func runFail2BanCLI(options: CLIOptions) {
        let env = ProcessInfo.processInfo.environment
        let envDB: URL? = env["ZIGVEE_WEB_DB"].flatMap { raw in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return (t.isEmpty || t.lowercased() == "none") ? nil : expandPath(t)
        }
        let dbURL = options.webDBPath ?? envDB ?? ZigveeDatabase.defaultDatabaseURL
        do {
            let suite = try WebSuiteAPI(databaseURL: dbURL)
            defer { suite.close() }
            if let importPath = options.fail2banImportPath {
                let text: String
                if importPath == "-" {
                    text = TerminalIO.readAllPipedStdin() ?? ""
                } else {
                    let fileURL = expandPath(importPath)
                    do {
                        text = try String(contentsOf: fileURL, encoding: .utf8)
                    } catch {
                        TerminalIO.writeErr("Error reading file \(fileURL.path): \(error.localizedDescription)\n")
                        exitProcess(1)
                    }
                }
                let lines = text.components(separatedBy: .newlines)
                let count = suite.importFail2BanLog(lines: lines)
                TerminalIO.writeOut("Processed \(count) fail2ban log event(s) into \(dbURL.path)\n")
                return
            }
            if options.fail2banBackfillGeoIP {
                let updated = suite.backfillFail2BanGeoIP()
                TerminalIO.writeOut("Backfilled GeoIP for \(updated) fail2ban row(s) in \(dbURL.path)\n")
                return
            }
            try suite.logFail2BanEvent(
                jail: options.fail2banJail,
                action: options.fail2banAction,
                ip: options.fail2banIP,
                failures: options.fail2banFailures,
                bantime: WebSuiteAPI.parseFail2BanDuration(options.fail2banBantime),
                details: options.fail2banDetails,
                location: options.fail2banLocation,
                isp: options.fail2banISP
            )
        } catch {
            TerminalIO.writeErr("Fail2Ban logger error: \(error.localizedDescription)\n")
            exitProcess(1)
        }
    }

    static func runMailServerMode(options: CLIOptions) async {
        let env = ProcessInfo.processInfo.environment
        let envDB: URL? = env["ZIGVEE_WEB_DB"].flatMap { raw in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return (t.isEmpty || t.lowercased() == "none") ? nil : expandPath(t)
        }
        let dbURL = options.webDBPath ?? envDB ?? ZigveeDatabase.defaultDatabaseURL
        let domain = (options.mailDomain ?? env["ZIGVEE_MAIL_DOMAIN"] ?? "zigvee.com")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let cfg = BuiltInMailServerConfig(
            host: options.webHost,
            mailDomain: domain.isEmpty ? "zigvee.com" : domain,
            databaseURL: dbURL,
            smtpPort: options.smtpPort,
            submissionPort: options.submissionPort,
            imapsPort: options.imapsPort,
            imapPort: options.imapPort,
            tlsCertPath: options.mailTLSCert ?? env["ZIGVEE_MAIL_TLS_CERT"],
            tlsKeyPath: options.mailTLSKey ?? env["ZIGVEE_MAIL_TLS_KEY"],
            dkimKeyPath: options.dkimKey ?? env["ZIGVEE_DKIM_KEY"],
            dkimSelector: env["ZIGVEE_DKIM_SELECTOR"] ?? options.dkimSelector,
            outboundRelayHost: env["ZIGVEE_SMTP_RELAY"],
            outboundRelayPort: UInt16(env["ZIGVEE_SMTP_RELAY_PORT"] ?? "25") ?? 25
        )
        let server = BuiltInMailServer(config: cfg)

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
            TerminalIO.writeErr("Failed to start Zigvee Mail Server: \(error.localizedDescription)\n")
            exitProcess(1)
        }

        TerminalIO.writeOut("Zigvee 100% Swift Mail Server v\(AppMetadata.version) (\(cfg.mailDomain))\n")
        TerminalIO.writeOut("  SQLite DB:     \(dbURL.path)\n")
        TerminalIO.writeOut("  TLS (STARTTLS/IMAPS): \(server.tlsEnabled ? "ENABLED" : "disabled (no cert/key found)")\n")
        if server.boundSMTPPort > 0 { TerminalIO.writeOut("  SMTP Inbound:  \(cfg.host):\(server.boundSMTPPort)\n") }
        if server.boundSubmissionPort > 0 { TerminalIO.writeOut("  Submission:    \(cfg.host):\(server.boundSubmissionPort)\n") }
        if server.boundIMAPSPort > 0 { TerminalIO.writeOut("  IMAPS (TLS):   \(cfg.host):\(server.boundIMAPSPort)\n") }
        if server.boundIMAPPort > 0 { TerminalIO.writeOut("  IMAP:          \(cfg.host):\(server.boundIMAPPort)\n") }
        TerminalIO.writeOut("Press Control+C to stop.\n")

        while server.isRunning {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    static func runWebServerMode(options: CLIOptions) async {
        let env = ProcessInfo.processInfo.environment
        let envDB: URL? = env["ZIGVEE_WEB_DB"].flatMap { raw in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.lowercased() == "none" { return nil }
            return expandPath(t)
        }
        let disableDB = (env["ZIGVEE_WEB_DB"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none")
        let dbURL: URL? = options.webDBPath ?? envDB ?? (disableDB ? nil : ZigveeDatabase.defaultDatabaseURL)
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
            TerminalIO.writeOut("  Web Suite:     http://\(cfg.host):\(server.boundPort)/portal.html  (Mail, Chat, Files, Tickets, Time Clock, Security)\n")
            TerminalIO.writeOut("  Data API:      /api/auth/login  |  /api/data[/:collection[/:id]]  |  /api/collections\n")
        }
        TerminalIO.writeOut("  Health check:  http://\(cfg.host):\(server.boundPort)/_health\n")
        TerminalIO.writeOut("Press Control+C to stop.\n")

        while server.isRunning {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
}
