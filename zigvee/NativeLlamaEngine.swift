#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Dispatch
import Foundation
#if canImport(llama)
import llama
#endif

/// Common interface for both in-process `NativeLlamaEngine` and optional HTTP `--url` `ChatClient`.
protocol ChatBackend: AnyObject {
    var temperature: Double { get set }
    var maxTokens: Int { get set }
    var showThinking: Bool { get set }
    var enableThinking: Bool { get set }
    var enableTools: Bool { get set }

    func streamOnce(
        messages: [[String: Any]],
        printPrefix: Bool
    ) async throws -> StreamTurnResult
}

/// Callback-based streaming hooks for GUI and CLI consumers.
struct StreamCallbacks: Sendable {
    var onThinking: (@Sendable (String) -> Void)?
    var onContent: (@Sendable (String) -> Void)?
}

#if canImport(llama)
/// In-process Swift wrapper over `llama.cpp` (`llama.xcframework`) with Metal acceleration.
actor NativeLlamaActor {
    private let resourceLock = NSLock()
    private let abortLock = NSLock()
    private nonisolated(unsafe) var abortRequested = false
    private nonisolated(unsafe) var model: OpaquePointer?
    private nonisolated(unsafe) var context: OpaquePointer?
    private nonisolated(unsafe) var vocab: OpaquePointer?
    private nonisolated(unsafe) var batch: OpaquePointer?
    private nonisolated(unsafe) var isClosed = false
    private var cachedTokens: [llama_token] = []
    private let ctxSize: Int32
    private let batchSize: Int32 = 512
    private let templateFamily: ChatTemplateFamily

    private static var backendInitialized = false
    private static let initLock = NSLock()

    static func shutdownBackend() {
        initLock.lock()
        defer { initLock.unlock() }
        if backendInitialized {
            llama_backend_free()
            backendInitialized = false
        }
    }

    static func configureLogging(verbose: Bool) {
        if verbose {
            llama_log_set(nil, nil)
        } else {
            llama_log_set({ _, _, _ in }, nil)
        }
    }

    static func prepareBackend(verbose: Bool = false) {
        initLock.lock()
        defer { initLock.unlock() }
        guard !backendInitialized else { return }
        configureLogging(verbose: verbose)
        llama_backend_init()
        backendInitialized = true
    }

    init(
        modelPath: URL,
        ctxSize: Int = 4096,
        gpuLayers: Int32 = 99,
        verbose: Bool = false
    ) throws {
        Self.prepareBackend(verbose: verbose)

        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = gpuLayers

        guard let loadedModel = llama_model_load_from_file(modelPath.path, modelParams) else {
            throw NSError(
                domain: "NativeLlamaEngine",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to load GGUF model at \(modelPath.path)"]
            )
        }

        #if os(macOS)
        let nThreads = Int32(max(1, min(6, ProcessInfo.processInfo.processorCount - 2)))
        #else
        let nThreads = Int32(max(1, ProcessInfo.processInfo.processorCount))
        #endif
        var ctxParams = llama_context_default_params()
        ctxParams.n_ctx = UInt32(ctxSize)
        ctxParams.n_batch = UInt32(batchSize)
        ctxParams.n_ubatch = 256
        ctxParams.n_threads = nThreads
        ctxParams.n_threads_batch = nThreads
        #if os(macOS)
        ctxParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        #else
        ctxParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
        #endif
        ctxParams.type_k = GGML_TYPE_Q8_0
        ctxParams.type_v = GGML_TYPE_Q8_0

        guard let loadedContext = llama_init_from_model(loadedModel, ctxParams) else {
            llama_model_free(loadedModel)
            throw NSError(
                domain: "NativeLlamaEngine",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize Metal llama context (try lowering --ctx-size or closing heavy apps)."]
            )
        }

        guard let loadedVocab = llama_model_get_vocab(loadedModel),
              let loadedBatch = llama_batch_ext_init(loadedContext) else {
            llama_free(loadedContext)
            llama_model_free(loadedModel)
            throw NSError(
                domain: "NativeLlamaEngine",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize llama vocab or batch."]
            )
        }

        self.model = loadedModel
        self.context = loadedContext
        self.vocab = loadedVocab
        self.batch = loadedBatch
        self.ctxSize = Int32(llama_n_ctx(loadedContext))

        // Auto-detect chat template family (Qwen/ChatML, Google Gemma, Microsoft Phi-4, Llama 3) from GGUF metadata
        var archBuf = [CChar](repeating: 0, count: 128)
        let archLen = llama_model_meta_val_str(loadedModel, "general.architecture", &archBuf, archBuf.count)
        let archStr = archLen > 0 ? String(cString: archBuf) : nil
        let tmplPtr = llama_model_chat_template(loadedModel, nil)
        let tmplStr = tmplPtr.map { String(cString: $0) }
        self.templateFamily = ChatTemplateFamily.detect(architecture: archStr, template: tmplStr)
    }

    /// Immediately signals any running `generate()` loop to stop at the next batch/token boundary.
    nonisolated func requestAbort() {
        abortLock.lock()
        abortRequested = true
        abortLock.unlock()
    }

    private nonisolated func clearAbortFlag() {
        abortLock.lock()
        abortRequested = false
        abortLock.unlock()
    }

    private nonisolated func shouldAbort() -> Bool {
        if Task.isCancelled { return true }
        abortLock.lock()
        let flag = abortRequested
        abortLock.unlock()
        return flag
    }

    /// Safely frees the llama batch, context, and model (and Metal residency sets) synchronously.
    /// Must be called before `exit()` / app termination to prevent `ggml_metal_rsets_free` abort.
    nonisolated func releaseResourcesSync() {
        requestAbort()
        resourceLock.lock()
        defer { resourceLock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        if let b = batch {
            llama_batch_ext_free(b)
            batch = nil
        }
        if let c = context {
            llama_free(c)
            context = nil
        }
        if let m = model {
            llama_model_free(m)
            model = nil
        }
        vocab = nil
    }

    deinit {
        releaseResourcesSync()
    }

    func resetCache() {
        cachedTokens.removeAll()
        resourceLock.lock()
        defer { resourceLock.unlock() }
        if let ctx = context, let mem = llama_get_memory(ctx) {
            llama_memory_clear(mem, true)
        }
    }

    func modelDescription() -> String {
        resourceLock.lock()
        defer { resourceLock.unlock() }
        guard let m = model else { return "Unloaded" }
        var buf = [CChar](repeating: 0, count: 256)
        let n = llama_model_desc(m, &buf, buf.count)
        guard n > 0 else { return "GGUF Model" }
        return String(cString: buf)
    }

    func generate(
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        enableThinking: Bool,
        topP: Double = 0.95,
        topK: Int = 40,
        callbacks: StreamCallbacks
    ) throws -> (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool) {
        resourceLock.lock()
        defer { resourceLock.unlock() }
        guard !isClosed, let context, let vocab, let batch else {
            return ("", "", [], [:], true)
        }
        clearAbortFlag()
        let promptTokens = fitPromptToContext(
            messages: messages,
            tools: tools,
            enableThinking: enableThinking,
            vocab: vocab
        )
        guard !promptTokens.isEmpty else {
            throw NSError(domain: "NativeLlamaEngine", code: 4, userInfo: [NSLocalizedDescriptionKey: "Prompt tokenized to 0 tokens."])
        }
        guard promptTokens.count < Int(ctxSize) - 16 else {
            throw NSError(
                domain: "NativeLlamaEngine",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Prompt (\(promptTokens.count) tokens) exceeds context window (\(ctxSize)). Clear chat or raise Context Window in Controls (⌥⌘\\) / --ctx-size."]
            )
        }

        // Reuse common prefix in KV cache when supported; safely clear for hybrid recurrent layers if rollback fails.
        var commonPrefix = 0
        let maxShared = min(cachedTokens.count, promptTokens.count)
        while commonPrefix < maxShared && cachedTokens[commonPrefix] == promptTokens[commonPrefix] {
            commonPrefix += 1
        }
        // Always evaluate at least 1 token so logits exist for sampling
        if commonPrefix == promptTokens.count && commonPrefix > 0 {
            commonPrefix -= 1
        }

        if let mem = llama_get_memory(context) {
            if commonPrefix < cachedTokens.count {
                if commonPrefix == 0 || !llama_memory_seq_rm(mem, 0, Int32(commonPrefix), -1) {
                    llama_memory_clear(mem, false)
                    commonPrefix = 0
                }
            }
        } else {
            commonPrefix = 0
        }

        // Prompt evaluation in chunks of batchSize
        let tPromptStart = DispatchTime.now().uptimeNanoseconds
        let newPromptCount = promptTokens.count - commonPrefix
        var pos = commonPrefix
        while pos < promptTokens.count {
            if shouldAbort() {
                cachedTokens = Array(promptTokens.prefix(pos))
                return ("", "", [], [:], true)
            }
            let chunkEnd = min(pos + Int(batchSize), promptTokens.count)
            llama_batch_ext_clear(batch)
            for i in pos..<chunkEnd {
                let idx = llama_batch_ext_add_token(batch, 0, promptTokens[i])
                var p = Int32(i)
                llama_batch_ext_set_pos(batch, idx, &p)
                llama_batch_ext_set_output_logits(batch, idx, i == promptTokens.count - 1)
            }
            let rc = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
            guard rc == 0 else {
                cachedTokens.removeAll()
                if let mem = llama_get_memory(context) { llama_memory_clear(mem, true) }
                throw NSError(
                    domain: "NativeLlamaEngine",
                    code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: "Metal prompt decode failed (code \(rc))."]
                )
            }
            pos = chunkEnd
        }
        let tPromptEnd = DispatchTime.now().uptimeNanoseconds

        var currentTokens = promptTokens

        // Configure sampler chain
        let sparams = llama_sampler_chain_default_params()
        guard let sampler = llama_sampler_chain_init(sparams) else {
            throw NSError(domain: "NativeLlamaEngine", code: 6, userInfo: [NSLocalizedDescriptionKey: "Failed to create llama sampler."])
        }
        defer { llama_sampler_free(sampler) }

        if temperature <= 0.001 {
            llama_sampler_chain_add(sampler, llama_sampler_init_greedy())
        } else {
            llama_sampler_chain_add(sampler, llama_sampler_init_top_k(Int32(max(1, topK))))
            llama_sampler_chain_add(sampler, llama_sampler_init_top_p(Float(min(1.0, max(0.05, topP))), 1))
            llama_sampler_chain_add(sampler, llama_sampler_init_min_p(0.05, 1))
            llama_sampler_chain_add(sampler, llama_sampler_init_temp(Float(temperature)))
            llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32.random(in: 0..<UInt32.max)))
        }

        let splitter = StreamTagSplitter(startsInThinking: templateFamily.usesQwenThinkingPrefill && enableThinking)
        var pendingUTF8: [UInt8] = []
        var generatedCount = 0
        var interrupted = false
        let limit = min(maxTokens, Int(ctxSize) - currentTokens.count - 1)

        let tGenStart = DispatchTime.now().uptimeNanoseconds

        for _ in 0..<max(0, limit) {
            if shouldAbort() {
                interrupted = true
                break
            }

            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) {
                break
            }

            generatedCount += 1
            let pieceBytes = tokenToBytes(token: token, vocab: vocab)
            pendingUTF8.append(contentsOf: pieceBytes)

            if let decoded = decodeValidUTF8(&pendingUTF8), !decoded.isEmpty {
                splitter.push(
                    decoded,
                    onThinking: { callbacks.onThinking?($0) },
                    onContent: { callbacks.onContent?($0) }
                )
            }

            // Prepare next decode step
            let nextPos = Int32(currentTokens.count)
            currentTokens.append(token)

            llama_batch_ext_clear(batch)
            let idx = llama_batch_ext_add_token(batch, 0, token)
            var p = nextPos
            llama_batch_ext_set_pos(batch, idx, &p)
            llama_batch_ext_set_output_logits(batch, idx, true)

            let rc = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
            if rc != 0 {
                cachedTokens.removeAll()
                if let mem = llama_get_memory(context) { llama_memory_clear(mem, true) }
                throw NSError(
                    domain: "NativeLlamaEngine",
                    code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: "Metal token decode failed (code \(rc))."]
                )
            }
        }

        if !pendingUTF8.isEmpty {
            let leftover = String(decoding: pendingUTF8, as: UTF8.self)
            splitter.push(
                leftover,
                onThinking: { callbacks.onThinking?($0) },
                onContent: { callbacks.onContent?($0) }
            )
            pendingUTF8.removeAll()
        }
        splitter.finish(
            onThinking: { callbacks.onThinking?($0) },
            onContent: { callbacks.onContent?($0) }
        )

        let tGenEnd = DispatchTime.now().uptimeNanoseconds
        cachedTokens = currentTokens

        let promptSec = max(0.0001, Double(tPromptEnd - tPromptStart) / 1_000_000_000.0)
        let genSec = max(0.0001, Double(tGenEnd - tGenStart) / 1_000_000_000.0)
        let timings: [String: Any] = [
            "prompt_n": newPromptCount,
            "prompt_per_second": Double(newPromptCount) / promptSec,
            "predicted_n": generatedCount,
            "predicted_per_second": Double(generatedCount) / genSec
        ]

        let (visibleText, toolCalls) = QwenChatFormatter.extractToolCalls(from: splitter.fullResponse)
        return (visibleText, splitter.fullThinking.trimmingCharacters(in: .whitespacesAndNewlines), toolCalls, timings, interrupted)
    }

    /// Automatically fits a conversation (+ large attached files) into the active `ctxSize` window
    /// by dropping oldest history turns first and, if still oversized, trimming the longest message content.
    private func fitPromptToContext(
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        enableThinking: Bool,
        vocab: OpaquePointer
    ) -> [llama_token] {
        let reserve = min(256, max(32, Int(ctxSize) / 4))
        let targetLimit = max(32, Int(ctxSize) - reserve)

        func encode(_ msgs: [[String: Any]]) -> [llama_token] {
            let formatted = QwenChatFormatter.formatPrompt(
                messages: msgs,
                tools: tools,
                enableThinking: enableThinking,
                family: templateFamily
            )
            return tokenize(text: formatted, vocab: vocab, addSpecial: true, parseSpecial: true)
        }

        var working = messages
        var tokens = encode(working)
        if tokens.count <= targetLimit {
            return tokens
        }

        // Pass 1: Drop oldest non-system messages while keeping system prompt + latest turn
        let hasSystem = (working.first?["role"] as? String) == "system"
        let minCount = hasSystem ? 2 : 1
        while tokens.count > targetLimit && working.count > minCount {
            let removeIdx = hasSystem ? 1 : 0
            working.remove(at: removeIdx)
            tokens = encode(working)
        }
        if tokens.count <= targetLimit {
            return tokens
        }

        // Pass 2: Still too large (e.g. a large attached file) — trim the longest non-system message content
        let startIdx = hasSystem ? 1 : 0
        for _ in 0..<8 {
            if tokens.count <= targetLimit { break }
            guard let longestIdx = (startIdx..<working.count).max(by: {
                ((working[$0]["content"] as? String)?.count ?? 0) < ((working[$1]["content"] as? String)?.count ?? 0)
            }),
            let text = working[longestIdx]["content"] as? String,
            text.count > 200 else {
                break
            }
            let ratio = Double(targetLimit) / Double(max(tokens.count, targetLimit + 1))
            let newLen = max(160, Int(Double(text.count) * min(0.82, ratio * 0.90)))
            let trimmed = String(text.prefix(newLen))
                + "\n\n[... content trimmed to fit \(ctxSize)-token local context window ...]"
            working[longestIdx]["content"] = trimmed
            tokens = encode(working)
        }

        return tokens
    }

    private func tokenize(text: String, vocab: OpaquePointer, addSpecial: Bool, parseSpecial: Bool) -> [llama_token] {
        let utf8Count = Int32(text.utf8.count)
        let capacity = Int(utf8Count) + 16
        var tokens = [llama_token](repeating: 0, count: capacity)
        let count = text.withCString { cstr in
            llama_tokenize(vocab, cstr, utf8Count, &tokens, Int32(capacity), addSpecial, parseSpecial)
        }
        if count < 0 {
            let needed = Int(-count)
            tokens = [llama_token](repeating: 0, count: needed)
            let actual = text.withCString { cstr in
                llama_tokenize(vocab, cstr, utf8Count, &tokens, Int32(needed), addSpecial, parseSpecial)
            }
            return actual > 0 ? Array(tokens.prefix(Int(actual))) : []
        }
        return Array(tokens.prefix(Int(count)))
    }

    private func tokenToBytes(token: llama_token, vocab: OpaquePointer) -> [UInt8] {
        var buf = [CChar](repeating: 0, count: 32)
        var n = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, false)
        if n < 0 {
            buf = [CChar](repeating: 0, count: Int(-n) + 1)
            n = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, false)
        }
        guard n > 0 else { return [] }
        return buf.prefix(Int(n)).map { UInt8(truncatingIfNeeded: $0) }
    }

    private func decodeValidUTF8(_ bytes: inout [UInt8]) -> String? {
        if let str = String(bytes: bytes, encoding: .utf8) {
            bytes.removeAll(keepingCapacity: true)
            return str
        }
        // Check if a trailing partial multi-byte UTF-8 sequence is incomplete (keep last 1..3 bytes)
        let maxTrim = min(3, bytes.count - 1)
        if maxTrim > 0 {
            for trim in 1...maxTrim {
                let prefix = bytes.prefix(bytes.count - trim)
                if let str = String(bytes: prefix, encoding: .utf8) {
                    bytes.removeFirst(bytes.count - trim)
                    return str
                }
            }
        }
        return nil
    }
}
#else
/// Lightweight stub used when building the Linux CLI/Web/MCP server without `libllama`.
actor NativeLlamaActor {
    static func shutdownBackend() {}
    static func configureLogging(verbose: Bool) {}

    init(
        modelPath: URL,
        ctxSize: Int = 4096,
        gpuLayers: Int32 = 0,
        verbose: Bool = false
    ) throws {
        throw NSError(
            domain: "NativeLlamaEngine",
            code: 99,
            userInfo: [NSLocalizedDescriptionKey: "This local-ai binary was built without libllama (in-process GGUF inference unavailable). Use --serve-web, --url, or --serve-mcp --mcp-upstream."]
        )
    }

    nonisolated func requestAbort() {}
    nonisolated func releaseResourcesSync() {}
    func resetCache() {}
    func modelDescription() -> String { "Unavailable (built without libllama)" }

    func generate(
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        temperature: Double,
        maxTokens: Int,
        enableThinking: Bool,
        topP: Double = 0.95,
        topK: Int = 40,
        callbacks: StreamCallbacks
    ) throws -> (content: String, thinking: String, toolCalls: [ToolCallItem], timings: [String: Any], interrupted: Bool) {
        throw NSError(
            domain: "NativeLlamaEngine",
            code: 99,
            userInfo: [NSLocalizedDescriptionKey: "In-process GGUF inference is not enabled in this build."]
        )
    }
}
#endif

/// CLI-compatible ChatBackend wrapping `NativeLlamaActor` for terminal streaming.
final class NativeLlamaBackend: ChatBackend {
    let engine: NativeLlamaActor
    var temperature: Double
    var maxTokens: Int
    var showThinking: Bool
    var enableThinking: Bool
    var enableTools: Bool

    init(
        engine: NativeLlamaActor,
        temperature: Double = 0.7,
        maxTokens: Int = 2048,
        showThinking: Bool = true,
        enableThinking: Bool = true,
        enableTools: Bool = true
    ) {
        self.engine = engine
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.showThinking = showThinking
        self.enableThinking = enableThinking
        self.enableTools = enableTools
    }

    func streamOnce(
        messages: [[String: Any]],
        printPrefix: Bool
    ) async throws -> StreamTurnResult {
        final class PrintState: @unchecked Sendable {
            let lock = NSLock()
            var inThinking = false
            var sawContent = false
        }
        let state = PrintState()
        let showThink = showThinking

        let callbacks = StreamCallbacks(
            onThinking: { chunk in
                guard showThink else { return }
                state.lock.lock()
                if !state.inThinking {
                    if printPrefix {
                        TerminalIO.writeOut(ANSI.style(ANSI.dim, "thinking... "))
                    }
                    state.inThinking = true
                }
                state.lock.unlock()
                TerminalIO.writeOut(ANSI.style(ANSI.dim, chunk))
            },
            onContent: { chunk in
                state.lock.lock()
                if state.inThinking {
                    TerminalIO.writeOut("\n\n")
                    state.inThinking = false
                }
                var toPrint = chunk
                if !state.sawContent {
                    if printPrefix {
                        TerminalIO.writeOut(ANSI.style("\(ANSI.bold);\(ANSI.green)", "AI> "))
                    }
                    toPrint = chunk.replacingOccurrences(of: #"^\n+"#, with: "", options: .regularExpression)
                    state.sawContent = true
                }
                state.lock.unlock()
                TerminalIO.writeOut(toPrint)
            }
        )

        let res = try await engine.generate(
            messages: messages,
            tools: enableTools ? LocalTools.activeSchema : nil,
            temperature: temperature,
            maxTokens: maxTokens,
            enableThinking: enableThinking,
            callbacks: callbacks
        )

        if res.interrupted {
            TerminalIO.writeOut(ANSI.style(ANSI.yellow, "\n[generation stopped]"))
        }
        if state.sawContent || state.inThinking || res.interrupted {
            TerminalIO.writeOut("\n")
        }

        return StreamTurnResult(
            content: res.content,
            toolCalls: res.toolCalls,
            timings: res.timings,
            interrupted: res.interrupted
        )
    }
}
