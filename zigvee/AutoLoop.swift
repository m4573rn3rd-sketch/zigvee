#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - 100% Swift Local AI Self-Improvement, Episodic Memory & Overnight Loop (`zigvee --autoloop`)

struct AutoLoopTask: Sendable {
    enum Mode: String, Sendable {
        case searchReplace
        case appendTest
        case appendExtension
        /// Rewrites `original`, a whole function or excerpt.
        case replaceSnippet
    }

    let id: String
    let category: String // feature | polish | test | docs
    let mode: Mode
    let title: String
    let file: String
    let preserveSearch: Bool
    let requireXcode: Bool
    let skipIfContains: String?
    let extensionTypeName: String?
    let original: String?
    let prompt: String

    init(
        id: String,
        category: String,
        mode: Mode,
        title: String,
        file: String,
        preserveSearch: Bool,
        requireXcode: Bool,
        skipIfContains: String?,
        extensionTypeName: String? = nil,
        original: String? = nil,
        prompt: String
    ) {
        self.id = id
        self.category = category
        self.mode = mode
        self.title = title
        self.file = file
        self.preserveSearch = preserveSearch
        self.requireXcode = requireXcode
        self.skipIfContains = skipIfContains
        self.extensionTypeName = extensionTypeName
        self.original = original
        self.prompt = prompt
    }
}

private final class LiveStreamSink: @unchecked Sendable {
    private let lock = NSLock()
    private let database: ZigveeDatabase
    private var buffer: String = ""
    private var lastFlush: Date = .distantPast

    init(database: ZigveeDatabase) {
        self.database = database
    }

    func append(_ chunk: String, flushNow: Bool = false) {
        lock.lock()
        buffer.append(chunk)
        if buffer.count > 12_000 {
            buffer = String(buffer.suffix(12_000))
        }
        let now = Date()
        let shouldFlush = flushNow || now.timeIntervalSince(lastFlush) >= 0.6
        let snap = shouldFlush ? buffer : nil
        if shouldFlush { lastFlush = now }
        lock.unlock()
        if let snap {
            try? database.setKV(namespace: "autoloop", key: "live_stream", json: snap)
        }
    }

    func reset(header: String) {
        lock.lock()
        buffer = header
        lastFlush = Date()
        lock.unlock()
        try? database.setKV(namespace: "autoloop", key: "live_stream", json: header)
    }
}

enum AutoLoop {
    static let lessonsTopic = "autoloop-swift-lessons.md"
    static let insertMarker = "    // AUTOLOOP_INSERT_TESTS_HERE"
    static let defaultModelFile = "Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf"
    static let fallbackModelFile = "Qwen2.5-Coder-7B-Instruct-Q3_K_M.gguf"
    static let maxInjectedLessons = 24
    /// Whole-reply limit for a remote model. A Raspberry Pi needs over 15 minutes for the longest replies.
    static let remoteReplyTimeoutSeconds = 1800

    static let seedLessons: [String] = [
        "Always explicitly annotate Float arrays in Swift (`let xs: [Float] = [...]`) because decimal literals default to `[Double]`.",
        "`XCTAssertEqual(_:_:accuracy:)` works only on scalar `Float`/`Double`, NOT arrays — compare elements inside `for (a, b) in zip(xs, ys)`.",
        "In `<<<SEARCH` / `===REPLACE` edits, KEEP all existing lines unless explicitly asked to replace them — never drop existing CLI flags or options.",
        "Place new methods AFTER the previous method's closing `}` at class/enum scope, never nested inside a loop or `if` block.",
        "Never delete local variables (like `let tStart = Date()`) that downstream lines reference, and call `static` methods on the type (`DesktopApp.isValidConversationID(...)`, `GGUFInspector.inspect(...)`), never on an instance.",
        "Swift Foundation has NO `TemporaryDirectory` type — always create temp folders with `let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: tmp) }`.",
        "`MusicGenrePreset` requires ALL 8 arguments in exact order: `id`, `name`, `caption`, `bpm`, `keyScale`, `timeSignature`, `vocalGender`, `sampleLyrics`.",
        "When editing a Swift closure or `Task` block with `<<<SEARCH`/`===REPLACE`, keep every opening `{` and closing `}` balanced — never add or drop a `}`.",
        "`BuiltInWebServer` exposes `server.boundPort` (NOT `server.port` and NOT `server.host`); build loopback URLs as `\"http://127.0.0.1:\\(server.boundPort)\"` and mark HTTP test methods `async throws` when using `try await URLSession.shared.data(for:)`.",
        "`MemoryStore` is initialized with `MemoryStore(directory: tmpURL)` (NOT `MemoryStore()` or `baseDirectory:`); `appendEntry` returns `URL`, `forget` returns `Int`, and `read` returns `String`.",
        "`CLIOptions` uses `.temperature` (NOT `.temp`), and `CLIOptions.parse([\"zigvee\"])` succeeds with defaults — test errors with an unknown flag like `\"--unknown-xyz\"` or out-of-range `--temp \"5.0\"`.",
        "`ChatTemplateFamily.detect(architecture:template:)` lives on `ChatTemplateFamily` (NOT `QwenChatFormatter`); its cases are ONLY `.qwenChatML`, `.gemma`, `.phi4`, `.llama3` (NO `.unknown` case).",
        "`ZigveeCrypto.hashPassword` / `verifyPassword` live on `ZigveeCrypto` (NOT `SQLiteStore`); `SQLiteStore` initializes with `SQLiteStore(databaseURL:)` (NOT `directory:`).",
        "Swift Foundation `URL` has NO `.write(to:)` method — write files with `try \"text\".write(to: fileURL, atomically: true, encoding: .utf8)` or `try Data(...).write(to: fileURL)`.",
        "`URLSession.shared.data(for:)` returns a plain `URLResponse` — read the status with `(resp as? HTTPURLResponse)?.statusCode`.",
        "NEVER invent types: Zigvee has no `CLIError`, `CLIOptionsParser` or `Database`. `CLIOptions.parse` throws `NSError`; new code that must throw should use `NSError(domain:code:userInfo:)`.",
        "Tuples and `Any` are not `Equatable` — compare each tuple element in its own `XCTAssertEqual`, and use `XCTAssertNil` for nil checks.",
        "In `MemoryStore`, an empty topic is stored in the file `MEMORY.md`, but `MemoryFileInfo.topic` reports it as `memory`. Hyphenated topics are valid; `..`, `/` and `\\` throw `.invalidTopic`; only a blank entry throws `.emptyEntry`. `MemoryFileInfo` has `name`, `topic`, `url`, `bytes`, `modifiedDate`.",
        "`LocalRAG.chunkText` never uses chunks smaller than 120 characters, whatever `maxChars` is; do not guess exact chunk counts.",
        "Write nested types with their parent, e.g. `BuiltInWebServer.ParsedHTTPRequest`, not `ParsedHTTPRequest`."
    ]

    /// Lessons older versions derived from the model's own wrong guesses.
    private static func isJunkLesson(_ rule: String) -> Bool {
        rule.contains("SwiftDriver") || rule.contains("SwiftCompile normal") || rule.contains("drop or rename `REPLACE`")
            || rule.contains("isValidMIMEType") || rule.hasPrefix("Check exact behavior for `")
            || rule.contains("declared in scope when editing snippets")
            || rule.contains("treats an empty topic as MEMORY.md and accepts")
    }

    static let forbiddenPatterns: [String] = [
        "sk-[A-Za-z0-9]{20,}",
        "AIza[0-9A-Za-z\\-_]{30,}",
        "ghp_[A-Za-z0-9]{20,}",
        "-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----"
    ]

    // MARK: - Curated Feature, Polish, Docs & Regression Pack

    static let curatedTasks: [AutoLoopTask] = [
        AutoLoopTask(
            id: "feat_fix_swift6_warning_optimizer",
            category: "polish",
            mode: .searchReplace,
            title: "Eliminate Swift 6 Sendable capture warnings in ModelOptimizer.swift",
            file: "zigvee/ModelOptimizer.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "final class BenchmarkMetricsBox",
            prompt: """
            Eliminate the Swift 6 `SendableClosureCaptures` compiler warnings in `ModelBenchmarker.runLocalBenchmark` (`zigvee/ModelOptimizer.swift`).

            Exact existing lines in `zigvee/ModelOptimizer.swift`:
                    let tStart = Date()
                    let firstTokenLock = NSLock()
                    var firstTokenDate: Date? = nil
                    var generatedChars = 0

                    let callbacks = StreamCallbacks(
                        onContent: { tok in
                            firstTokenLock.lock()
                            if firstTokenDate == nil { firstTokenDate = Date() }
                            generatedChars += tok.count
                            firstTokenLock.unlock()
                        }
                    )

                    let result = try await actor.generate(
                        messages: [
                            ["role": "system", "content": "You are a concise technical assistant."],
                            ["role": "user", "content": standardPrompt]
                        ],
                        tools: nil,
                        temperature: 0.2,
                        maxTokens: maxTokens,
                        enableThinking: false,
                        callbacks: callbacks
                    )

                    let totalElapsed = max(0.001, Date().timeIntervalSince(tStart))
                    let ttftMs = (firstTokenDate?.timeIntervalSince(tStart) ?? totalElapsed) * 1000.0
                    let promptToks = (result.timings["prompt_n"] as? Int) ?? 32
                    let genToks = (result.timings["predicted_n"] as? Int) ?? max(1, generatedChars / 4)

            KEEP `let tStart = Date()`, `let totalElapsed`, `let ttftMs`, `let promptToks`, and `let genToks` with the EXACT same names!
            Define a local `final class BenchmarkMetricsBox: @unchecked Sendable` (with `private let lock = NSLock()`, `private var firstDate: Date?`, `private var chars = 0`, `func record(_ n: Int)`, `func snapshot() -> (Date?, Int)`), capture `let box = BenchmarkMetricsBox()` in `onContent`, then unpack `let (firstTokenDate, generatedChars) = box.snapshot()` right before `let totalElapsed`.

            Output ONLY this exact format:
            <<<SEARCH
            <exact existing lines>
            ===REPLACE
            <clean Swift replacement>
            >>>END
            """
        ),
        AutoLoopTask(
            id: "feat_cli_db_stats_and_json_handler",
            category: "feature",
            mode: .searchReplace,
            title: "Implement `zigvee --db-stats` (with `--json` support) in Zigvee.swift",
            file: "zigvee/Zigvee.swift",
            preserveSearch: true,
            requireXcode: false,
            skipIfContains: "if options.showDBStats",
            prompt: """
            Add `if options.showDBStats { ... return }` right BEFORE `if let ragQuery = options.ragSearchQuery` in `zigvee/Zigvee.swift`.
            Inside `if options.showDBStats`:
            - `let db = try ZigveeDatabase.shared()`
            - `let counts = db.tableCounts()`
            - `let rag = db.ragStats()`
            - `let savings = db.localTokenSavingsSummary()`
            - `let attrs = try? FileManager.default.attributesOfItem(atPath: db.databaseURL.path)`
            - `let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0`
            - If `options.jsonOutput`: serialize `["database": db.databaseURL.path, "sizeBytes": sizeBytes, "fts5Available": rag.fts5Available, "localTokensSaved": savings.totalTokens, "estimatedUSDSaved": savings.estimatedUSDSaved, "tables": counts]` via `JSONSerialization.data(withJSONObject:options:[.prettyPrinted, .sortedKeys])` and print via `TerminalIO.writeOut(...)`.
            - Else: print DB path, size in KB, FTS5 status, local tokens saved, and sorted `table: count` lines via `TerminalIO.writeOut(...)`.

            Exact existing lines in `zigvee/Zigvee.swift` (KEEP all 3 lines unchanged at the end of REPLACE!):
                    if let ragQuery = options.ragSearchQuery {
                        do {
                            let db = try ZigveeDatabase.shared()

            Output ONLY this exact format:
            <<<SEARCH
                    if let ragQuery = options.ragSearchQuery {
                        do {
                            let db = try ZigveeDatabase.shared()
            ===REPLACE
            <new `if options.showDBStats { ... }` block, then the exact 3 SEARCH lines unchanged>
            >>>END
            """
        ),
        AutoLoopTask(
            id: "feat_cli_inspect_json_mode",
            category: "feature",
            mode: .searchReplace,
            title: "Add `--json` output mode to `zigvee --inspect-model`",
            file: "zigvee/Zigvee.swift",
            preserveSearch: true,
            requireXcode: false,
            skipIfContains: "r.toJSON()",
            prompt: """
            Add `--json` output inside `if let inspectURL = options.inspectModelPath` in `zigvee/Zigvee.swift`.
            Right after `let r = try GGUFInspector.inspect(url: inspectURL)`, add:
            if options.jsonOutput,
               let jsonData = try? JSONSerialization.data(withJSONObject: r.toJSON(), options: [.prettyPrinted, .sortedKeys]),
               let jsonStr = String(data: jsonData, encoding: .utf8) {
                TerminalIO.writeOut(jsonStr + "\\n")
                return
            }

            Exact existing lines in `zigvee/Zigvee.swift` (KEEP all 4 lines intact!):
                    if let inspectURL = options.inspectModelPath {
                        do {
                            let r = try GGUFInspector.inspect(url: inspectURL)
                            let sizeMB = String(format: "%.1f MB", Double(r.fileSizeBytes) / (1024.0 * 1024.0))

            Output ONLY this exact format:
            <<<SEARCH
                    if let inspectURL = options.inspectModelPath {
                        do {
                            let r = try GGUFInspector.inspect(url: inspectURL)
                            let sizeMB = String(format: "%.1f MB", Double(r.fileSizeBytes) / (1024.0 * 1024.0))
            ===REPLACE
            <updated lines preserving all 4 original lines>
            >>>END
            """
        ),
        AutoLoopTask(
            id: "feat_cli_benchmark_history_json",
            category: "feature",
            mode: .searchReplace,
            title: "Add `--json` output mode to `zigvee --benchmark-history`",
            file: "zigvee/Zigvee.swift",
            preserveSearch: true,
            requireXcode: false,
            skipIfContains: "list.map { $0.toJSON() }",
            prompt: """
            Add `--json` output inside `if options.showBenchmarkHistory` in `zigvee/Zigvee.swift`.
            Right after `let list = db?.listModelBenchmarks(limit: 30) ?? []`, if `options.jsonOutput` is true, print `["count": list.count, "benchmarks": list.map { $0.toJSON() }]` as pretty JSON via `JSONSerialization` and `return`.

            Exact existing lines in `zigvee/Zigvee.swift` (KEEP all 3 lines intact!):
                    if options.showBenchmarkHistory {
                        let db = try? ZigveeDatabase.shared()
                        let list = db?.listModelBenchmarks(limit: 30) ?? []

            Output ONLY this exact format:
            <<<SEARCH
                    if options.showBenchmarkHistory {
                        let db = try? ZigveeDatabase.shared()
                        let list = db?.listModelBenchmarks(limit: 30) ?? []
            ===REPLACE
            <updated lines preserving all 3 original lines>
            >>>END
            """
        ),
        AutoLoopTask(
            id: "feat_fix_swift6_async_sleep_video",
            category: "polish",
            mode: .searchReplace,
            title: "Fix Swift 6 async warning in VideoStudio.swift (`Thread.sleep` -> `Task.sleep`)",
            file: "ZigveeGUI/VideoStudio.swift",
            preserveSearch: false,
            requireXcode: true,
            skipIfContains: "try await Task.sleep(nanoseconds: 5_000_000)",
            prompt: """
            Replace `Thread.sleep(forTimeInterval: 0.005)` inside the async `Task.detached` loop in `ZigveeGUI/VideoStudio.swift` with `try await Task.sleep(nanoseconds: 5_000_000)` to eliminate the Swift 6 concurrency warning.

            Exact existing lines in `ZigveeGUI/VideoStudio.swift`:
                        for frameIdx in 0..<totalFrames {
                            try Task.checkCancellation()
                            while !input.isReadyForMoreMediaData {
                                Thread.sleep(forTimeInterval: 0.005)
                            }

            Output ONLY this exact format:
            <<<SEARCH
                        for frameIdx in 0..<totalFrames {
                            try Task.checkCancellation()
                            while !input.isReadyForMoreMediaData {
                                Thread.sleep(forTimeInterval: 0.005)
                            }
            ===REPLACE
            <updated lines using `try await Task.sleep(nanoseconds: 5_000_000)`>
            >>>END
            """
        ),
        AutoLoopTask(
            id: "feat_readme_zigveedb_optimizer_rag",
            category: "docs",
            mode: .searchReplace,
            title: "Document unified `zigvee.db`, AI Model Optimizer & FTS5 RAG in README.md",
            file: "README.md",
            preserveSearch: true,
            requireXcode: false,
            skipIfContains: "Unified Cross-Platform SQLite Database",
            prompt: """
            Add two concise feature bullets to the `## Features` section of `README.md` covering:
            1. **Unified Cross-Platform SQLite Database (`zigvee.db`)** — Stores chats, folders, tags, API keys, MCP servers, Markdown memory, media studio indexes, token usage & local savings, benchmarks, and MCP task history across macOS, Windows, Linux, CLI, and MCP Server with automatic legacy migration.
            2. **AI Model Optimizer, SQLite FTS5 Local RAG (`⇧⌘O`) & Local Autoloop (`--autoloop`)** — Streaming GGUF inspector, Hardware Fit auto-tuning, pure-Swift F16/Q8_0 quantization + pruning, `zigvee.db` speed benchmarks, BM25 full-text RAG search, and a 100% Swift overnight local-AI self-improvement loop with Episodic Swift Memory.

            Exact existing lines in `README.md` (KEEP both lines intact!):
            ## Features

            - **In-Process Apple Silicon Metal + Cloud APIs + Antigravity (`agy` CLI) + 100% Swift MCP & Web Servers** — Runs `.gguf` models (`Qwen3.5-4B`, `Phi-4-mini`, `Gemma 3n E2B/E4B`, `Llama 3`) locally on Metal with safe single-model switching and automatic context-window trimming, switches seamlessly to **Google Gemini**, **OpenAI ChatGPT**, **Anthropic Claude**, or **Antigravity CLI (`agy`)**, hosts/connects to a **100% Swift MCP Server (`--serve-mcp`)**, and serves `.html`/`.css`/`.js`/`.svg` websites via **`zigvee --serve-web`**.

            Output ONLY this exact format:
            <<<SEARCH
            <exact existing lines>
            ===REPLACE
            <existing lines followed by the 2 new concise feature bullets>
            >>>END
            """
        ),
        AutoLoopTask(
            id: "test_quant_nan_inf_zeros",
            category: "test",
            mode: .appendTest,
            title: "Regression test: GGMLQuantMath NaN, Inf, zero & negative edge cases",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_QuantMathEdgeCases(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_QuantMathEdgeCases() throws` for `LocalAILoopTests` (`@testable import zigvee` is already imported).
            Exact APIs:
            - `GGMLQuantMath.quantizeF16(_ input: [Float]) -> Data`
            - `GGMLQuantMath.dequantizeF16(_ data: Data, count: Int) -> [Float]`
            - `GGMLQuantMath.quantizeQ8_0(_ input: [Float]) -> Data` (34 bytes per 32-float block)
            - `GGMLQuantMath.dequantizeQ8_0(_ data: Data, count: Int) -> [Float]`
            - `GGMLQuantMath.pruneMagnitude(_ weights: inout [Float], ratio: Float) -> (zeroed: Int, threshold: Float)`

            Test:
            1) `GGMLQuantMath.quantizeQ8_0([Float](repeating: 0, count: 32))` has `count == 34` and dequantizes to all `0.0`.
            2) `let tricky: [Float] = [Float.nan, Float.infinity, -Float.infinity, 1.0]` quantized via `quantizeQ8_0` dequantizes to finite floats (`allSatisfy { $0.isFinite }`).
            3) `let nums: [Float] = [-1.5, -0.25, 0.0, 2.5]` round-tripped through `quantizeF16` / `dequantizeF16` match within `Float(0.01)` in a `for (a, b) in zip(...)` loop.
            4) `var w: [Float] = [0.1, -0.2, 0.3, -0.4, 0.5, -0.6, 0.7, -0.8]`: `pruneMagnitude(&w, ratio: 0.0).zeroed == 0`, and `pruneMagnitude(&w, ratio: 0.25).zeroed >= 2`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_db_table_counts_and_crud",
            category: "test",
            mode: .appendTest,
            title: "Regression test: ZigveeDatabase tableCounts(), CRUD & conversation search",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_ZigveeDatabaseTableCountsAndCRUD(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_ZigveeDatabaseTableCountsAndCRUD() throws` for `LocalAILoopTests`.
            Exact APIs on `ZigveeDatabase`:
            - `let db = try ZigveeDatabase(url: dbURL)`
            - `try db.setKV(namespace: String, key: String, json: String)` / `db.getKV(namespace:key:)` / `try db.deleteKV(namespace:key:)`
            - `try db.upsertAPIKey(provider: String, apiKey: String, selectedModel: String = "")` / `try db.deleteAPIKey(provider:)` / `db.getAPIKey(provider:)`
            - `try db.upsertConversation(id: String, title: String, payloadJSON: String)` / `db.searchConversations(query:limit:)` / `try db.deleteConversation(id:)`
            - `db.tableCounts() -> [String: Int]`
            - `db.close()`

            Create a temp folder with `defer { try? FileManager.default.removeItem(at: tmp) }`, test KV set/get/delete, API key upsert/get/delete, insert 2 conversations (`"c1"` and `"c2"`), assert `db.tableCounts()["conversations"] == 2` and `db.searchConversations(query:)` finds the matching one, delete `"c1"` and assert `db.tableCounts()["conversations"] == 1`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_memory_store_topics_forget",
            category: "test",
            mode: .appendTest,
            title: "Regression test: MemoryStore topics, forget, delete & traversal rejection",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_MemoryStoreTopicsAndSecurity(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_MemoryStoreTopicsAndSecurity() throws` for `LocalAILoopTests`.
            Exact APIs on `MemoryStore`:
            - `let store = MemoryStore(directory: tmpDir)`
            - `try store.appendEntry(topic: String? = nil, entry: String, date: Date = Date()) -> URL`
            - `try store.read(topic: String? = nil) -> String`
            - `try store.forget(topic: String? = nil, matching: String) -> Int`
            - `try store.deleteFile(topic: String?)`
            - `store.listFiles() -> [MemoryFileInfo]`
            - `try store.resolveFileURL(topic: String?) -> URL`

            Test:
            1) `XCTAssertThrowsError(try store.resolveFileURL(topic: "../etc/passwd"))` and `"a/b"`.
            2) `XCTAssertThrowsError(try store.appendEntry(topic: nil, entry: "   "))`.
            3) Appending 2 entries to `"Swift Notes"` creates `"swift-notes.md"`, `forget(topic: "Swift Notes", matching: ...)` returns `1`, and `deleteFile(topic: "Swift Notes")` leaves `listFiles().isEmpty`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_qwen_formatter_tool_parsing",
            category: "test",
            mode: .appendTest,
            title: "Regression test: QwenChatFormatter tool calls & truncated tag safety",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_QwenFormatterEdgeCases(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_QwenFormatterEdgeCases() throws` for `LocalAILoopTests`.
            Exact static API:
            - `QwenChatFormatter.extractToolCalls(from rawText: String) -> (visibleText: String, toolCalls: [ToolCallItem])`
            Where `ToolCallItem` has `.name: String` and `.arguments: String` (a JSON string, NOT a dictionary!).

            Test (construct the XML tag via string concatenation `"<" + "tool_call>"` and `"</" + "tool_call>"` so the tag is never stripped):
            1) `let plain = QwenChatFormatter.extractToolCalls(from: "Hello Zigvee!")` -> `plain.visibleText == "Hello Zigvee!"` and `plain.toolCalls.isEmpty`.
            2) `let openTag = "<" + "tool_call>"; let closeTag = "</" + "tool_call>"`
            3) `let trunc = QwenChatFormatter.extractToolCalls(from: openTag + "<function=read_file>")` -> `trunc.toolCalls.isEmpty` and `!trunc.visibleText.contains(openTag)`.
            4) `let valid = QwenChatFormatter.extractToolCalls(from: openTag + "\\n<function=list_dir>\\n<parameter=path>.</parameter>\\n</function>\\n" + closeTag)` -> `valid.toolCalls.count == 1`, `valid.toolCalls[0].name == "list_dir"`, and `valid.toolCalls[0].arguments.contains(".")`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_desktop_tags_and_ids",
            category: "test",
            mode: .appendTest,
            title: "Regression test: DesktopApp static ID validation, tags & MCP URL sanitization",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_DesktopValidationAndTags(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_DesktopValidationAndTags() throws` for `LocalAILoopTests`.
            Exact STATIC APIs on `DesktopApp` (call on the type `DesktopApp.`, NOT an instance!):
            - `DesktopApp.isValidConversationID(_ id: String) -> Bool`
            - `DesktopApp.normalizeTags(_ raw: [String]) -> [String]`
            - `DesktopApp.mcpEndpoints(from raw: String) -> (mcpURL: URL, baseURL: URL)?`

            Test:
            1) `DesktopApp.isValidConversationID` rejects `""`, `"../evil"`, `"has space"`, and `String(repeating: "a", count: 65)`, while accepting `"chat-123-ABC"`.
            2) `DesktopApp.normalizeTags([" #Swift ", "swift", "Zigvee#"])` returns `["Swift", "Zigvee"]`.
            3) `DesktopApp.mcpEndpoints(from: "http://127.0.0.1:8090/")?.mcpURL.absoluteString == "http://127.0.0.1:8090/mcp"`, and `DesktopApp.mcpEndpoints(from: "ftp://evil")` is `nil`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_mcp_task_tracker_restart",
            category: "test",
            mode: .appendTest,
            title: "Regression test: MCPTaskTracker SQLite persistence & crash recovery",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_MCPTaskTrackerPersistenceAndRecovery(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_MCPTaskTrackerPersistenceAndRecovery() throws` for `LocalAILoopTests`.
            Exact APIs:
            - `let db = try ZigveeDatabase(url: dbURL)`
            - `let tracker = MCPTaskTracker(database: db)`
            - `let id1 = tracker.enqueue(kind: "music", label: "Song", prompt: "pop")`
            - `tracker.finish(id: id1, summary: "Done")`
            - `let id2 = tracker.enqueue(kind: "image", label: "Pic", prompt: "neon")`
            - `tracker.markRunning(id: id2, stage: "Rendering")`
            - `let snap = tracker2.snapshot()` -> dictionary with `"active_count" as? Int` and `"recent" as? [[String: Any]]`.

            Create a second `MCPTaskTracker(database: db)` to simulate restart and verify:
            - `XCTAssertEqual(snap["active_count"] as? Int, 0)`
            - `let recent = snap["recent"] as? [[String: Any]] ?? []`
            - `XCTAssertEqual(recent.count, 2)`
            - `let entry2 = recent.first(where: { ($0["id"] as? String) == id2 })`
            - `XCTAssertEqual(entry2?["status"] as? String, "failed")`

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_gguf_inspector_invalid_files",
            category: "test",
            mode: .appendTest,
            title: "Regression test: GGUFInspector rejects corrupt, empty & bad-magic files",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_GGUFInspectorRejectsCorruptFiles(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_GGUFInspectorRejectsCorruptFiles() throws` for `LocalAILoopTests`.
            Exact STATIC APIs on `enum GGUFInspector` (call `GGUFInspector.method(...)`, NEVER `GGUFInspector()`!):
            - `try GGUFInspector.inspect(url: URL) -> GGUFInspectionReport`
            - `GGUFInspector.ggmlTypeName(_ type: UInt32) -> String`
            - `GGUFInspector.fileTypeLabel(_ ftype: UInt32) -> String`

            Test:
            1) `XCTAssertThrowsError(try GGUFInspector.inspect(url: tmp.appendingPathComponent("missing.gguf")))`.
            2) Writing `"NOT_A_GGUF_FILE"` to a temp file and calling `GGUFInspector.inspect(url:)` throws.
            3) Writing `Data("GGUF".utf8) + Data([99, 0, 0, 0])` to a temp file and calling `GGUFInspector.inspect(url:)` throws.
            4) `GGUFInspector.ggmlTypeName(0) == "F32"`, `GGUFInspector.ggmlTypeName(1) == "F16"`, `GGUFInspector.ggmlTypeName(8) == "Q8_0"`, `GGUFInspector.fileTypeLabel(15) == "MOSTLY_Q4_K_M"`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_desktop_optimizer_rag_http",
            category: "test",
            mode: .appendTest,
            title: "Regression test: DesktopApp HTTP API routes for Optimizer & FTS5 RAG",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_DesktopOptimizerAndRAGRoutes(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_DesktopOptimizerAndRAGRoutes() async throws` for `LocalAILoopTests`.
            Exact APIs:
            - `let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"), memoryStore: MemoryStore(directory: tmp.appendingPathComponent("mem")))`
            - `let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp))`
            - `server.routeHandler = { req, fd, srv in app.handle(request: req, fd: fd, server: srv) }`
            - `try server.start(); defer { server.stop() }`
            - `let base = "http://127.0.0.1:\\(server.boundPort)"` (IMPORTANT: `BuiltInWebServer` has `boundPort`, NOT `.port` and NOT `.host`!)
            - Declare `var req = URLRequest(url: URL(string: "\\(base)/desktop-api/...")!)` with `var` (NOT `let`) so you can set `req.httpMethod` and `req.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")`.
            - Use `let (data, resp) = try await URLSession.shared.data(for: req)` inside this `async throws` test method (NOT completion handlers).

            Test starting loopback server, calling `try app.database?.upsertMemoryNote(topic: "loop.md", content: "Swift FTS5 endpoint verified")`, `POST /desktop-api/rag/index`, `GET /desktop-api/rag/search?q=FTS5` asserting HTTP 200 and JSON `"count" as? Int ?? 0 >= 1`, and `GET /desktop-api/optimizer/models` returning HTTP 200.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_rag_citation_summary",
            category: "test",
            mode: .appendTest,
            title: "Regression test: LocalRAG.formatCitationSummary(_:) formatting",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_RAGCitationSummaryFormatting(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_RAGCitationSummaryFormatting() throws` for `LocalAILoopTests`.
            Exact APIs:
            - `RAGSearchHit(id: String, docId: String, sourceType: String, sourceId: String, title: String, path: String, snippet: String, content: String, score: Double, engine: String)`
            - `LocalRAG.formatCitationSummary(_ hits: [RAGSearchHit]) -> String`

            Test:
            1) `XCTAssertEqual(LocalRAG.formatCitationSummary([]), "")`.
            2) Passing 2 `RAGSearchHit` entries returns a string containing `"Sources:"`, `"[1]"`, `"[2]"`, and both titles/paths.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        // MARK: Wave 2 — CLI JSON Modes, Swift 6 Concurrency Polish, Studio Presets & Deep Regressions
        AutoLoopTask(
            id: "feat_cli_rag_search_json",
            category: "feature",
            mode: .searchReplace,
            title: "Add `--json` output mode to `zigvee --rag-search`",
            file: "zigvee/Zigvee.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "\"hits\": hits.map",
            prompt: """
            In `zigvee/Zigvee.swift`, add `--json` output support to the `if let ragQuery = options.ragSearchQuery` block.

            Exact existing lines:
                    if let ragQuery = options.ragSearchQuery {
                        do {
                            let db = try ZigveeDatabase.shared()
                            let hits = LocalRAG.search(query: ragQuery, database: db, limit: 10)
                            if hits.isEmpty {
                                TerminalIO.writeOut("No matches found in zigvee.db for \\"\\(ragQuery)\\".\\n")
                                return
                            }

            When `options.jsonOutput` is true, emit pretty-printed sorted-keys JSON via `TerminalIO.writeOut(str + "\\n")` with keys:
            `"query": ragQuery`, `"count": hits.count`, and `"hits": hits.map { ["title": $0.title, "path": $0.path, "sourceType": $0.sourceType, "snippet": $0.snippet, "score": $0.score, "engine": $0.engine] }`, then `return`.
            Keep the existing human-readable branch untouched when `options.jsonOutput` is false.

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        AutoLoopTask(
            id: "feat_cli_list_models_json",
            category: "feature",
            mode: .searchReplace,
            title: "Add `--json` output mode to `zigvee --list-models`",
            file: "zigvee/Zigvee.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "\"modelsDir\": options.modelsDir.path",
            prompt: """
            In `zigvee/Zigvee.swift`, add `--json` output support to the `if options.listModels` block.

            Exact existing lines:
                    if options.listModels {
                        let models = ModelStore.listGGUFModels(in: options.modelsDir)
                        if models.isEmpty {
                            TerminalIO.writeOut("No .gguf models found in \\(options.modelsDir.path)\\n")
                            exitProcess(1)
                        }

            Before the `if models.isEmpty` check, if `options.jsonOutput` is true, build a JSON dictionary with:
            `"modelsDir": options.modelsDir.path`, `"count": models.count`, and `"models"` as an array of dictionaries `["name": m.lastPathComponent, "path": m.path, "sizeBytes": (try? m.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0]`.
            Write pretty-printed sorted-keys JSON with `TerminalIO.writeOut(str + "\\n")` and `return`.
            Keep the existing non-JSON output completely intact.

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        AutoLoopTask(
            id: "feat_fix_swift6_sendable_music_studio",
            category: "polish",
            mode: .searchReplace,
            title: "Eliminate Swift 6 Sendable capture warning in MusicStudio.swift",
            file: "ZigveeGUI/MusicStudio.swift",
            preserveSearch: false,
            requireXcode: true,
            skipIfContains: "let progressCB: @Sendable (AceStepMusicProgress) -> Void = { [weak self] prog in",
            prompt: """
            In `ZigveeGUI/MusicStudio.swift`, eliminate the Swift 6 `SendableClosureCaptures` compiler warning on `progressCB`.

            Exact existing lines:
                    generationTask = Task { [weak self] in
                        let progressCB: @Sendable (AceStepMusicProgress) -> Void = { prog in
                            Task { @MainActor [weak self] in
                                self?.progressStage = prog.stage
                                self?.progressFraction = prog.fraction
                                self?.progressDetail = prog.detail
                            }
                        }
                        guard let self else { return }

            Move `guard let self else { return }` BEFORE `let progressCB`, capture `[weak self]` directly on `progressCB` (`{ [weak self] prog in`), and remove `[weak self]` from the inner `Task { @MainActor in`.

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        AutoLoopTask(
            id: "feat_fix_swift6_sendable_video_studio",
            category: "polish",
            mode: .searchReplace,
            title: "Eliminate Swift 6 Sendable capture warning in VideoStudio.swift",
            file: "ZigveeGUI/VideoStudio.swift",
            preserveSearch: false,
            requireXcode: true,
            skipIfContains: "let progressCB: @Sendable (VideoGenerationProgress) -> Void = { [weak self] prog in",
            prompt: """
            In `ZigveeGUI/VideoStudio.swift`, eliminate the Swift 6 `SendableClosureCaptures` compiler warning on `progressCB`.

            Exact existing lines:
                    generationTask = Task { [weak self] in
                        let progressCB: @Sendable (VideoGenerationProgress) -> Void = { prog in
                            Task { @MainActor [weak self] in
                                self?.progressStage = prog.stage
                                self?.progressFraction = prog.fraction
                                self?.progressDetail = prog.detail
                            }
                        }
                        guard let self else { return }

            Move `guard let self else { return }` BEFORE `let progressCB`, capture `[weak self]` directly on `progressCB` (`{ [weak self] prog in`), and remove `[weak self]` from the inner `Task { @MainActor in`.

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        AutoLoopTask(
            id: "feat_music_studio_wave2_presets",
            category: "feature",
            mode: .searchReplace,
            title: "Feature (macOS Music Studio): Add Lo-Fi Chillhop, Orchestral Trailer & Synthwave Outrun presets",
            file: "ZigveeGUI/MusicStudio.swift",
            preserveSearch: false,
            requireXcode: true,
            skipIfContains: "id: \"lofi-chillhop\"",
            prompt: """
            In `ZigveeGUI/MusicStudio.swift`, append three new `MusicGenrePreset` entries to `MusicStudioViewModel.presets`:
            1. `id: "lofi-chillhop"`, `name: "Lo-Fi Chillhop"` (`bpm: 82`, `keyScale: "F Major"`, `vocalGender: "auto"`)
            2. `id: "orchestral-trailer"`, `name: "Orchestral Trailer"` (`bpm: 110`, `keyScale: "D Minor"`, `vocalGender: "auto"`)
            3. `id: "synthwave-outrun"`, `name: "Synthwave Outrun"` (`bpm: 118`, `keyScale: "A Minor"`, `vocalGender: "male"`)

            Exact tail of `MusicStudioViewModel.presets`:
                    MusicGenrePreset(
                        id: "ambient-space",
                        name: "Ambient Space",
                        caption: "Spacey, atmospheric soundscapes with synths, ambient pads, and subtle drones, ideal for sci-fi and fantasy environments",
                        bpm: 80,
                        keyScale: "C Major",
                        timeSignature: "4/4",
                        vocalGender: "auto",
                        sampleLyrics: "Whispers in the void, distant celestial bodies"
                    )
                ]

            Keep `ambient-space` intact, add a trailing comma after it, and insert the 3 new `MusicGenrePreset` entries before the closing `]`. Never mention `"ACE"` in any title.

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        AutoLoopTask(
            id: "test_autoloop_strip_ansi_and_extractors",
            category: "test",
            mode: .appendTest,
            title: "Regression test: AutoLoop ANSI stripping, Swift block & SEARCH/REPLACE extractors",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_AutoLoopExtractorsAndANSI(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_AutoLoopExtractorsAndANSI() throws` for `LocalAILoopTests`.
            Exact STATIC APIs on `enum AutoLoop`:
            - `AutoLoop.stripANSI(_ text: String) -> String`
            - `AutoLoop.extractSwiftBlock(_ text: String) -> String?`
            - `AutoLoop.extractSearchReplace(_ text: String) -> (search: String, replace: String)?`
            - `AutoLoop.numberLines(_ code: String) -> String`

            Test (IMPORTANT: construct triple backticks via `let fence = String(repeating: "`", count: 3)` — NEVER write literal triple backticks inside the function body!):
            1) `AutoLoop.stripANSI("\\u{001B}[32mPASS\\u{001B}[0m") == "PASS"`.
            2) `let fence = String(repeating: "`", count: 3)` and `AutoLoop.extractSwiftBlock("Here:\\n\\(fence)swift\\nlet x = 1\\n\\(fence)") == "let x = 1"`.
            3) `AutoLoop.extractSearchReplace("<<<SEARCH\\nold\\n===REPLACE\\nnew\\n>>>END")` returns `search == "old"` and `replace == "new"`.
            4) `AutoLoop.numberLines("a\\nb")` contains `"1 | a"` and `"2 | b"`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_local_token_savings_math",
            category: "test",
            mode: .appendTest,
            title: "Regression test: ZigveeDatabase.localTokenSavingsSummary() local-only accounting",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_LocalTokenSavingsAccounting(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_LocalTokenSavingsAccounting() throws` for `LocalAILoopTests`.
            Exact APIs:
            - `let db = try ZigveeDatabase(url: dbURL)`
            - `try db.insertTokenUsage(provider: String, model: String, promptTokens: Int, completionTokens: Int)`
            - `let s = db.localTokenSavingsSummary()` -> tuple `(requests: Int, promptTokens: Int, completionTokens: Int, totalTokens: Int, estimatedUSDSaved: Double)`

            Test in a unique temp directory (cleaned up with `defer`):
            1) Insert one `"local-autoloop"` row (`promptTokens: 1_000_000`, `completionTokens: 100_000`) and one `"openai"` row (`promptTokens: 500_000`, `completionTokens: 500_000`).
            2) Verify `s.requests == 1`, `s.promptTokens == 1_000_000`, `s.completionTokens == 100_000`, `s.totalTokens == 1_100_000`, and `XCTAssertEqual(s.estimatedUSDSaved, 4.5, accuracy: 0.001)`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_db_stats_table_counts_all_tables",
            category: "test",
            mode: .appendTest,
            title: "Regression test: ZigveeDatabase.tableCounts() covers all 15 unified tables",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_DatabaseTableCountsCoverage(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_DatabaseTableCountsCoverage() throws` for `LocalAILoopTests`.
            Exact APIs:
            - `let db = try ZigveeDatabase(url: dbURL)`
            - `try db.setKV(namespace: "ns", key: "k", json: "1")`
            - `try db.upsertMemoryNote(topic: "note.md", content: "hello")`
            - `try db.upsertAutoLoopFeature(id: "f1", title: "Test", category: "feature", status: "proposed")`
            - `let counts = db.tableCounts()` -> `[String: Int]`

            Test in a unique temp directory (cleaned up with `defer`):
            Verify `counts.count >= 16`, `counts["kv_store"] == 1`, `counts["memory_notes"] == 1`, `counts["autoloop_features"] == 1`, `counts["autoloop_errors"] == 0`, and `counts["conversations"] == 0`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        // MARK: Wave 3 — Additional CLI JSON Modes, Studio Presets & Core Regressions for 4h+ Q4_K_M Runs
        AutoLoopTask(
            id: "feat_cli_rag_index_json",
            category: "feature",
            mode: .searchReplace,
            title: "Add `--json` output mode to `zigvee --rag-index`",
            file: "zigvee/Zigvee.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "\"memoryNotesIndexed\": summary.memoryNotesIndexed",
            prompt: """
            In `zigvee/Zigvee.swift`, add `--json` output support to the `if let ragPath = options.ragIndexPath` block.

            Exact existing lines:
                    if let ragPath = options.ragIndexPath {
                        do {
                            let db = try ZigveeDatabase.shared()
                            let summary = try LocalRAG.rebuildIndex(database: db, folders: [ragPath])
                            TerminalIO.writeOut("Indexed zigvee.db FTS5 RAG: \\(summary.memoryNotesIndexed) memory notes, \\(summary.conversationsIndexed) chats, \\(summary.filesIndexed) files (\\(summary.totalDocuments) docs / \\(summary.totalChunks) chunks, FTS5=\\(summary.fts5Available)).\\n")
                        } catch {

            When `options.jsonOutput` is true, emit pretty-printed sorted-keys JSON via `TerminalIO.writeOut(str + "\\n")` with keys:
            `"memoryNotesIndexed": summary.memoryNotesIndexed`, `"conversationsIndexed": summary.conversationsIndexed`, `"filesIndexed": summary.filesIndexed`, `"totalDocuments": summary.totalDocuments`, `"totalChunks": summary.totalChunks`, `"fts5Available": summary.fts5Available`, then `return`.
            Keep the existing human-readable output when `options.jsonOutput` is false.

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        AutoLoopTask(
            id: "test_chat_template_families",
            category: "test",
            mode: .appendTest,
            title: "Regression test: ChatTemplateFamily auto-detection across Qwen, Gemma, Phi-4 & Llama 3",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_ChatTemplateFamilyDetection(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_ChatTemplateFamilyDetection() throws` for `LocalAILoopTests`.
            Exact APIs:
            - `ChatTemplateFamily.detect(architecture: String?, template: String?) -> ChatTemplateFamily`
            - Cases: `.qwenChatML`, `.gemma`, `.phi4`, `.llama3`
            - Property: `.usesQwenThinkingPrefill: Bool`

            Test:
            1) `detect(architecture: "gemma3", template: nil) == .gemma` and `detect(architecture: nil, template: "<start_of_turn>user") == .gemma`.
            2) `detect(architecture: "phi3", template: nil) == .phi4` and `detect(architecture: nil, template: "<|system|>hi<|end|>") == .phi4`.
            3) `detect(architecture: "llama", template: "<|start_header_id|>user") == .llama3`.
            4) `detect(architecture: "qwen2", template: nil) == .qwenChatML`, and `.qwenChatML.usesQwenThinkingPrefill == true` while `.gemma.usesQwenThinkingPrefill == false`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_cli_autoloop_flags",
            category: "test",
            mode: .appendTest,
            title: "Regression test: CLIOptions parsing for --autoloop, --overnight, --hours & --autoloop-report",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_CLIAutoLoopFlagsParsing(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_CLIAutoLoopFlagsParsing() throws` for `LocalAILoopTests`.
            Exact APIs:
            - `try CLIOptions.parse(_ args: [String]) -> CLIOptions`
            - Properties: `.autoloop: Bool`, `.autoloopOvernight: Bool`, `.autoloopHours: Double`, `.autoloopMaxIterations: Int`, `.autoloopBranch: String`, `.showAutoloopReport: Bool`, `.jsonOutput: Bool`

            Test:
            1) Parsing `["zigvee", "--autoloop", "--overnight", "--hours", "4.5", "--max-iterations", "50", "--autoloop-branch", "autoloop/test"]` sets `autoloop == true`, `autoloopOvernight == true`, `autoloopHours == 4.5`, `autoloopMaxIterations == 50`, `autoloopBranch == "autoloop/test"`.
            2) Parsing `["zigvee", "--autoloop-report", "--json"]` sets `showAutoloopReport == true` and `jsonOutput == true`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_rag_prompt_context_budget",
            category: "test",
            mode: .appendTest,
            title: "Regression test: LocalRAG.buildPromptContext respects empty queries & maxChars budget",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_RAGPromptContextBudget(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_RAGPromptContextBudget() throws` for `LocalAILoopTests`.
            Exact APIs:
            - `let db = try ZigveeDatabase(url: dbURL)`
            - `try db.upsertMemoryNote(topic: String, content: String)`
            - `try LocalRAG.rebuildIndex(database: db, folders: [])`
            - `LocalRAG.buildPromptContext(query: String, database: ZigveeDatabase, limit: Int = 5, maxChars: Int = 3200) -> String?`

            Test in a unique temp directory using `FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)` (with `createDirectory` and `defer { try? FileManager.default.removeItem(at: tmp) }`):
            1) Insert 2 memory notes mentioning `"ZigveeMetal"` (`"note1.md"` and `"note2.md"`), call `try LocalRAG.rebuildIndex(database: db, folders: [])`.
            2) `LocalRAG.buildPromptContext(query: "NonExistentTokenXYZ", database: db)` returns `nil`.
            3) `LocalRAG.buildPromptContext(query: "ZigveeMetal", database: db, limit: 5, maxChars: 1200)` is non-nil, contains `"Retrieved Local Knowledge"`, and contains `"ZigveeMetal"`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "feat_music_studio_wave3_presets",
            category: "feature",
            mode: .searchReplace,
            title: "Feature (macOS Music Studio): Add Jazz Noir, Celtic Acoustic & Electronic House presets",
            file: "ZigveeGUI/MusicStudio.swift",
            preserveSearch: false,
            requireXcode: true,
            skipIfContains: "id: \"jazz-noir\"",
            prompt: """
            In `ZigveeGUI/MusicStudio.swift`, append three new `MusicGenrePreset` entries at the end of `MusicStudioViewModel.presets`:
            1. `id: "jazz-noir"`, `name: "Jazz Noir"` (`bpm: 76`, `keyScale: "D Minor"`, `timeSignature: "4/4"`, `vocalGender: "auto"`)
            2. `id: "celtic-acoustic"`, `name: "Celtic Acoustic"` (`bpm: 104`, `keyScale: "G Major"`, `timeSignature: "6/8"`, `vocalGender: "female"`)
            3. `id: "electronic-house"`, `name: "Electronic House"` (`bpm: 126`, `keyScale: "A Minor"`, `timeSignature: "4/4"`, `vocalGender: "auto"`)

            Remember: every `MusicGenrePreset` MUST include ALL 8 arguments in exact order: `id`, `name`, `caption`, `bpm`, `keyScale`, `timeSignature`, `vocalGender`, `sampleLyrics`. Never mention `"ACE"` in any title.
            Find the last `MusicGenrePreset(...)` entry right before the closing `]` of `static let presets: [MusicGenrePreset] = [...]`, keep it intact with a trailing comma, and insert the 3 new entries before `]`.

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        // MARK: Wave 4 — Cross-Platform Core Helpers & Deep Regressions (Pi + Mac)
        AutoLoopTask(
            id: "feat_db_top_tables_helper",
            category: "feature",
            mode: .appendExtension,
            title: "Add `ZigveeDatabase.topTablesByRowCount(limit:)` helper for DB diagnostics",
            file: "zigvee/ZigveeDatabase.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func topTablesByRowCount(",
            extensionTypeName: "ZigveeDatabase",
            prompt: """
            Write a Swift `extension ZigveeDatabase { ... }` containing one instance method:
            `func topTablesByRowCount(limit: Int = 5) -> [(table: String, count: Int)]`

            It calls the existing instance method `tableCounts() -> [String: Int]`, sorts descending by count (ties ascending by table name),
            and returns at most `max(1, limit)` items. Convert each dictionary entry with `.map { (table: $0.key, count: $0.value) }`,
            because dictionary elements are labelled `key` and `value`, not `table` and `count`.

            Output ONLY the Swift extension inside one ```swift code block.
            """
        ),
        AutoLoopTask(
            id: "feat_rag_format_markdown_hits",
            category: "feature",
            mode: .searchReplace,
            title: "Add `LocalRAG.formatMarkdownHits(_:)` helper for rich Markdown citations",
            file: "zigvee/LocalRAG.swift",
            preserveSearch: true,
            requireXcode: false,
            skipIfContains: "static func formatMarkdownHits(",
            prompt: """
            In `zigvee/LocalRAG.swift`, add a `static func formatMarkdownHits(_ hits: [RAGSearchHit]) -> String` helper right AFTER `formatCitationSummary(_ hits: [RAGSearchHit])`.

            Exact existing lines at the end of `zigvee/LocalRAG.swift` (KEEP all lines intact!):
                    return "Sources:\\n" + lines.joined(separator: "\\n")
                }
            }

            If `hits.isEmpty`, return `"_No matching local documents._"`. Otherwise return Markdown bullets `"- **\\(hit.title)** (`\\(hit.sourceType)`) — \\(hit.snippet.replacingOccurrences(of: "\\n", with: " "))"` joined by `"\\n"`.

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        AutoLoopTask(
            id: "feat_gguf_format_byte_count",
            category: "feature",
            mode: .searchReplace,
            title: "Add `GGUFInspector.formatByteCount(_:)` human-readable size formatter",
            file: "zigvee/ModelOptimizer.swift",
            preserveSearch: true,
            requireXcode: false,
            skipIfContains: "static func formatByteCount(",
            prompt: """
            In `zigvee/ModelOptimizer.swift`, add `static func formatByteCount(_ bytes: Int64) -> String` right inside `enum GGUFInspector` after `static func fileTypeLabel(_ ftype: UInt32) -> String`.

            Exact existing lines in `zigvee/ModelOptimizer.swift` (KEEP all lines intact!):
                    case 15: return "MOSTLY_Q4_K_M"
                    case 16: return "MOSTLY_Q5_K_S"
                    case 17: return "MOSTLY_Q5_K_M"
                    case 18: return "MOSTLY_Q6_K"
                    default: return "FTYPE_\\(ftype)"
                    }
                }

            Add right after that closing `}`:
            `static func formatByteCount(_ bytes: Int64) -> String`:
            - `bytes < 1024` -> `"\\(max(0, bytes)) B"`
            - `bytes < 1024 * 1024` -> `String(format: "%.1f KB", Double(bytes) / 1024.0)`
            - `bytes < 1024 * 1024 * 1024` -> `String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))`
            - otherwise -> `String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))`

            Output ONLY one <<<SEARCH / ===REPLACE / >>>END block.
            """
        ),
        AutoLoopTask(
            id: "test_web_server_mime_types",
            category: "test",
            mode: .appendTest,
            title: "Regression test: BuiltInWebServer.mimeType(for:) across web & installer assets",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_WebServerMimeTypes(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_WebServerMimeTypes() throws` for `LocalAILoopTests`.
            Exact STATIC API:
            - `BuiltInWebServer.mimeType(for fileURL: URL) -> String`

            Test:
            1) `BuiltInWebServer.mimeType(for: URL(fileURLWithPath: "/a/index.html"))` contains `"text/html"`.
            2) `BuiltInWebServer.mimeType(for: URL(fileURLWithPath: "/a/app.css"))` contains `"text/css"`.
            3) `BuiltInWebServer.mimeType(for: URL(fileURLWithPath: "/a/app.js"))` contains `"javascript"`.
            4) `BuiltInWebServer.mimeType(for: URL(fileURLWithPath: "/a/logo.svg"))` == `"image/svg+xml"`.
            5) `BuiltInWebServer.mimeType(for: URL(fileURLWithPath: "/a/Zigvee.dmg"))` == `"application/x-apple-diskimage"`.
            6) `BuiltInWebServer.mimeType(for: URL(fileURLWithPath: "/a/data.json"))` contains `"application/json"`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_autoloop_error_logging_db",
            category: "test",
            mode: .appendTest,
            title: "Regression test: ZigveeDatabase autoloop_errors logging, filtering & stage counts",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_AutoLoopErrorLoggingDB(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_AutoLoopErrorLoggingDB() throws` for `LocalAILoopTests`.
            Exact APIs:
            - `let db = try ZigveeDatabase(url: dbURL)`
            - `try db.insertAutoLoopError(taskID: String, taskTitle: String, targetFile: String, attempt: Int, stage: String, model: String, errorSummary: String, errorDetail: String, candidateSnippet: String)`
            - `db.listAutoLoopErrors(limit: Int, taskID: String?) -> [[String: Any]]`
            - `db.autoLoopErrorCountsByStage() -> [String: Int]`

            Test in a unique temp directory (`FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)` with `createDirectory` and `defer { try? FileManager.default.removeItem(at: tmp) }`):
            1) Insert 2 errors for `"task_a"` (stage `"swift_test"`) and 1 error for `"task_b"` (stage `"apply"`).
            2) Verify `db.listAutoLoopErrors(limit: 10, taskID: nil).count == 3`.
            3) Verify `db.listAutoLoopErrors(limit: 10, taskID: "task_a").count == 2`.
            4) Verify `db.autoLoopErrorCountsByStage()["swift_test"] == 2` and `db.autoLoopErrorCountsByStage()["apply"] == 1`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        ),
        AutoLoopTask(
            id: "test_sqlite_password_hashing",
            category: "test",
            mode: .appendTest,
            title: "Regression test: SQLiteStore salted PBKDF2 password hashing & verification",
            file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            preserveSearch: false,
            requireXcode: false,
            skipIfContains: "func testLocalAI_SQLiteStorePasswordHashing(",
            prompt: """
            Write ONE Swift XCTest method named `func testLocalAI_SQLiteStorePasswordHashing() throws` for `LocalAILoopTests`.
            Exact STATIC APIs on `enum ZigveeCrypto` (defined in `SQLiteStore.swift`):
            - `ZigveeCrypto.hashPassword(_ password: String) -> String`
            - `ZigveeCrypto.verifyPassword(_ password: String, storedHash: String) -> Bool`

            Test:
            1) `let h1 = ZigveeCrypto.hashPassword("CorrectHorseBattery1!")`
            2) `let h2 = ZigveeCrypto.hashPassword("CorrectHorseBattery1!")`
            3) Verify `h1 != h2` (random per-password salt) and `!h1.contains("CorrectHorseBattery1!")`.
            4) Verify `ZigveeCrypto.verifyPassword("CorrectHorseBattery1!", storedHash: h1) == true`.
            5) Verify `ZigveeCrypto.verifyPassword("WrongPassword", storedHash: h1) == false`.

            Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
            """
        )
    ]

    // MARK: - ANSI Stripping, Episodic Swift Memory & Patch Helpers

    static func stripANSI(_ text: String) -> String {
        text.replacingOccurrences(of: #"\x1B\[[0-9;]*[A-Za-z]"#, with: "", options: .regularExpression)
    }

    static func ensureSeedLessons(database: ZigveeDatabase) {
        let existing = database.getMemoryNote(topic: lessonsTopic)?.content ?? ""
        var cleaned: [String] = seedLessons
        for line in existing.components(separatedBy: .newlines) {
            let s = stripANSI(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.hasPrefix("- ") else { continue }
            let rule = s.replacingOccurrences(of: #"^- \[\d{4}-\d{2}-\d{2}\]\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if rule.isEmpty || isJunkLesson(rule) {
                continue
            }
            if !cleaned.contains(where: { $0.lowercased() == rule.lowercased() }) {
                cleaned.append(rule)
            }
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let today = fmt.string(from: Date())
        let body = (["# Zigvee Autoloop — Learned Swift Lessons", ""] + cleaned.map { "- [\(today)] \($0)" }).joined(separator: "\n") + "\n"
        try? database.upsertMemoryNote(topic: lessonsTopic, content: body)
    }

    static func loadLessons(database: ZigveeDatabase, limit: Int = maxInjectedLessons) -> [String] {
        guard let content = database.getMemoryNote(topic: lessonsTopic)?.content else { return seedLessons }
        var rules: [String] = []
        for line in content.components(separatedBy: .newlines) {
            let s = stripANSI(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.hasPrefix("- ") else { continue }
            let rule = s.replacingOccurrences(of: #"^- \[\d{4}-\d{2}-\d{2}\]\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rule.isEmpty { rules.append(rule) }
        }
        if rules.count <= limit { return rules }
        let headCount = min(seedLessons.count, limit)
        let head = Array(rules.prefix(headCount))
        let tail = Array(rules.suffix(max(0, limit - headCount)))
        return head + tail.filter { t in !head.contains(t) }
    }

    @discardableResult
    static func recordLesson(_ lesson: String, database: ZigveeDatabase) -> Bool {
        let clean = stripANSI(lesson)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard clean.count >= 16, clean.count <= 240 else { return false }
        if isJunkLesson(clean) { return false }
        let existing = loadLessons(database: database, limit: 200)
        let low = clean.lowercased()
        for prev in existing {
            if prev.lowercased() == low || (low.count > 25 && prev.lowercased().contains(String(low.prefix(40)))) {
                return false
            }
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let today = fmt.string(from: Date())
        var base = database.getMemoryNote(topic: lessonsTopic)?.content ?? "# Zigvee Autoloop — Learned Swift Lessons\n\n"
        if !base.hasSuffix("\n") { base.append("\n") }
        base.append("- [\(today)] \(clean)\n")
        try? database.upsertMemoryNote(topic: lessonsTopic, content: base)
        return true
    }

    static func lessonsPromptBlock(database: ZigveeDatabase) -> String {
        let rules = loadLessons(database: database)
        guard !rules.isEmpty else { return "" }
        let bullets = rules.map { "- \($0)" }.joined(separator: "\n")
        return "\n\n## Learned Swift & Zigvee Rules (from zigvee.db — follow strictly)\n\(bullets)\n"
    }

    static func deriveLessonFromError(taskID: String, errorSummary: String) -> String? {
        let e = stripANSI(errorSummary).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !e.isEmpty else { return nil }
        if e.contains("TemporaryDirectory") {
            return "Swift Foundation has NO `TemporaryDirectory` type — use `FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)`."
        }
        if e.contains("cannot convert value of type '[Double]' to expected argument type '[Float]'") {
            return "Declare Float arrays explicitly (`let a: [Float] = [...]`) before passing to Float-typed Zigvee APIs."
        }
        if e.contains("cannot convert value of type '[Double]' to expected argument type 'Double'") {
            return "Never pass arrays to `XCTAssertEqual(_:_:accuracy:)`; compare elements one-by-one in a loop."
        }
        if let m = firstRegexMatch(#"static member '([^']+)' cannot be used on instance of type '([^']+)'"#, in: e), m.count >= 3 {
            return "Call `\(m[2]).\(m[1])(...)` as a static type method, not on an instance."
        }
        if let m = firstRegexMatch(#"'([^']+)' cannot be constructed because it has no accessible initializers"#, in: e), m.count >= 2 {
            return "`\(m[1])` is a static enum namespace — call `\(m[1]).method(...)` directly without `()`."
        }
        if e.contains("cannot assign to value:") && e.contains("is a 'let' constant") {
            return "Declare mutable variables (like `var req = URLRequest(...)`) with `var`, not `let`."
        }
        if let m = firstRegexMatch(#"cannot find '([^']+)' in scope"#, in: e), m.count >= 2,
           !["SEARCH", "REPLACE", "END"].contains(m[1]) {
            return "`\(m[1])` was not found: use only names shown in the prompt, and keep declarations that later lines need."
        }
        if let m = firstRegexMatch(#"value of type '([^']+)' has no member '([^']+)'"#, in: e), m.count >= 3 {
            return "`\(m[1])` has no member `\(m[2])`; use only members shown in the prompt."
        }
        if e.contains("preserve_search") {
            return "In additive `<<<SEARCH`/`===REPLACE` tasks, keep EVERY original line from SEARCH intact inside REPLACE."
        }
        if e.contains("Exact SEARCH block not found") {
            return "Copy the `<<<SEARCH` block verbatim (exact indentation and characters) from the prompt."
        }
        // A failed assertion in a generated test usually means the guess was wrong, so it teaches no rule.
        return nil
    }

    static func firstRegexMatch(_ pattern: String, in text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let match = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }

    static func extractSwiftBlock(_ raw: String) -> String? {
        let text = stripANSI(raw)
        if let re = try? NSRegularExpression(pattern: #"```(?:swift)?\s*\r?\n([\s\S]*?)```"#) {
            let ns = text as NSString
            if let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 2 {
                return ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Fallback for an unclosed ```swift fence truncated at EOF
        if let reOpen = try? NSRegularExpression(pattern: #"```(?:swift)?\s*\r?\n([\s\S]+)$"#) {
            let ns = text as NSString
            if let m = reOpen.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 2 {
                let candidate = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && hasBalancedBraces(candidate) {
                    return candidate
                }
            }
        }
        for anchor in ["extension ", "func test", "static func ", "func "] {
            if let start = text.range(of: anchor), let end = text.range(of: "}", options: .backwards), end.lowerBound > start.lowerBound {
                let candidate = String(text[start.lowerBound...end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if hasBalancedBraces(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func extractSearchReplace(_ raw: String) -> (search: String, replace: String)? {
        let text = stripANSI(raw)
        // Find the ===REPLACE marker first, then look backwards for the nearest <<<SEARCH so repeated <<<SEARCH headers never poison the search block.
        guard let replaceMarker = text.range(of: "\n===REPLACE\n")
            ?? text.range(of: "\r\n===REPLACE\r\n")
            ?? text.range(of: "\n===REPLACE\r\n")
            ?? text.range(of: "\r\n===REPLACE\n") else {
            return nil
        }
        let beforeReplace = text[..<replaceMarker.lowerBound]
        guard let searchMarker = beforeReplace.range(of: "<<<SEARCH\n", options: .backwards)
            ?? beforeReplace.range(of: "<<<SEARCH\r\n", options: .backwards) else {
            return nil
        }
        let searchPart = String(text[searchMarker.upperBound..<replaceMarker.lowerBound])
        let afterReplace = text[replaceMarker.upperBound...]
        var replacePart: String
        if let endMarker = afterReplace.range(of: "\n>>>END") ?? afterReplace.range(of: "\r\n>>>END") {
            replacePart = String(afterReplace[..<endMarker.lowerBound])
        } else {
            // Fallback when model omits >>>END at EOF or closes with a markdown fence
            replacePart = String(afterReplace)
            if let fenceRange = replacePart.range(of: "\n```") {
                replacePart = String(replacePart[..<fenceRange.lowerBound])
            }
            replacePart = replacePart.replacingOccurrences(of: #"\r?\n>>>END[\s\S]*$"#, with: "", options: .regularExpression)
        }
        if searchPart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
           replacePart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        return (searchPart, replacePart)
    }

    /// Locates `search` inside `content` either verbatim OR via trimmed-line matching (tolerating indentation drift
    /// while re-indenting the replacement block to match the file's real base indentation).
    private static func locateSearchBlock(
        in content: String,
        search: String,
        replace: String
    ) -> (range: Range<String.Index>, adjustedReplace: String)? {
        if let exact = content.range(of: search) {
            let atLineStart = (exact.lowerBound == content.startIndex) || (content[content.index(before: exact.lowerBound)] == "\n")
            let atLineEnd = (exact.upperBound == content.endIndex) || (content[exact.upperBound] == "\n")
            if atLineStart && atLineEnd {
                if content[exact.upperBound...].contains(search) {
                    return nil
                }
                return (exact, replace)
            }
        }

        // Line-by-line trimmed fuzzy match (handles 4-space vs 8-space indentation drift from local coders)
        let fileLines = content.components(separatedBy: "\n")
        let searchLines = search.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let nonEmptySearch = searchLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !nonEmptySearch.isEmpty, searchLines.count <= fileLines.count else { return nil }

        let trimmedSearch = searchLines.map { $0.trimmingCharacters(in: .whitespaces) }
        var matchStartIndices: [Int] = []
        for i in 0...(fileLines.count - searchLines.count) {
            var matched = true
            for j in 0..<searchLines.count {
                if fileLines[i + j].trimmingCharacters(in: .whitespaces) != trimmedSearch[j] {
                    matched = false
                    break
                }
            }
            if matched { matchStartIndices.append(i) }
        }
        guard matchStartIndices.count == 1, let startIdx = matchStartIndices.first else { return nil }

        // Compute leading-space delta between the first non-empty file line and first non-empty search line
        var indentDelta = 0
        for j in 0..<searchLines.count {
            if !trimmedSearch[j].isEmpty {
                let fileIndent = fileLines[startIdx + j].prefix(while: { $0 == " " }).count
                let searchIndent = searchLines[j].prefix(while: { $0 == " " }).count
                indentDelta = fileIndent - searchIndent
                break
            }
        }
        let adjustedReplace: String
        if indentDelta == 0 {
            adjustedReplace = replace
        } else {
            adjustedReplace = replace.replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: "\n")
                .map { line -> String in
                    if line.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
                    if indentDelta > 0 {
                        return String(repeating: " ", count: indentDelta) + line
                    } else {
                        let dropCount = min(-indentDelta, line.prefix(while: { $0 == " " }).count)
                        return String(line.dropFirst(dropCount))
                    }
                }
                .joined(separator: "\n")
        }

        // Map line range [startIdx ..< startIdx + searchLines.count] back to String.Index range
        let prefixText = fileLines[0..<startIdx].joined(separator: "\n")
        let startOffset = startIdx == 0 ? 0 : (prefixText.count + 1)
        let matchedText = fileLines[startIdx..<(startIdx + searchLines.count)].joined(separator: "\n")
        let lower = content.index(content.startIndex, offsetBy: startOffset)
        let upper = content.index(lower, offsetBy: matchedText.count)
        return (lower..<upper, adjustedReplace)
    }

    private static func hasBalancedBraces(_ swiftCode: String) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for ch in swiftCode {
            if escaped { escaped = false; continue }
            if ch == "\\" && inString { escaped = true; continue }
            if ch == "\"" { inString.toggle(); continue }
            if !inString {
                if ch == "{" { depth += 1 }
                else if ch == "}" { depth -= 1; if depth < 0 { return false } }
            }
        }
        return depth == 0
    }

    static func applySearchReplace(
        fileURL: URL,
        search: String,
        replace: String,
        preserveSearch: Bool
    ) -> (ok: Bool, info: String) {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return (false, "Target file not found: \(fileURL.path)")
        }
        guard let located = locateSearchBlock(in: content, search: search, replace: replace) else {
            return (false, "Exact SEARCH block not found in \(fileURL.lastPathComponent)")
        }
        var finalReplace = located.adjustedReplace
        if preserveSearch {
            let replaceTrimmed = finalReplace.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            var droppedLine: String? = nil
            for sLine in search.components(separatedBy: .newlines) {
                let st = sLine.trimmingCharacters(in: .whitespaces)
                if st.isEmpty || st == "}" || st == "]" || st == ")" { continue }
                if !replaceTrimmed.contains(st) && !replaceTrimmed.contains(st + ",") {
                    droppedLine = st
                    break
                }
            }
            if let dropped = droppedLine {
                // Auto-preserve recovery: when a local coder writes ONLY a new standalone Swift helper method
                // in ===REPLACE and forgets to copy the search anchor, insert it cleanly before the anchor's
                // closing type brace `}` instead of rejecting a valid helper.
                let trimmedCandidate = finalReplace.trimmingCharacters(in: .whitespacesAndNewlines)
                let matchedOriginal = String(content[located.range])
                let looksLikeHelper = fileURL.pathExtension == "swift" &&
                    hasBalancedBraces(trimmedCandidate) &&
                    trimmedCandidate.contains("func ") &&
                    matchedOriginal.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("}")
                if looksLikeHelper, let lastBrace = matchedOriginal.range(of: "}", options: .backwards) {
                    let prefix = String(matchedOriginal[..<lastBrace.lowerBound])
                    let suffix = String(matchedOriginal[lastBrace.lowerBound...])
                    finalReplace = prefix + "\n" + trimmedCandidate + "\n" + suffix
                } else {
                    return (false, "preserve_search guard rejected edit: dropped existing line `\(dropped)`")
                }
            }
        }
        var updated = content
        updated.replaceSubrange(located.range, with: finalReplace)
        if fileURL.pathExtension == "swift" && hasBalancedBraces(content) && !hasBalancedBraces(updated) {
            return (false, "Brace-balance guard rejected edit: unbalanced `{` / `}` in \(fileURL.lastPathComponent)")
        }
        do {
            try updated.write(to: fileURL, atomically: true, encoding: .utf8)
            return (true, fileURL.lastPathComponent)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    static func primaryTypeName(in swiftSource: String, filename: String) -> String? {
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        var declared: [String] = []
        for line in swiftSource.components(separatedBy: .newlines) {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("private "), !t.hasPrefix("fileprivate ") else { continue }
            if let m = firstRegexMatch(#"^(?:public\s+|internal\s+)?(?:final\s+)?(?:enum|struct|class|actor)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#, in: t),
               m.count >= 2 {
                declared.append(m[1])
            }
        }
        if declared.contains(stem) { return stem }
        if let nonError = declared.last(where: { !$0.hasSuffix("Error") && !$0.hasSuffix("Config") && !$0.hasSuffix("Record") && !$0.hasSuffix("Result") && !$0.hasSuffix("Summary") && !$0.hasSuffix("Info") && !$0.hasSuffix("Hit") }) {
            return nonError
        }
        return declared.last
    }

    /// Rejects obvious placeholder stubs or no-op additions generated by small local models.
    static func placeholderOrNoOpReason(in code: String) -> String? {
        let lower = code.lowercased()
        let bannedMarkers = [
            "// placeholder",
            "// todo",
            "for demonstration",
            "fatalerror(\"not implemented"
        ]
        for marker in bannedMarkers where lower.contains(marker) {
            return "Rejected placeholder/stub implementation (`\(marker)`). Write real working Swift code."
        }
        if code.range(of: #"\+=\s*\"\""#, options: .regularExpression) != nil {
            return "Rejected no-op `+= \"\"` addition. Make a meaningful functional improvement."
        }
        return nil
    }

    static func applyAppendExtension(
        fileURL: URL,
        typeName: String,
        swiftCode: String,
        projectFunctions: [String: [String]] = [:]
    ) -> (ok: Bool, info: String) {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return (false, "Target file not found: \(fileURL.path)")
        }
        let cleanedLines = swiftCode.components(separatedBy: .newlines).filter {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return !t.hasPrefix("import ") && !t.hasPrefix("@testable")
        }
        let cleaned = cleanedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return (false, "Empty Swift extension candidate")
        }
        if let reason = placeholderOrNoOpReason(in: cleaned) {
            return (false, reason)
        }
        guard let fnMatch = firstRegexMatch(#"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]+>)?\s*\("#, in: cleaned),
              fnMatch.count >= 2 else {
            return (false, "No Swift `func` declaration found in extension candidate")
        }
        let fnName = fnMatch[1]
        if content.contains("func \(fnName)(") || content.contains("func \(fnName)<") {
            return (false, "Method `\(fnName)` already exists in \(fileURL.lastPathComponent). Write a helper that does something different, under a new name")
        }
        if let other = projectFunctions[fnName]?.first {
            return (false, "A function named `\(fnName)` already exists in \(other). Write a helper that does something different, under a new name")
        }
        let block: String
        let firstNonComment = cleanedLines.first(where: {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("//")
        })?.trimmingCharacters(in: .whitespaces) ?? ""
        if firstNonComment.hasPrefix("extension ") || firstNonComment.hasPrefix("public extension ") || firstNonComment.hasPrefix("internal extension ") {
            block = cleaned
        } else {
            let nonEmpty = cleanedLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let minIndent = nonEmpty.map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
            let indented = cleanedLines.map { line -> String in
                if line.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
                return "    " + String(line.dropFirst(min(minIndent, line.count)))
            }.joined(separator: "\n")
            block = "extension \(typeName) {\n\(indented)\n}"
        }
        guard hasBalancedBraces(block) else {
            return (false, "Brace-balance guard rejected extension: unbalanced `{` / `}` for `\(fnName)`")
        }
        let sep = content.hasSuffix("\n") ? "\n" : "\n\n"
        let updated = content + sep + block + "\n"
        if hasBalancedBraces(content) && !hasBalancedBraces(updated) {
            return (false, "Brace-balance guard rejected edit: unbalanced `{` / `}` in \(fileURL.lastPathComponent)")
        }
        do {
            try updated.write(to: fileURL, atomically: true, encoding: .utf8)
            return (true, "\(fileURL.lastPathComponent) (+\(typeName).\(fnName))")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Extracts concise, actionable Swift compiler & XCTest error lines while stripping huge Linux Swift 6.1 driver flags.
    static func extractCompilerErrors(_ rawOutput: String, maxLines: Int = 20) -> String {
        let lines = stripANSI(rawOutput).components(separatedBy: .newlines)
        var picked: [String] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let isDriverNoise = (line.count > 420 && (
                line.contains("-enable-experimental-feature") ||
                line.contains("-external-plugin-path") ||
                line.contains("-module-name") ||
                line.contains("SwiftCompile normal") ||
                line.contains("SwiftDriver")
            )) || line.contains("unable to protect path to swift-backtrace") || line.contains("unable to protect environment for swift-backtrace")
            if !isDriverNoise {
                let lower = line.lowercased()
                // Warnings, and the source lines quoted under them ("487 |  XCTAssertEqual(…"), are not failures.
                let isQuotedSource = line.range(of: #"^\s*\d*\s*\|"#, options: .regularExpression) != nil
                let isConcreteError = !isQuotedSource && !line.contains(": warning:") && (
                    line.contains(": error:") ||
                    lower.contains("xctassert") ||
                    lower.contains("xctfail") ||
                    lower.contains("fatal error:") ||
                    (lower.contains("test case '") && lower.contains("failed")))
                if isConcreteError {
                    picked.append(line)
                    // Include up to 2 short source/caret context lines directly underneath Swift compiler errors
                    for offset in 1...2 where i + offset < lines.count {
                        let ctx = lines[i + offset]
                        if ctx.count <= 240 && (ctx.contains("|") || ctx.contains("`- error:") || ctx.contains("^")) {
                            picked.append(ctx)
                        } else {
                            break
                        }
                    }
                }
            }
            i += 1
        }
        if picked.isEmpty {
            let fallback = lines.filter {
                let l = $0.lowercased()
                return $0.count <= 420 && (l.contains("error:") || l.contains("failed"))
            }.suffix(maxLines)
            if !fallback.isEmpty {
                return fallback.joined(separator: "\n")
            }
            return String(stripANSI(rawOutput).suffix(900))
        }
        return picked.suffix(maxLines).joined(separator: "\n")
    }

    static func applyAppendTest(testsURL: URL, swiftCode: String) -> (ok: Bool, info: String) {
        guard let content = try? String(contentsOf: testsURL, encoding: .utf8) else {
            return (false, "Missing \(testsURL.path)")
        }
        guard content.contains(insertMarker) else {
            return (false, "Missing \(insertMarker) marker")
        }
        guard let m = firstRegexMatch(#"\bfunc\s+(test[A-Za-z0-9_]+)\s*\("#, in: swiftCode), m.count >= 2 else {
            return (false, "No `func test...()` definition found in model output")
        }
        let fnName = m[1]
        if content.contains("func \(fnName)(") {
            return (false, "Test `\(fnName)` already exists")
        }
        let rawLines = swiftCode.components(separatedBy: .newlines).filter {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return !t.hasPrefix("import ") && !t.hasPrefix("@testable")
        }
        let nonEmpty = rawLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let minIndent = nonEmpty.map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
        let indented = rawLines.map { line -> String in
            if line.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
            return "    " + String(line.dropFirst(min(minIndent, line.count)))
        }.joined(separator: "\n")

        guard hasBalancedBraces(indented) else {
            return (false, "Unbalanced `{` / `}` in `\(fnName)`: close every loop, `do` and `if` block")
        }

        let updated = content.replacingOccurrences(of: insertMarker, with: "\(indented)\n\n\(insertMarker)")
        do {
            try updated.write(to: testsURL, atomically: true, encoding: .utf8)
            return (true, fnName)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    static func numberLines(_ text: String) -> String {
        text.components(separatedBy: .newlines).enumerated().map { idx, line in
            String(format: "%3d | %@", idx + 1, line)
        }.joined(separator: "\n")
    }

    // MARK: - Subprocess & Git Helpers

    private final class OutputBox: @unchecked Sendable {
        var data = Data()
    }

    static func runProcess(_ executable: String, args: [String], cwd: URL, timeoutSeconds: Double = 360) -> (exitCode: Int32, output: String) {
        let proc = Process()
        proc.currentDirectoryURL = cwd
        #if os(Windows)
        proc.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\cmd.exe")
        proc.arguments = ["/c", executable] + args
        #else
        if executable.hasPrefix("/") {
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
        } else {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = [executable] + args
        }
        #endif
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        let box = OutputBox()
        let grp = DispatchGroup()
        do {
            try proc.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        DispatchQueue.global(qos: .utility).async(group: grp) {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            return (-2, "Command timed out after \(Int(timeoutSeconds))s")
        }
        proc.waitUntilExit()
        _ = grp.wait(timeout: .now() + 10)
        return (proc.terminationStatus, String(decoding: box.data, as: UTF8.self))
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    private static func fmtDuration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    // MARK: - In-Process Local LLM Generation (with Exact Token Logging into zigvee.db)

    private static func generateLocalSwift(
        modelURL: URL,
        prompt: String,
        maxTokens: Int,
        temperature: Double = 0.25,
        database: ZigveeDatabase,
        logHandle: FileHandle?,
        onToken: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        #if canImport(llama)
        let actor = try NativeLlamaActor(modelPath: modelURL, ctxSize: 4096, gpuLayers: 99, verbose: false)
        defer { actor.releaseResourcesSync() }

        TerminalIO.writeOut(ANSI.style(ANSI.dim, "--- Local AI (\(modelURL.lastPathComponent)) streaming ---\n"))
        let callbacks = StreamCallbacks(onContent: { tok in
            TerminalIO.writeOut(ANSI.style(ANSI.dim, tok))
            if let data = tok.data(using: .utf8) {
                try? logHandle?.write(contentsOf: data)
            }
            onToken?(tok)
        })
        let result = try await actor.generate(
            messages: [
                ["role": "system", "content": "You are a precise Swift 5.9 systems engineer. Follow formatting rules strictly."],
                ["role": "user", "content": prompt]
            ],
            tools: nil,
            temperature: temperature,
            maxTokens: maxTokens,
            enableThinking: false,
            callbacks: callbacks
        )
        TerminalIO.writeOut(ANSI.style(ANSI.dim, "\n--- End local AI output ---\n"))

        let promptTok = (result.timings["prompt_n"] as? Int) ?? max(1, prompt.count / 4)
        let compTok = (result.timings["predicted_n"] as? Int) ?? max(1, result.content.count / 4)
        try? database.insertTokenUsage(
            provider: "local-autoloop",
            model: modelURL.lastPathComponent,
            promptTokens: promptTok,
            completionTokens: compTok
        )
        return result.content
        #else
        throw NSError(domain: "AutoLoop", code: 1, userInfo: [NSLocalizedDescriptionKey: "In-process llama.cpp is not linked on this host; pass --mcp-url <http://host:8090> to offload inference to a Zigvee MCP Server."])
        #endif
    }

    /// Whether a reply reached its closing code fence or `>>>END` marker.
    static func isCompleteReply(_ reply: String) -> Bool {
        reply.contains(">>>END") || reply.components(separatedBy: "```").count >= 3
    }

    private static func generateRemoteMCPSwift(
        baseURL: URL,
        modelName: String,
        apiKey: String,
        prompt: String,
        maxTokens: Int,
        temperature: Double = 0.25,
        database: ZigveeDatabase,
        logHandle: FileHandle?,
        onToken: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        var normalized = baseURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.hasSuffix("/") { normalized.removeLast() }
        if normalized.hasSuffix("/mcp") { normalized = String(normalized.dropLast(4)) }
        let endpoint = "\(normalized)/v1/chat/completions"

        TerminalIO.writeOut(ANSI.style(ANSI.dim, "--- Remote MCP AI (\(modelName) @ \(normalized), temp=\(String(format: "%.2f", temperature))) streaming… ---\n"))
        let bodyObj: [String: Any] = [
            "model": modelName,
            "messages": [
                ["role": "system", "content": "You are a precise Swift 5.9 systems engineer. Follow formatting rules strictly."],
                ["role": "user", "content": prompt]
            ],
            "temperature": temperature,
            "frequency_penalty": 0.2,
            "max_tokens": maxTokens,
            "stream": true
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var curlArgs = [
            "curl", "-sS", "-N", "--max-time", String(remoteReplyTimeoutSeconds),
            "-X", "POST",
            "-H", "Content-Type: application/json"
        ]
        if !apiKey.isEmpty {
            curlArgs += ["-H", "Authorization: Bearer \(apiKey)"]
        }
        curlArgs += ["--data-binary", "@-", endpoint]
        proc.arguments = curlArgs

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        inPipe.fileHandleForWriting.write(bodyData)
        try? inPipe.fileHandleForWriting.close()

        let fh = outPipe.fileHandleForReading
        var buffer = Data()
        var fullContent = ""
        var promptTok = 0
        var compTok = 0
        var usedModel = modelName
        var repeatLineAcc = ""
        var lastTrimmedLine = ""
        var consecutiveIdenticalLines = 0
        var abortedRepetition = false

        while !abortedRepetition {
            let chunk = fh.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let nlRange = buffer.firstRange(of: Data([0x0A])) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nlRange.lowerBound)
                buffer.removeSubrange(buffer.startIndex...nlRange.lowerBound)
                var line = String(data: lineData, encoding: .utf8) ?? ""
                if line.hasSuffix("\r") { line.removeLast() }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("data:") else { continue }
                let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" || payload.isEmpty { continue }
                guard let d = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                if let m = obj["model"] as? String, !m.isEmpty { usedModel = m }
                if let usage = obj["usage"] as? [String: Any] {
                    if let p = usage["prompt_tokens"] as? Int { promptTok = p }
                    if let c = usage["completion_tokens"] as? Int { compTok = c }
                }
                if let choices = obj["choices"] as? [[String: Any]],
                   let delta = choices.first?["delta"] as? [String: Any],
                   let tok = delta["content"] as? String, !tok.isEmpty {
                    fullContent.append(tok)
                    TerminalIO.writeOut(ANSI.style(ANSI.dim, tok))
                    if let td = tok.data(using: .utf8) {
                        try? logHandle?.write(contentsOf: td)
                    }
                    onToken?(tok)
                    repeatLineAcc.append(tok)
                    while let rnl = repeatLineAcc.firstIndex(of: "\n") {
                        let doneLine = String(repeatLineAcc[..<rnl]).trimmingCharacters(in: .whitespaces)
                        repeatLineAcc.removeSubrange(...rnl)
                        if !doneLine.isEmpty && doneLine == lastTrimmedLine {
                            consecutiveIdenticalLines += 1
                            if consecutiveIdenticalLines >= 6 {
                                abortedRepetition = true
                                proc.terminate()
                                break
                            }
                        } else if !doneLine.isEmpty {
                            lastTrimmedLine = doneLine
                            consecutiveIdenticalLines = 1
                        }
                    }
                    if abortedRepetition { break }
                }
            }
        }
        proc.waitUntilExit()
        TerminalIO.writeOut(ANSI.style(ANSI.dim, "\n--- End remote MCP AI output ---\n"))

        if fullContent.isEmpty {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "AutoLoop", code: 502, userInfo: [NSLocalizedDescriptionKey: "Empty MCP stream (exit \(proc.terminationStatus)): \(errText.prefix(300))"])
        }

        // curl exit 28 = time limit reached. A cut-off reply is not a formatting mistake, so report it as what it is.
        if proc.terminationStatus == 28, !isCompleteReply(fullContent) {
            throw NSError(domain: "AutoLoop", code: 28, userInfo: [NSLocalizedDescriptionKey:
                "Model reply cut off after \(remoteReplyTimeoutSeconds)s (\(fullContent.count) characters received)"])
        }

        if promptTok == 0 { promptTok = max(1, prompt.count / 4) }
        if compTok == 0 { compTok = max(1, fullContent.count / 4) }
        try? database.insertTokenUsage(
            provider: "local-mcp-autoloop",
            model: usedModel,
            promptTokens: promptTok,
            completionTokens: compTok
        )
        return fullContent
    }

    // MARK: - Smart Autonomous Discovery (Compiler Warning Fixes, New Features & Edge-Case Tests)

    private static let autonomousTargetFiles: [String] = [
        "zigvee/LocalRAG.swift",
        "zigvee/ModelOptimizer.swift",
        "zigvee/ZigveeDatabase.swift",
        "zigvee/WebServer.swift",
        "zigvee/MemoryStore.swift",
        "zigvee/QwenChatFormatter.swift",
        "zigvee/CLIOptions.swift",
        "zigvee/SQLiteStore.swift",
        "zigvee/Tools.swift"
    ]

    /// Lists the non-private members of every type in a source file, one per line, with full multi-line signatures.
    /// `maxCharacters` keeps prompts inside the model's 4096-token context.
    /// Relies on this repository's 4-space indentation to tell members from local variables.
    static func memberSignatures(in source: String, limit: Int = 90, maxCharacters: Int = 5000) -> [String] {
        let lines = source.components(separatedBy: .newlines)
        let typePattern = #"^(?:(?:public|internal|final|private|fileprivate|indirect)\s+)*(?:enum|struct|class|actor|extension)\s+[A-Z]"#
        let memberPattern = #"^(?:(?:public|internal|private\(set\)|static|class|mutating|nonisolated|override|convenience|@\w+)\s+)*(?:func\s|init[?(<]|var\s|let\s)"#
        var stack: [(indent: Int, name: String, isEnum: Bool, hidden: Bool)] = []
        var announced = ""
        var out: [String] = []
        var used = 0
        var i = 0
        while i < lines.count && out.count < limit && used < maxCharacters {
            let line = lines[i]
            i += 1
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            let indent = line.prefix(while: { $0 == " " }).count
            while let top = stack.last, indent <= top.indent { stack.removeLast() }
            let atMemberLevel = stack.last.map { indent == $0.indent + 4 } ?? (indent == 0)
            guard atMemberLevel else { continue }

            if text.range(of: typePattern, options: .regularExpression) != nil {
                let name = text.components(separatedBy: "{")[0].trimmingCharacters(in: .whitespaces)
                let hidden = text.contains("private ") || (stack.last?.hidden ?? false)
                if !text.hasSuffix("}") { stack.append((indent, name, name.contains("enum "), hidden)) }
                continue
            }
            guard let owner = stack.last, !owner.hidden, !text.contains("private ") || text.contains("private(set)") else { continue }
            let isCase = owner.isEnum && text.hasPrefix("case ")
            guard isCase || text.range(of: memberPattern, options: .regularExpression) != nil else { continue }

            var signature = text
            func openParens() -> Int { signature.filter { $0 == "(" }.count - signature.filter { $0 == ")" }.count }
            let isCallable = text.contains("func ") || text.hasPrefix("init")
            while isCallable, openParens() > 0, i < lines.count {
                signature += (signature.hasSuffix("(") ? "" : " ") + lines[i].trimmingCharacters(in: .whitespaces)
                i += 1
            }
            if let body = signature.range(of: isCallable ? " {" : " = ", options: isCallable ? .backwards : []) {
                signature = String(signature[..<body.lowerBound])
            } else if !isCallable, let body = signature.range(of: " {") {
                signature = String(signature[..<body.lowerBound])
            }
            if announced != owner.name {
                announced = owner.name
                out.append("// Inside \(owner.name)")
            }
            out.append("  " + signature)
            used += signature.count + 3
        }
        return out
    }

    /// Every function name in a source file, private ones included, so new helpers never collide.
    static func functionNames(in source: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"\bfunc\s+([A-Za-z_]\w*)"#) else { return [] }
        let ns = source as NSString
        return Set(re.matches(in: source, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }).sorted()
    }

    /// Picks a run of complete, non-private functions from a source file, with their bodies, for a test prompt.
    /// `rotation` moves the starting point so later cycles cover different functions.
    static func functionExcerpts(in source: String, rotation: Int, maxCharacters: Int = 3400) -> String {
        let lines = source.components(separatedBy: .newlines)
        let funcPattern = #"^    (?:(?:static|mutating|@\w+)\s+)*(?:func\s+\w|init[?(])"#
        let typePattern = #"^(?:(?:public|internal|final|private|fileprivate|indirect)\s+)*(?:enum|struct|class|actor|extension)\s+[A-Z]"#
        var owner = ""
        var found: [(owner: String, text: String)] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.range(of: typePattern, options: .regularExpression) != nil {
                owner = line.contains("private ") ? "" : line.components(separatedBy: "{")[0].trimmingCharacters(in: .whitespaces)
            }
            guard !owner.isEmpty, line.range(of: funcPattern, options: .regularExpression) != nil else {
                i += 1
                continue
            }
            // This repository indents members by 4 spaces, so the body ends at the next `    }`.
            var end = i
            if !line.hasSuffix("}") {
                end = i + 1
                while end < lines.count && lines[end] != "    }" && lines[end] != "}" { end += 1 }
            }
            if end < lines.count && lines[end] != "}" {
                let text = lines[i...end].joined(separator: "\n")
                if text.count <= maxCharacters / 2 { found.append((owner, text)) }
            }
            i = end + 1
        }
        guard !found.isEmpty else { return "" }
        // A stride of 5 spreads consecutive visits across the file.
        let start = (max(0, rotation) * 5) % found.count
        var out: [String] = []
        var used = 0
        var lastOwner = ""
        for k in 0..<found.count {
            let item = found[(start + k) % found.count]
            let cost = item.text.count + (item.owner == lastOwner ? 1 : item.owner.count + 12)
            if used + cost > maxCharacters { break }
            if item.owner != lastOwner {
                out.append("// Inside \(item.owner)")
                lastOwner = item.owner
            }
            out.append(item.text)
            used += cost
        }
        return out.joined(separator: "\n")
    }

    /// Function name → files that define it, across the whole app, so helpers are not duplicated between types.
    static func projectFunctionIndex(repoRoot: URL) -> [String: [String]] {
        let folder = repoRoot.appendingPathComponent("zigvee")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".swift") }.sorted()
        var index: [String: [String]] = [:]
        for file in files {
            guard let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8) else { continue }
            for name in functionNames(in: text) { index[name, default: []].append(file) }
        }
        return index
    }

    static func discoverAutonomousTestTask(repoRoot: URL, number: Int, resting: Set<String>) -> AutoLoopTask? {
        let testsURL = repoRoot.appendingPathComponent("Tests/ZigveeLinuxTests/LocalAILoopTests.swift")
        let existingTests = (try? String(contentsOf: testsURL, encoding: .utf8)) ?? ""
        let count = autonomousTargetFiles.count
        for offset in 0..<count {
            let relPath = autonomousTargetFiles[(number + offset + 3) % count]
            let baseName = URL(fileURLWithPath: relPath).deletingPathExtension().lastPathComponent
            if resting.contains(baseName.lowercased()) { continue }
            let fullURL = repoRoot.appendingPathComponent(relPath)
            guard let text = try? String(contentsOf: fullURL, encoding: .utf8) else { continue }
            // Bodies matter more than a long signature list: a test can only assert what the code really does.
            let excerpts = functionExcerpts(in: text, rotation: number)
            let scopedSigs = memberSignatures(in: text, limit: 40, maxCharacters: 1800)
            guard !scopedSigs.isEmpty, !excerpts.isEmpty else { continue }
            let extraHint = relPath.hasSuffix("CLIOptions.swift")
                ? "\nValid CLI flags in CLIOptions.parse (ALWAYS pass \"zigvee\" as argv[0], NEVER invent flags):\n--model, --models-dir, --ctx-size, --temp, --max-tokens, --no-tools, --yes, --no-think, --list-models, --serve-mcp, --mcp-port, --serve-web, --web-port, --inspect-model, --optimize-model, --quantize, --prune, --benchmark-model, --benchmark-history, --rag-index, --rag-search, --db-stats, --json, --autoloop, --overnight, --forever, --hours, --max-iterations, --autoloop-branch, --autoloop-report\n"
                : ""
            let fnName = "testLocalAI_Auto_\(baseName)_C\(number)"
            let tid = "autotest_\(baseName.lowercased())_c\(number)"
            if existingTests.contains("func \(fnName)(") { continue }
            // The bodies above mention private members, so name the ones the test must not touch.
            let hidden = Set(privateMembers(in: text).values.flatMap { $0 })
                .filter { excerpts.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }.sorted().prefix(14)
            let offLimits = hidden.isEmpty ? "" : "\n- These are private, so the test must not use them: \(hidden.joined(separator: ", "))."
            let setup = testSetup(for: excerpts)
            let setupRule = setup.isEmpty ? "" : "\n\nIf the test needs one of these objects, create it exactly like this:\n```swift\n\(setup)\n```"
            return AutoLoopTask(
                id: tid,
                category: "test",
                mode: .appendTest,
                title: "Autonomous edge-case regression test for \(baseName) (test \(number))",
                file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
                preserveSearch: false,
                requireXcode: false,
                skipIfContains: "func \(fnName)(",
                prompt: """
                Write ONE brand-new Swift XCTest method named `func \(fnName)() throws` for `LocalAILoopTests` that tests real edge cases (empty inputs, invalid inputs, boundary values, Unicode, or error handling) of the functions below from `\(relPath)` so bugs are caught before they happen.

                Source code to test (test one or two of these functions):
                ```swift
                \(excerpts)
                ```

                Other available types & methods in `\(relPath)` (call static methods on the exact enclosing type shown!):
                \(scopedSigs.joined(separator: "\n"))
                \(extraHint)\(setupRule)
                Rules:
                - Use ONLY public/internal types, parameter labels, and CLI flags shown above. Never access `private` or `fileprivate` properties seen inside function bodies.\(offLimits)
                - Work out every expected value by reading the source code above. Never guess what a function returns.
                - Never pass `Any`, `[String: Any]`, or tuples directly to `XCTAssertEqual`; cast values first (e.g. `as? String`) or compare individual fields separately.
                - If you need temporary files or SQLite DBs, ALWAYS use `FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)` + `createDirectory` + `defer { try? FileManager.default.removeItem(at: tmp) }`, and compare file URLs with `.resolvingSymlinksInPath()`.
                - Test must be 100% deterministic and pass twice in a row.
                - Keep it under 40 lines, and unwrap optionals with `try XCTUnwrap(...)` before comparing them.

                Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
                """
            )
        }
        return nil
    }

    // MARK: - Workspace Config & User-Requested Feature Queue (`zigvee.db`)

    static func configuredWorkspaceDirectory(database: ZigveeDatabase?) -> String? {
        guard let raw = database?.getKV(namespace: "autoloop", key: "workspace_dir")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("\""), let d = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(String.self, from: d) {
            return decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw
    }

    static func saveWorkspaceDirectory(_ path: String, database: ZigveeDatabase) throws {
        let std = expandPath(path).standardizedFileURL.path
        try database.setKV(namespace: "autoloop", key: "workspace_dir", json: std)
    }

    static func resolveRequestedTargetFile(requested: String, title: String, description: String, repoRoot: URL) -> String {
        let fm = FileManager.default
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains(".."),
           fm.fileExists(atPath: repoRoot.appendingPathComponent(trimmed).path) {
            return trimmed
        }
        let combined = (title + " " + description).lowercased()
        let hints: [(String, String)] = [
            ("jepa", "zigvee/JEPAEngine.swift"),
            ("hot", "zigvee/HotCodeSwap.swift"),
            ("mcp", "zigvee/MCPServer.swift"),
            ("login", "zigvee/MCPServer.swift"),
            ("rag", "zigvee/LocalRAG.swift"),
            ("optimiz", "zigvee/ModelOptimizer.swift"),
            ("gguf", "zigvee/ModelOptimizer.swift"),
            ("memory", "zigvee/MemoryStore.swift"),
            ("sqlite", "zigvee/ZigveeDatabase.swift"),
            ("database", "zigvee/ZigveeDatabase.swift"),
            ("web", "zigvee/WebServer.swift"),
            ("cli", "zigvee/CLIOptions.swift"),
            ("tool", "zigvee/Tools.swift")
        ]
        for (kw, file) in hints {
            if combined.contains(kw), fm.fileExists(atPath: repoRoot.appendingPathComponent(file).path) {
                return file
            }
        }
        for candidate in autonomousTargetFiles where fm.fileExists(atPath: repoRoot.appendingPathComponent(candidate).path) {
            return candidate
        }
        return "zigvee/Zigvee.swift"
    }

    static func resolvedRequestFile(_ row: [String: Any], repoRoot: URL) -> String {
        resolveRequestedTargetFile(
            requested: (row["targetFile"] as? String) ?? "", title: (row["title"] as? String) ?? "",
            description: (row["description"] as? String) ?? "", repoRoot: repoRoot
        )
    }

    static func discoverUserRequestedFeatureTasks(
        repoRoot: URL,
        database: ZigveeDatabase,
        retiredIDs: Set<String>
    ) -> [AutoLoopTask] {
        let requested = database.listAutoLoopFeatures(limit: 100, status: "requested")
        var out: [AutoLoopTask] = []
        for row in requested {
            guard let id = row["id"] as? String, !id.isEmpty, !retiredIDs.contains(id),
                  let title = row["title"] as? String, !title.isEmpty else { continue }
            let category = ((row["category"] as? String) ?? "feature").lowercased()
            let desc = (row["description"] as? String) ?? ""
            let rationale = (row["rationale"] as? String) ?? ""
            // A request that has been split runs through its steps, the first unfinished one only: each step builds on the last.
            if isStepID(id), requested.contains(where: {
                guard let other = $0["id"] as? String else { return false }
                return isStepID(other) && other < id && parentID(ofStep: other) == parentID(ofStep: id)
            }) { continue }
            let rawTarget = (row["targetFile"] as? String) ?? ""
            let isTest = (category == "test")
            let relPath = isTest
                ? "Tests/ZigveeLinuxTests/LocalAILoopTests.swift"
                : resolveRequestedTargetFile(requested: rawTarget, title: title, description: desc, repoRoot: repoRoot)
            if isTest {
                let slug = id.replacingOccurrences(of: #"[^A-Za-z0-9]+"#, with: "_", options: .regularExpression)
                let fnName = "testLocalAI_Req_\(slug.prefix(36))"
                out.append(AutoLoopTask(
                    id: id,
                    category: "test",
                    mode: .appendTest,
                    title: title,
                    file: relPath,
                    preserveSearch: false,
                    requireXcode: false,
                    skipIfContains: "func \(fnName)(",
                    prompt: """
                    Implement this user-requested Swift XCTest method named `func \(fnName)() throws` in `LocalAILoopTests`:
                    Title: \(title)
                    Specification: \(desc.isEmpty ? title : desc)
                    \(rationale.isEmpty ? "" : "Goal / Rationale: \(rationale)")

                    Rules:
                    - Keep it 100% self-contained, deterministic, and cross-platform (macOS + Linux).
                    - For temp dirs/DBs, ALWAYS use `FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)` + `defer` cleanup.
                    - Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
                    """
                ))
            } else {
                let source = (try? String(contentsOf: repoRoot.appendingPathComponent(relPath), encoding: .utf8)) ?? ""
                let step = isStepID(id)
                    ? PlanStep(stored: desc)
                    : fallbackPlan(title: title, description: desc, changeable: Set(changeableFunctions(in: source).keys))[0]
                guard let task = stepTask(id: id, title: title, category: category, file: relPath, step: step, repoRoot: repoRoot) else {
                    finishStep(id: id, committed: false, detail: "Could not find the code to change in \(relPath)", database: database)
                    continue
                }
                out.append(task)
            }
        }
        return out
    }

    // MARK: - Report Printer (`zigvee --autoloop-report`)

    static func printReport(database: ZigveeDatabase, jsonOutput: Bool) {
        let features = database.listAutoLoopFeatures(limit: 100)
        let errors = database.listAutoLoopErrors(limit: 50)
        let errorsByStage = database.autoLoopErrorCountsByStage()
        let savings = database.localTokenSavingsSummary()
        let benches = database.listModelBenchmarks(limit: 20)
        let rag = database.ragStats()
        let lessons = loadLessons(database: database, limit: 50)

        if jsonOutput {
            let obj: [String: Any] = [
                "database": database.databaseURL.path,
                "localTokens": [
                    "requests": savings.requests,
                    "promptTokens": savings.promptTokens,
                    "completionTokens": savings.completionTokens,
                    "totalTokens": savings.totalTokens,
                    "estimatedUSDSaved": savings.estimatedUSDSaved
                ],
                "rag": ["documents": rag.documents, "chunks": rag.chunks, "fts5Available": rag.fts5Available],
                "lessonsCount": lessons.count,
                "benchmarks": benches.map { $0.toJSON() },
                "features": features,
                "errorsByStage": errorsByStage,
                "recentErrors": errors
            ]
            if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                TerminalIO.writeOut(text + "\n")
            }
            return
        }

        let totalErrors = errorsByStage.values.reduce(0, +)
        TerminalIO.writeOut("""
        Zigvee AutoLoop & Local Savings Report (\(database.databaseURL.path))
          Local Tokens Used : \(savings.totalTokens) total (\(savings.promptTokens) prompt + \(savings.completionTokens) completion across \(savings.requests) runs)
          Est. Cloud Saved  : ~$\(String(format: "%.2f", savings.estimatedUSDSaved)) (vs $3/$15 per 1M cloud API)
          FTS5 RAG Index    : \(rag.documents) docs / \(rag.chunks) chunks (FTS5=\(rag.fts5Available))
          Swift Lessons     : \(lessons.count) rules in \(lessonsTopic)
          Benchmarks Logged : \(benches.count)
          Tracked Features  : \(features.count)
          Logged Errors     : \(totalErrors) (\(errorsByStage.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", ")))\n
        """)
        for f in features.prefix(25) {
            let st = (f["status"] as? String) ?? ""
            let cat = (f["category"] as? String) ?? ""
            let title = (f["title"] as? String) ?? ""
            let sha = (f["commitSHA"] as? String) ?? ""
            let shaTag = sha.isEmpty ? "" : " [\(sha)]"
            TerminalIO.writeOut("  - [\(st)/\(cat)] \(title)\(shaTag)\n")
        }
    }

    // MARK: - Main Overnight / Continuous AutoLoop Entry Point (`zigvee --autoloop`)

    private static func terminate(_ code: Int32) -> Never {
    #if canImport(Darwin)
        Darwin.exit(code)
    #elseif canImport(Glibc)
        Glibc.exit(code)
    #else
        exit(code)
    #endif
    }

    static func run(options: CLIOptions) async {
        let db: ZigveeDatabase
        do {
            db = try ZigveeDatabase.shared()
        } catch {
            TerminalIO.writeErr("Failed opening zigvee.db: \(error.localizedDescription)\n")
            terminate(1)
        }

        // Resolve workspace directory: honor dashboard-configured `autoloop/workspace_dir` in zigvee.db if valid
        let cwdRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
        var repoRoot = cwdRoot
        if let configuredPath = configuredWorkspaceDirectory(database: db) {
            let configuredURL = expandPath(configuredPath).standardizedFileURL
            if FileManager.default.fileExists(atPath: configuredURL.appendingPathComponent("Package.swift").path) {
                repoRoot = configuredURL
            }
        } else {
            try? saveWorkspaceDirectory(cwdRoot.path, database: db)
        }
        guard FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("Package.swift").path) else {
            TerminalIO.writeErr("Error: Run `zigvee --autoloop` from a SwiftPM repository root (or configure workspace_dir on the MCP dashboard).\n")
            terminate(1)
        }

        let branch = options.autoloopBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty, branch != "main" else {
            TerminalIO.writeErr("Safety guard: refusing to run --autoloop on 'main'. Use --autoloop-branch <branch>.\n")
            terminate(1)
        }

        // Resolve inference target: remote Zigvee MCP Server (--mcp-url / --url) OR local GGUF model
        let remoteMCPURL = options.mcpClientURL ?? options.url
        let modelURL: URL
        let activeModelLabel: String
        if let remote = remoteMCPURL {
            modelURL = URL(fileURLWithPath: "/dev/null")
            activeModelLabel = (options.model?.isEmpty == false) ? options.model! : "qwen2.5-coder:7b-instruct-q5_K_M"
            TerminalIO.writeOut("[\(timestamp())] Using Remote MCP Server for coding inference: \(remote.absoluteString) (model: \(activeModelLabel))\n")
        } else {
            if let m = options.model {
                let candidate = expandPath(m)
                modelURL = FileManager.default.fileExists(atPath: candidate.path)
                    ? candidate
                    : options.modelsDir.appendingPathComponent(m)
            } else {
                let preferred = options.modelsDir.appendingPathComponent(defaultModelFile)
                let fallback = options.modelsDir.appendingPathComponent(fallbackModelFile)
                if FileManager.default.fileExists(atPath: preferred.path) {
                    modelURL = preferred
                } else if FileManager.default.fileExists(atPath: fallback.path) {
                    modelURL = fallback
                } else {
                    modelURL = ModelStore.listGGUFModels(in: options.modelsDir).first ?? preferred
                }
            }
            guard FileManager.default.fileExists(atPath: modelURL.path) else {
                TerminalIO.writeErr("Error: Local GGUF coding model not found at \(modelURL.path) (or pass --mcp-url http://<host>:8090)\n")
                terminate(1)
            }
            activeModelLabel = modelURL.lastPathComponent
        }

        // Verify clean working tree and switch to isolated branch
        let dirty = runProcess("git", args: ["status", "--porcelain"], cwd: repoRoot).output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard dirty.isEmpty else {
            TerminalIO.writeErr("Refusing to start --autoloop: working tree has uncommitted changes.\n")
            terminate(1)
        }
        let curBranch = runProcess("git", args: ["rev-parse", "--abbrev-ref", "HEAD"], cwd: repoRoot).output.trimmingCharacters(in: .whitespacesAndNewlines)
        if curBranch != branch {
            let exists = runProcess("git", args: ["rev-parse", "--verify", branch], cwd: repoRoot).exitCode == 0
            let sw = runProcess("git", args: exists ? ["checkout", branch] : ["checkout", "-b", branch], cwd: repoRoot)
            guard sw.exitCode == 0 else {
                TerminalIO.writeErr("Failed switching to branch \(branch): \(sw.output)\n")
                terminate(1)
            }
        }

        ensureSeedLessons(database: db)

        let liveSink = LiveStreamSink(database: db)
        func appendLiveStream(_ chunk: String, flushNow: Bool = false) {
            liveSink.append(chunk, flushNow: flushNow)
        }

        func generateSwift(prompt: String, maxTokens: Int, temperature: Double = 0.25, logHandle: FileHandle?) async throws -> String {
            let sink = liveSink
            let tokenSink: @Sendable (String) -> Void = { tok in
                sink.append(tok, flushNow: false)
            }
            let out: String
            if let remote = remoteMCPURL {
                out = try await generateRemoteMCPSwift(
                    baseURL: remote,
                    modelName: activeModelLabel,
                    apiKey: options.mcpAPIKey,
                    prompt: prompt,
                    maxTokens: maxTokens,
                    temperature: temperature,
                    database: db,
                    logHandle: logHandle,
                    onToken: tokenSink
                )
            } else {
                out = try await generateLocalSwift(
                    modelURL: modelURL,
                    prompt: prompt,
                    maxTokens: maxTokens,
                    temperature: temperature,
                    database: db,
                    logHandle: logHandle,
                    onToken: tokenSink
                )
            }
            sink.append("\n", flushNow: true)
            return out
        }

        // Sync any existing autoloop commits already on this branch into `autoloop_features`
        let priorLog = runProcess("git", args: ["log", "--format=%h|%s", "main..\(branch)"], cwd: repoRoot).output
        for line in priorLog.components(separatedBy: .newlines) {
            let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2,
                  let m = firstRegexMatch(#"autoloop\(([^)]+)\):\s*(.+)"#, in: parts[1]), m.count >= 3 else { continue }
            let fid = m[1]
            let cat = fid.hasPrefix("test_") ? "test" : (fid.contains("readme") || fid.contains("doc") ? "docs" : "feature")
            try? db.upsertAutoLoopFeature(id: fid, title: m[2], category: cat, status: "committed", commitSHA: parts[0], description: parts[1])
        }

        let logsDir = repoRoot.appendingPathComponent("logs")
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = df.string(from: Date())
        let logURL = logsDir.appendingPathComponent("autoloop-swift-\(stamp).log")
        let briefURL = logsDir.appendingPathComponent("overnight-morning-brief.md")
        _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try? FileHandle(forWritingTo: logURL)
        defer { try? logHandle?.close() }

        let startTime = Date()
        let isForever = options.autoloopForever
        let hours = max(0.05, options.autoloopHours)
        let deadline = isForever ? Date.distantFuture : startTime.addingTimeInterval(hours * 3600.0)
        let maxIterations = isForever ? Int.max : max(1, options.autoloopMaxIterations)
        let attemptsPerTask = 3

        TerminalIO.writeOut(ANSI.style(ANSI.bold + ANSI.cyan, """
        \n==============================================================================
          Zigvee 100% Swift Local AI Improvement, Memory & Overnight Loop ($0 Tokens!)
        ==============================================================================\n
        """))
        TerminalIO.writeOut("  Branch          : \(branch) (main untouched)\n")
        TerminalIO.writeOut("  Coding Model    : \(activeModelLabel)\(remoteMCPURL.map { " (Remote MCP: \($0.absoluteString))" } ?? " (Local Metal)")\n")
        TerminalIO.writeOut("  Database        : \(db.databaseURL.path)\n")
        TerminalIO.writeOut("  Episodic Memory : \(loadLessons(database: db).count) clean Swift lessons loaded\n")
        TerminalIO.writeOut("  Overnight Mode  : \(options.autoloopOvernight ? "ON (RAG Index + Benchmarks + Brainstormer)" : "OFF")\n")
        TerminalIO.writeOut("  Time Budget     : \(isForever ? "FOREVER (Pause/Resume via MCP Web Console)" : "\(String(format: "%.1fh", hours)) (max \(maxIterations) iterations)")\n")
        TerminalIO.writeOut("  Morning Brief   : \(briefURL.path)\n\n")

        var accepted = 0
        var repaired = 0
        var reverted = 0
        var lessonsLearned = 0
        var completedIDs: Set<String> = []
        var reportRows: [String] = []

        func rollback() {
            _ = runProcess("git", args: ["checkout", "--", "."], cwd: repoRoot)
            _ = runProcess("git", args: ["clean", "-fd", "--exclude=logs/"], cwd: repoRoot)
        }

        func writeBrief() {
            let rag = db.ragStats()
            let savings = db.localTokenSavingsSummary()
            let benches = db.listModelBenchmarks(limit: 15)
            let features = db.listAutoLoopFeatures(limit: 50)
            let commits = runProcess("git", args: ["log", "--stat", "main..\(branch)"], cwd: repoRoot).output.trimmingCharacters(in: .whitespacesAndNewlines)
            let totalDone = accepted + reverted
            let rate = totalDone > 0 ? (Double(accepted) / Double(totalDone) * 100.0) : 0.0
            let nowFmt = DateFormatter()
            nowFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"

            var lines: [String] = [
                "# Zigvee 100% Swift Overnight Local AI Morning Brief",
                "",
                "- **Updated:** `\(nowFmt.string(from: Date()))`",
                "- **Branch:** `\(branch)` *(main untouched — ready for morning review & merge)*",
                "- **Engine:** `zigvee --autoloop` (100% Swift, **$0 paid tokens**)",
                "- **Local Model:** `\(activeModelLabel)`\(remoteMCPURL.map { " via Remote MCP `\($0.absoluteString)`" } ?? "")",
                String(format: "- **Local Tokens Saved (`zigvee.db` → `token_usage`):** **%d total** (%d prompt + %d completion across %d runs — est. **~$%.2f saved** vs cloud API @ $3/$15 per 1M)",
                       savings.totalTokens, savings.promptTokens, savings.completionTokens, savings.requests, savings.estimatedUSDSaved),
                "- **Elapsed:** `\(fmtDuration(Date().timeIntervalSince(startTime)))`",
                "- **Episodic Memory:** `\(db.databaseURL.path)` (`\(lessonsTopic)` — \(loadLessons(database: db).count) Swift lessons, +\(lessonsLearned) learned)",
                "- **FTS5 Local RAG Index:** **\(rag.documents) documents / \(rag.chunks) chunks** (FTS5=\(rag.fts5Available))",
                String(format: "- **Autoloop Scoreboard:** **%d committed** (%d self-repaired), **%d reverted** (%.0f%% pass rate)", accepted, repaired, reverted, rate),
                "",
                "## 1. Local Model Benchmark Leaderboard (`zigvee.db`)",
                ""
            ]
            if benches.isEmpty {
                lines.append("_No benchmarks recorded yet._")
            } else {
                lines += ["| Model | Quant | Ctx | Prompt tok/s | Gen tok/s | TTFT (ms) |", "|---|---|---:|---:|---:|---:|"]
                for b in benches {
                    lines.append(String(format: "| %@ | `%@` | %d | %.1f | **%.1f** | %.0f |",
                                        b.modelName, b.quantType, b.ctxSize, b.promptTokPerSec, b.genTokPerSec, b.ttftMs))
                }
            }
            lines += ["", "## 2. Tracked & Brainstormed Features (`zigvee.db` → `autoloop_features`)", ""]
            if features.isEmpty {
                lines.append("_No features logged yet._")
            } else {
                lines += ["| Status | Category | Title | Target | Commit |", "|---|---|---|---|---|"]
                for f in features {
                    let sha = ((f["commitSHA"] as? String) ?? "").isEmpty ? "—" : "`\((f["commitSHA"] as? String) ?? "")`"
                    lines.append("| `\((f["status"] as? String) ?? "")` | \((f["category"] as? String) ?? "") | \((f["title"] as? String) ?? "") | `\((f["targetFile"] as? String) ?? "")` | \(sha) |")
                }
            }
            lines += ["", "## 3. Iteration Log", "", "| # | Task | Outcome | Details |", "|---:|---|---|---|"] + reportRows
            if !commits.isEmpty {
                lines += ["", "## 4. Branch Commits Pending Review (`main..\(branch)`)", "", "```", String(commits.prefix(4000)), "```", ""]
            }
            try? lines.joined(separator: "\n").write(to: briefURL, atomically: true, encoding: .utf8)
        }

        // Phase 1 & 2: Deterministic Overnight Preparation (Full FTS5 RAG Index + Benchmark Matrix)
        if options.autoloopOvernight {
            TerminalIO.writeOut(ANSI.style(ANSI.bold + ANSI.cyan, "=== Overnight Phase 1: Full Workspace SQLite FTS5 RAG Index ===\n"))
            var indexFolders = [repoRoot]
            let wikiURL = expandPath("~/Downloads/source/zigvee.wiki")
            if FileManager.default.fileExists(atPath: wikiURL.path) { indexFolders.append(wikiURL) }
            if let summary = try? LocalRAG.rebuildIndex(database: db, folders: indexFolders) {
                TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.green, "Indexed \(summary.memoryNotesIndexed) memory notes, \(summary.conversationsIndexed) chats, \(summary.filesIndexed) files (\(summary.totalDocuments) docs / \(summary.totalChunks) chunks, FTS5=\(summary.fts5Available))."))\n")
            }
            writeBrief()

            if remoteMCPURL == nil {
                TerminalIO.writeOut(ANSI.style(ANSI.bold + ANSI.cyan, "\n=== Overnight Phase 2: Local GGUF Model Benchmark Matrix ===\n"))
                let models = ModelStore.listGGUFModels(in: options.modelsDir)
                for mURL in models {
                    for ctx in [2048, 4096] {
                        if Date() >= deadline { break }
                        if db.hasModelBenchmark(modelPath: mURL.path, ctxSize: ctx) {
                            TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.dim, "Skipping \(mURL.lastPathComponent) @ ctx=\(ctx) (already in zigvee.db)"))\n")
                            continue
                        }
                        TerminalIO.writeOut("[\(timestamp())] Benchmarking \(mURL.lastPathComponent) @ ctx=\(ctx)…\n")
                        do {
                            let rec = try await ModelBenchmarker.runLocalBenchmark(modelURL: mURL, ctxSize: ctx, database: db)
                            try? db.insertTokenUsage(provider: "local-benchmark", model: mURL.lastPathComponent, promptTokens: rec.promptTokens, completionTokens: rec.generatedTokens)
                            TerminalIO.writeOut(String(format: "[%@] ✅ %@ @ ctx=%d: gen %.1f tok/s | prompt %.1f tok/s | TTFT %.0fms\n",
                                                       timestamp(), rec.modelName, ctx, rec.genTokPerSec, rec.promptTokPerSec, rec.ttftMs))
                        } catch {
                            TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.yellow, "Benchmark skipped for \(mURL.lastPathComponent): \(error.localizedDescription)"))\n")
                        }
                    }
                }
            }
            writeBrief()
        }

        // Baseline regression check
        TerminalIO.writeOut("\n[\(timestamp())] Running baseline regression tests (all \(testGroups.count) groups)…\n")
        let baseTest = runProcess("swift", args: ["test", "--filter", testGroups.joined(separator: "|")], cwd: repoRoot, timeoutSeconds: 900)
        guard baseTest.exitCode == 0 else {
            TerminalIO.writeErr("Baseline tests failed:\n\(baseTest.output.suffix(1200))\n")
            terminate(1)
        }
        TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.green, "Baseline PASS! Starting Phase 3 coding & testing loop…"))\n\n")

        func isAlreadyDone(_ task: AutoLoopTask) -> Bool {
            guard let needle = task.skipIfContains,
                  let text = try? String(contentsOf: repoRoot.appendingPathComponent(task.file), encoding: .utf8) else {
                return false
            }
            return text.contains(needle)
        }

        func hygieneCheck() -> (ok: Bool, msg: String) {
            let diff = runProcess("git", args: ["diff"], cwd: repoRoot).output
            for pat in forbiddenPatterns {
                if diff.range(of: pat, options: [.regularExpression, .caseInsensitive]) != nil {
                    return (false, "Forbidden pattern matched: \(pat)")
                }
            }
            let stat = runProcess("git", args: ["diff", "--numstat"], cwd: repoRoot).output
            var deleted = 0
            for line in stat.components(separatedBy: .newlines) {
                let cols = line.split(separator: "\t")
                if cols.count >= 2, let d = Int(cols[1]) { deleted += d }
            }
            if deleted > 60 { return (false, "Safety guard: diff deletes \(deleted) lines (>60)") }
            return (true, "clean")
        }

        /// Lets the model study real code and think of one improvement. It waits as "proposed" until the user approves it.
        func runBrainstormRound(_ roundNum: Int) async {
            TerminalIO.writeOut(ANSI.style(ANSI.bold + ANSI.cyan, "\n=== Thinking of an improvement (#\(roundNum)) ===\n"))
            // A second file gets a chance if the first reply is unusable. Files with nothing left to study do not use up a try.
            var asked = 0
            for offset in 0..<ideaFiles.count where asked < 2 {
                let file = ideaFiles[(roundNum * 2 + offset) % ideaFiles.count]
                guard let source = try? String(contentsOf: repoRoot.appendingPathComponent(file), encoding: .utf8) else { continue }
                let past = db.listAutoLoopFeatures(limit: 1000)
                let used = Set(past.compactMap { row -> String? in
                    (row["targetFile"] as? String) == file ? PlanStep(stored: (row["description"] as? String) ?? "").function : nil
                })
                let choices = ideaFunctions(in: source, used: used, rotation: roundNum)
                guard !choices.isEmpty else { continue }
                let titles = past.compactMap { $0["title"] as? String }.filter { $0.hasPrefix("Idea: ") && !$0.contains(" — step ") }
                publishLiveState(running: true, mode: "Brainstorm", taskTitle: "Thinking of an improvement", targetFile: file, attempt: 1, stage: "Studying \(choices.count) function(s)")
                asked += 1
                guard let raw = try? await generateSwift(prompt: ideaPrompt(file: file, functions: choices, round: roundNum), maxTokens: 450, temperature: 0.6, logHandle: logHandle) else {
                    TerminalIO.writeOut("[\(timestamp())] The AI did not answer; trying again later\n")
                    return
                }
                guard let idea = parseIdea(raw, functions: choices, tried: titles) else {
                    TerminalIO.writeOut("[\(timestamp())] No usable idea for \(file)\n")
                    let title = firstRegexMatch(#"TITLE[*:\s]+(.+)"#, in: raw)?[1] ?? "reply in the wrong format"
                    try? db.insertAutoLoopError(taskID: "idea-\(UUID().uuidString.prefix(8))", taskTitle: "Thinking of an improvement", targetFile: file, stage: "idea", model: activeModelLabel, errorSummary: "Idea dropped as vague, repeated or incomplete: \(title.prefix(120))")
                    continue
                }
                let slug = idea.title.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "_", options: .regularExpression)
                let id = "idea_\(slug.prefix(40))"
                do { try proposeIdea(idea, id: id, file: file, database: db) } catch { return }
                TerminalIO.writeOut("[\(timestamp())] 💡 Waiting for approval: \(idea.title) [\(file), \(idea.function)]\n")
                return
            }
            if asked == 0 { TerminalIO.writeOut("[\(timestamp())] Every file it may study has been studied. New ideas need more files or your own requests\n") }
        }

        /// With nothing else to do, the loop looks for the failure it has most often and how to avoid it.
        /// A fix to its own code waits for approval like any other idea.
        func checkedFindings() -> [String: Int] {
            db.getKV(namespace: "autoloop", key: "self_check").flatMap { try? JSONDecoder().decode([String: Int].self, from: Data($0.utf8)) } ?? [:]
        }
        func nextSelfFinding() -> SelfFinding? { selfFindings(db.listAutoLoopErrors(limit: 400), checked: checkedFindings()).first }

        /// The last resort: run every test again to catch one that only fails sometimes.
        func runRecheck() {
            publishLiveState(running: true, mode: "Recheck", taskTitle: "Running every test again", targetFile: "", attempt: 1, stage: "Looking for tests that only fail sometimes")
            let result = runProcess("swift", args: ["test", "--filter", testGroups.joined(separator: "|")], cwd: repoRoot, timeoutSeconds: 900)
            TerminalIO.writeOut("[\(timestamp())] Ran every test again: \(result.exitCode == 0 ? "all pass" : "a test failed although no code changed")\n")
            guard result.exitCode != 0 else { return }
            let summary = extractCompilerErrors(result.output, maxLines: 20)
            TerminalIO.writeOut(summary + "\n")
            try? db.insertAutoLoopError(taskID: "recheck-\(UUID().uuidString.prefix(8))", taskTitle: "Running every test again", stage: "recheck", errorSummary: summary)
        }

        func runSelfCheck(_ finding: SelfFinding) async {
            TerminalIO.writeOut(ANSI.style(ANSI.bold + ANSI.cyan, "\n=== Self-check: \(finding.label) (\(finding.count) tasks) ===\n"))
            appendLiveStream("\n[SELF-CHECK] \(finding.label), in \(finding.count) tasks\n\(finding.example)\n", flushNow: true)
            publishLiveState(running: true, mode: "Self-check", taskTitle: "Debugging itself: \(finding.label)", targetFile: "zigvee/AutoLoop.swift", attempt: 1, stage: "Seen in \(finding.count) tasks")
            func finish() {
                var all = checkedFindings()
                all[finding.kind] = finding.newestID
                if let data = try? JSONEncoder().encode(all) { try? db.setKV(namespace: "autoloop", key: "self_check", json: String(decoding: data, as: UTF8.self)) }
            }
            let source = (try? String(contentsOf: repoRoot.appendingPathComponent("zigvee/AutoLoop.swift"), encoding: .utf8)) ?? ""
            let known = changeableFunctions(in: source)
            let code = finding.functions.compactMap { name in known[name].map { (name: name, code: $0) } }
            guard !code.isEmpty else {
                TerminalIO.writeOut("[\(timestamp())] Self-check: this needs a person to look at it. Example: \(finding.example.prefix(200))\n")
                return finish()
            }
            guard let raw = try? await generateSwift(prompt: selfCheckPrompt(finding, functions: code), maxTokens: 450, temperature: 0.4, logHandle: logHandle) else {
                TerminalIO.writeOut("[\(timestamp())] The AI did not answer; trying again later\n")
                return
            }
            finish()
            let titles = db.listAutoLoopFeatures(limit: 1000).compactMap { $0["title"] as? String }
            guard let idea = parseIdea(raw, functions: code, tried: titles) else {
                TerminalIO.writeOut("[\(timestamp())] Self-check: found the problem but no usable fix. Example: \(finding.example.prefix(200))\n")
                return
            }
            let slug = idea.title.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "_", options: .regularExpression)
            let fix = Idea(title: "AutoLoop: \(idea.title)", function: idea.function, change: idea.change, why: "\(finding.label) in \(finding.count) tasks. \(idea.why)")
            guard (try? proposeIdea(fix, id: "idea_autoloop_\(slug.prefix(40))", file: "zigvee/AutoLoop.swift", database: db)) != nil else { return }
            TerminalIO.writeOut("[\(timestamp())] 💡 Waiting for approval: \(fix.title) [\(fix.function)]\n")
        }

        // Phase 3: Smart Continuous Cycle (Curated -> Compiler Warning/Bug Fixer -> Autonomous Feature -> Autonomous Test -> Brainstorm)
        var iteration = 0
        var cycle = 0
        var brainstormRound = 0
        var retiredIDs: Set<String> = []
        var taskFailures: [String: Int] = [:]
        let isoFmt = ISO8601DateFormatter()

        // Retire curated tasks that already hit repeated failures across prior runs so we never repeat stale work
        for t in curatedTasks {
            if isAlreadyDone(t) {
                completedIDs.insert(t.id)
                retiredIDs.insert(t.id)
            } else if db.autoLoopErrorCount(taskID: t.id) >= 6 {
                retiredIDs.insert(t.id)
            }
        }

        // A warning fix that already failed stays retired after a restart. Its id changes if the code does.
        for row in db.listAutoLoopFeatures(limit: 100_000, status: "reverted") {
            if let id = row["id"] as? String, id.hasPrefix("autofix_") { retiredIDs.insert(id) }
        }
        var idleTurn = 0
        // A restart must not study the same files in the same order again.
        let firstIdeaRound = Int.random(in: 0..<1000)

        func isPausedInDB() -> Bool {
            let raw = (db.getKV(namespace: "autoloop", key: "paused") ?? "false").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return raw == "true" || raw == "\"true\"" || raw == "1"
        }

        func publishLiveState(
            running: Bool,
            mode: String,
            taskTitle: String,
            targetFile: String,
            attempt: Int,
            stage: String
        ) {
            let obj: [String: Any] = [
                "running": running,
                "forever": isForever,
                "cycle": cycle,
                "iteration": iteration,
                "mode": mode,
                "taskTitle": taskTitle,
                "targetFile": targetFile,
                "attempt": attempt,
                "stage": stage,
                "model": activeModelLabel,
                "branch": branch,
                "workspaceDir": repoRoot.path,
                "committed": accepted,
                "reverted": reverted,
                "updatedAt": isoFmt.string(from: Date())
            ]
            if let data = try? JSONSerialization.data(withJSONObject: obj),
               let str = String(data: data, encoding: .utf8) {
                try? db.setKV(namespace: "autoloop", key: "live_state", json: str)
            }
        }

        func waitWhilePaused(mode: String, taskTitle: String, targetFile: String, taskID: String?, startedAt: String) async {
            var announced = false
            while isPausedInDB() {
                if !announced {
                    announced = true
                    TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.yellow, "⏸ Paused via MCP Web Console — waiting for Resume…"))\n")
                    appendLiveStream("\n[PAUSED via MCP Web Console — click Resume to continue]\n", flushNow: true)
                    publishLiveState(running: false, mode: mode, taskTitle: taskTitle, targetFile: targetFile, attempt: 0, stage: "Paused from MCP Web Console")
                    if let tid = taskID {
                        try? db.upsertMCPTask(
                            id: tid, kind: "autoloop",
                            label: "AutoLoop [\(iteration)\(isForever ? "" : "/\(maxIterations)")]",
                            prompt: taskTitle, status: "queued",
                            stage: "⏸ Paused from MCP Web Console — click Resume",
                            error: "", createdAt: startedAt, startedAt: startedAt, finishedAt: ""
                        )
                    }
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            if announced {
                TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.green, "▶ Resumed via MCP Web Console!"))\n")
                appendLiveStream("[RESUMED]\n", flushNow: true)
            }
        }

        // JEPA remembers which kinds of tasks succeeded, across runs.
        let runtime = ZigveeRuntime.shared(database: db, storageDir: options.hotStorageDir)
        func recordTaskOutcome(_ task: AutoLoopTask, committed: Bool, detail: String) {
            runtime.recordEpisode(state: task.title, action: "autoloop \(task.category) \(task.file)",
                                  outcome: "\(committed ? "committed" : "reverted"): \(detail)", reward: committed ? 1 : -1, tags: ["autoloop"])
        }

        // Steps left half-done by a restart go back in the queue.
        for row in db.listAutoLoopFeatures(limit: 100, status: "in_progress") {
            if let id = row["id"] as? String, isStepID(id) || steps(ofRequest: id, database: db).isEmpty {
                try? db.updateAutoLoopFeatureStatus(id: id, status: "requested")
            }
        }
        var knownWarnings: [BuildWarning] = []
        var scannedCommit = ""
        var outcomesSinceLearning = 0

        while iteration < maxIterations && Date() < deadline {
            cycle += 1
            await waitWhilePaused(mode: "cycle", taskTitle: "Cycle \(cycle)", targetFile: "", taskID: nil, startedAt: isoFmt.string(from: Date()))

            // Dynamically honor workspace directory updates saved via the MCP Web Console
            if let nextPath = configuredWorkspaceDirectory(database: db) {
                let nextURL = expandPath(nextPath).standardizedFileURL
                if nextURL.path != repoRoot.path,
                   FileManager.default.fileExists(atPath: nextURL.appendingPathComponent("Package.swift").path) {
                    let nextDirty = runProcess("git", args: ["status", "--porcelain"], cwd: nextURL).output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if nextDirty.isEmpty {
                        let exists = runProcess("git", args: ["rev-parse", "--verify", branch], cwd: nextURL).exitCode == 0
                        let sw = runProcess("git", args: exists ? ["checkout", branch] : ["checkout", "-b", branch], cwd: nextURL)
                        if sw.exitCode == 0 {
                            repoRoot = nextURL
                            TerminalIO.writeOut("[\(timestamp())] 📁 Switched AutoLoop workspace directory -> \(repoRoot.path) (branch \(branch))\n")
                            appendLiveStream("\n[WORKSPACE SWITCHED -> \(repoRoot.path) (\(branch))]\n", flushNow: true)
                        }
                    }
                }
            }

            // Requests come first and get every cycle until they are done. Otherwise: curated work, real warnings, then tests.
            for row in db.listAutoLoopFeatures(limit: 100, status: "requested") {
                guard let id = row["id"] as? String, !isStepID(id), (row["category"] as? String) != "test" else { continue }
                if resumeRequest(id, database: db) { continue }
                let title = (row["title"] as? String) ?? id
                let desc = (row["description"] as? String) ?? ""
                let file = resolvedRequestFile(row, repoRoot: repoRoot)
                let source = (try? String(contentsOf: repoRoot.appendingPathComponent(file), encoding: .utf8)) ?? ""
                let changeable = Set(changeableFunctions(in: source).keys)
                // An approved idea already names its function, so it needs no plan.
                let ready = PlanStep(stored: desc)
                if let name = ready.function, changeable.contains(name) {
                    try? storePlan([ready], requestID: id, title: title, category: (row["category"] as? String) ?? "feature", file: file, database: db)
                    continue
                }
                publishLiveState(running: true, mode: "Planning", taskTitle: title, targetFile: file, attempt: 1, stage: "Splitting the request into small steps")
                let reply = try? await generateSwift(
                    prompt: planPrompt(title: title, description: desc, file: file, source: source), maxTokens: 400, logHandle: logHandle
                )
                let plan = parsePlan(reply ?? "", changeable: changeable) ?? fallbackPlan(title: title, description: desc, changeable: changeable)
                try? storePlan(plan, requestID: id, title: title, category: (row["category"] as? String) ?? "feature", file: file, database: db)
                TerminalIO.writeOut("[\(timestamp())] Request \"\(title)\" -> \(plan.count) step(s): \(plan.map(\.stored).joined(separator: " | "))\n")
            }

            var cycleQueue: [(mode: String, task: AutoLoopTask)] = []
            // A request's own status decides whether it runs, so `retiredIDs` must not hide a retried one.
            for reqTask in discoverUserRequestedFeatureTasks(repoRoot: repoRoot, database: db, retiredIDs: []) {
                cycleQueue.append(("User Feature Request", reqTask))
            }
            let hasRequests = !cycleQueue.isEmpty
            if !hasRequests {
                for t in curatedTasks {
                    #if !os(macOS)
                    if t.requireXcode { continue }
                    #endif
                    if completedIDs.contains(t.id) || retiredIDs.contains(t.id) || isAlreadyDone(t) { continue }
                    cycleQueue.append(("Curated", t))
                }
                // Curated tasks similar to past successes go first; requests stay ahead of them, ties keep their order.
                if runtime.jepaEnabled, let firstCurated = cycleQueue.firstIndex(where: { $0.mode == "Curated" }) {
                    // Plain typed steps: chained closures here were too slow to type-check on the Linux CI server.
                    let curated = Array(cycleQueue[firstCurated...])
                    let scores: [Double] = curated.map { entry in
                        Double(runtime.jepa.expectedReward(state: entry.task.title, tag: "autoloop") ?? 0)
                    }
                    let order: [Int] = curated.indices.sorted { (a: Int, b: Int) -> Bool in
                        if scores[a] != scores[b] { return scores[a] > scores[b] }
                        return a < b
                    }
                    cycleQueue.replaceSubrange(firstCurated..., with: order.map { (i: Int) in curated[i] })
                }
                // Rescan only after the code changed: a scan is a full build.
                let head = runProcess("git", args: ["rev-parse", "HEAD"], cwd: repoRoot).output
                if head != scannedCommit {
                    publishLiveState(running: true, mode: "Bug & Warning Fixer", taskTitle: "Looking for compiler warnings", targetFile: "", attempt: 1, stage: "Building from scratch")
                    scannedCommit = head // even if the build fails, or an idle loop would rebuild nonstop
                    if let found = scanCompilerWarnings(repoRoot: repoRoot) {
                        knownWarnings = found
                        TerminalIO.writeOut("[\(timestamp())] Compiler warnings in the app: \(found.count)\n")
                    }
                }
                let fixes = warningTasks(knownWarnings, repoRoot: repoRoot, retiredIDs: retiredIDs)
                // JEPA picks the fix most like past successes.
                var best: (task: AutoLoopTask, score: Double)?
                for fix in fixes {
                    let score = runtime.jepaEnabled ? Double(runtime.jepa.expectedReward(state: fix.title, tag: "autoloop") ?? 0) : 0
                    if best == nil || score > best!.score { best = (fix, score) }
                }
                if let best { cycleQueue.insert(("Bug & Warning Fixer", best.task), at: 0) }
            }
            // With no request waiting there is always a next job: take turns between ideas, tests of
            // finished changes, self-checks and general tests. A turn with nothing to do goes to the next one.
            var idleJob = ""
            if cycleQueue.isEmpty {
                let past = db.listAutoLoopFeatures(limit: 100_000)
                for _ in 0..<4 where cycleQueue.isEmpty && idleJob.isEmpty {
                    idleTurn += 1
                    switch idleTurn % 4 {
                    case 1:
                        // Ideas wait for the user's approval; stop thinking of more while enough are waiting.
                        if options.autoloopOvernight, isForever || brainstormRound < 4, ideasAwaitingApproval(database: db) < maxWaitingIdeas { idleJob = "idea" }
                    case 2:
                        if let built = discoverBuiltTestTask(repoRoot: repoRoot, rows: past) { cycleQueue.append(("Test for a finished change", built)) }
                    case 3:
                        if options.autoloopOvernight, isForever, nextSelfFinding() != nil { idleJob = "self-check" }
                    default:
                        guard writesGeneralTests else { continue }
                        let history = testHistory(past)
                        if let test = discoverAutonomousTestTask(repoRoot: repoRoot, number: history.nextNumber, resting: history.resting) {
                            cycleQueue.append(("Autonomous Regression Test", test))
                        }
                    }
                }
                if cycleQueue.isEmpty && idleJob.isEmpty && isForever { idleJob = "recheck" }
            }

            if !cycleQueue.isEmpty {
                TerminalIO.writeOut("\n\(ANSI.style(ANSI.bold + ANSI.cyan, "=== Cycle \(cycle): \(cycleQueue.count) smart task(s) queued (never repeating completed/retired work) ==="))\n\n")
            }

            for (modeLabel, task) in cycleQueue {
                if iteration >= maxIterations || Date() >= deadline { break }
                if modeLabel == "User Feature Request" {
                    if isAlreadyDone(task) {
                        finishStep(id: task.id, committed: true, detail: "Already in \(task.file)", database: db)
                        continue
                    }
                } else if isAlreadyDone(task) || retiredIDs.contains(task.id) {
                    continue
                }

                let iterStarted = isoFmt.string(from: Date())
                await waitWhilePaused(mode: modeLabel, taskTitle: task.title, targetFile: task.file, taskID: nil, startedAt: iterStarted)

                iteration += 1
                let iterTaskID = "autoloop-\(UUID().uuidString.prefix(8).lowercased())"
                func updateMCPTask(status: String, stage: String, error: String = "", finished: Bool = false) {
                    try? db.upsertMCPTask(
                        id: iterTaskID,
                        kind: "autoloop",
                        label: "AutoLoop [\(iteration)\(isForever ? "" : "/\(maxIterations)")]",
                        prompt: "[\(modeLabel)] \(task.title)",
                        status: status,
                        stage: stage,
                        error: error,
                        createdAt: iterStarted,
                        startedAt: iterStarted,
                        finishedAt: finished ? isoFmt.string(from: Date()) : ""
                    )
                }
                liveSink.reset(header: "=== [\(timestamp())] Cycle \(cycle) · #\(iteration) · \(modeLabel) ===\nRepo   : \(repoRoot.path) [\(branch)]\nTask   : \(task.title)\nTarget : \(task.file)\nModel  : \(activeModelLabel)\n\n")
                if modeLabel == "User Feature Request" {
                    try? db.updateAutoLoopFeatureStatus(id: task.id, status: "in_progress")
                }
                publishLiveState(running: true, mode: modeLabel, taskTitle: task.title, targetFile: task.file, attempt: 1, stage: "Starting…")
                updateMCPTask(status: "running", stage: "Starting with \(activeModelLabel)…")

                let lessonCount = loadLessons(database: db).count
                let iterCapStr = isForever ? "∞" : "\(maxIterations)"
                let budgetStr = isForever ? "FOREVER" : fmtDuration(hours * 3600)
                TerminalIO.writeOut("\n\(ANSI.style(ANSI.bold, "▶ Iteration \(iteration)/\(iterCapStr) [\(fmtDuration(Date().timeIntervalSince(startTime))) / \(budgetStr)] [\(modeLabel)] [Memory: \(lessonCount) lessons] — \(task.title)"))\n")

                let basePrompt = task.prompt + lessonsPromptBlock(database: db)
                var currentPrompt = basePrompt
                var succeeded = false
                var usedRepair = false
                var detailMsg = ""
                var lastCandidate = ""
                var lastErrorForLesson = ""
                var lookedUpFact: String?

                for attempt in 1...attemptsPerTask {
                    await waitWhilePaused(mode: modeLabel, taskTitle: task.title, targetFile: task.file, taskID: iterTaskID, startedAt: iterStarted)
                    let label = attempt == 1 ? "Generating" : "Self-repairing"
                    let attemptTemp = attempt == 1 ? 0.25 : (attempt == 2 ? 0.50 : 0.70)
                    publishLiveState(running: true, mode: modeLabel, taskTitle: task.title, targetFile: task.file, attempt: attempt, stage: "\(label) (attempt \(attempt)/\(attemptsPerTask))")
                    updateMCPTask(status: "running", stage: "\(label) with \(activeModelLabel) (attempt \(attempt)/\(attemptsPerTask))…")
                    appendLiveStream("\n--- \(label) (attempt \(attempt)/\(attemptsPerTask), temp=\(String(format: "%.2f", attemptTemp))) ---\n", flushNow: true)
                    TerminalIO.writeOut("[\(timestamp())] \(label) with \(activeModelLabel) (attempt \(attempt)/\(attemptsPerTask), temp=\(String(format: "%.2f", attemptTemp)))…\n")
                    let rawOut: String
                    do {
                        rawOut = try await generateSwift(prompt: currentPrompt, maxTokens: 1400, temperature: attemptTemp, logHandle: logHandle)
                    } catch {
                        detailMsg = error.localizedDescription
                        appendLiveStream("\n[GENERATE ERROR] \(detailMsg)\n", flushNow: true)
                        try? db.insertAutoLoopError(
                            taskID: task.id,
                            taskTitle: task.title,
                            targetFile: task.file,
                            attempt: attempt,
                            stage: "generate",
                            model: activeModelLabel,
                            errorSummary: detailMsg,
                            errorDetail: String(describing: error)
                        )
                        break
                    }

                    let applyResult: (ok: Bool, info: String)
                    if task.mode == .appendTest {
                        guard let code = extractSwiftBlock(rawOut) else {
                            detailMsg = "Could not extract ```swift block"
                            TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.yellow, "Parse failed: \(detailMsg)"))\n")
                            try? db.insertAutoLoopError(
                                taskID: task.id,
                                taskTitle: task.title,
                                targetFile: task.file,
                                attempt: attempt,
                                stage: "parse",
                                model: activeModelLabel,
                                errorSummary: detailMsg,
                                errorDetail: String(stripANSI(rawOut).prefix(1800))
                            )
                            rollback()
                            currentPrompt = basePrompt + "\n\nPrevious attempt failed: output ONLY ONE Swift function inside ```swift ... ```."
                            usedRepair = true
                            continue
                        }
                        lastCandidate = code
                        let hidden = privateUses(in: code, repoRoot: repoRoot)
                        applyResult = hidden.isEmpty
                            ? applyAppendTest(testsURL: repoRoot.appendingPathComponent(task.file), swiftCode: code)
                            : (false, "The test uses private code it cannot reach: \(hidden.joined(separator: ", "))")
                    } else if task.mode == .appendExtension {
                        guard let code = extractSwiftBlock(rawOut) else {
                            detailMsg = "Could not extract ```swift extension block"
                            TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.yellow, "Parse failed: \(detailMsg)"))\n")
                            try? db.insertAutoLoopError(
                                taskID: task.id,
                                taskTitle: task.title,
                                targetFile: task.file,
                                attempt: attempt,
                                stage: "parse",
                                model: activeModelLabel,
                                errorSummary: detailMsg,
                                errorDetail: String(stripANSI(rawOut).prefix(1800))
                            )
                            rollback()
                            currentPrompt = basePrompt + "\n\nPrevious attempt failed: output ONLY ONE Swift `extension \(task.extensionTypeName ?? "") { static func ... }` inside ```swift ... ```."
                            usedRepair = true
                            continue
                        }
                        lastCandidate = code
                        let targetURL = repoRoot.appendingPathComponent(task.file)
                        let typeName = task.extensionTypeName ?? primaryTypeName(in: (try? String(contentsOf: targetURL, encoding: .utf8)) ?? "", filename: task.file) ?? "Zigvee"
                        applyResult = applyAppendExtension(
                            fileURL: targetURL, typeName: typeName, swiftCode: code,
                            projectFunctions: projectFunctionIndex(repoRoot: repoRoot)
                        )
                    } else if task.mode == .replaceSnippet {
                        if let code = extractSwiftBlock(rawOut) {
                            lastCandidate = code
                            applyResult = applyReplaceSnippet(
                                fileURL: repoRoot.appendingPathComponent(task.file), original: task.original ?? "", replacement: code
                            )
                        } else {
                            lastCandidate = String(rawOut.prefix(1200))
                            applyResult = (false, "No complete ```swift code block in the reply")
                        }
                    } else {
                        guard let sr = extractSearchReplace(rawOut) else {
                            detailMsg = "Could not extract <<<SEARCH/===REPLACE/>>>END block"
                            TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.yellow, "Parse failed: \(detailMsg)"))\n")
                            try? db.insertAutoLoopError(
                                taskID: task.id,
                                taskTitle: task.title,
                                targetFile: task.file,
                                attempt: attempt,
                                stage: "parse",
                                model: activeModelLabel,
                                errorSummary: detailMsg,
                                errorDetail: String(stripANSI(rawOut).prefix(1800))
                            )
                            rollback()
                            currentPrompt = basePrompt + "\n\nPrevious attempt failed: output EXACTLY ONE <<<SEARCH / ===REPLACE / >>>END block (do NOT repeat <<<SEARCH)."
                            usedRepair = true
                            continue
                        }
                        lastCandidate = sr.replace
                        applyResult = applySearchReplace(
                            fileURL: repoRoot.appendingPathComponent(task.file),
                            search: sr.search,
                            replace: sr.replace,
                            preserveSearch: task.preserveSearch
                        )
                    }

                    if !applyResult.ok {
                        detailMsg = applyResult.info
                        lastErrorForLesson = applyResult.info
                        TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.yellow, "Apply failed: \(applyResult.info)"))\n")
                        try? db.insertAutoLoopError(
                            taskID: task.id,
                            taskTitle: task.title,
                            targetFile: task.file,
                            attempt: attempt,
                            stage: "apply",
                            model: activeModelLabel,
                            errorSummary: applyResult.info,
                            errorDetail: applyResult.info,
                            candidateSnippet: lastCandidate
                        )
                        rollback()
                        currentPrompt = basePrompt + "\n\nPrevious attempt failed to apply (\(applyResult.info)). Fix that exact issue and preserve all required lines."
                        usedRepair = true
                        continue
                    }

                    let hyg = hygieneCheck()
                    if !hyg.ok {
                        detailMsg = hyg.msg
                        TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.red, "Hygiene check failed: \(hyg.msg)"))\n")
                        try? db.insertAutoLoopError(
                            taskID: task.id,
                            taskTitle: task.title,
                            targetFile: task.file,
                            attempt: attempt,
                            stage: "hygiene",
                            model: activeModelLabel,
                            errorSummary: hyg.msg,
                            errorDetail: hyg.msg,
                            candidateSnippet: lastCandidate
                        )
                        rollback()
                        break
                    }

                    publishLiveState(running: true, mode: modeLabel, taskTitle: task.title, targetFile: task.file, attempt: attempt, stage: "Running SwiftPM tests (attempt \(attempt)/\(attemptsPerTask))")
                    appendLiveStream("\n[Running swift test (all \(testGroups.count) groups)…]\n", flushNow: true)
                    updateMCPTask(status: "running", stage: "Running SwiftPM regression tests (attempt \(attempt)/\(attemptsPerTask))…")
                    TerminalIO.writeOut("[\(timestamp())] Running SwiftPM regression tests (all \(testGroups.count) groups)…\n")
                    var testRes = runProcess("swift", args: ["test", "--filter", testGroups.joined(separator: "|")], cwd: repoRoot, timeoutSeconds: 900)
                    var failedStage = "swift_test"
                    if testRes.exitCode == 0 && task.mode == .appendTest {
                        // Idempotency guardrail: re-run LocalAILoopTests a 2nd time (~0.01s) so a new test
                        // that leaks state to a fixed temp file can never poison subsequent iterations.
                        let repeatRes = runProcess("swift", args: ["test", "--filter", "LocalAILoopTests"], cwd: repoRoot)
                        if repeatRes.exitCode != 0 {
                            failedStage = "idempotency"
                            testRes = (repeatRes.exitCode, "Idempotency check failed on 2nd run (use a UUID temp dir + defer cleanup!):\n" + repeatRes.output)
                        }
                    }
                    if testRes.exitCode == 0 && modeLabel == "Bug & Warning Fixer" {
                        // Passing tests is not enough: the warning must be gone and no new one added.
                        updateMCPTask(status: "running", stage: "Checking that the warning is gone…")
                        let left = scanCompilerWarnings(repoRoot: repoRoot)
                        if left == nil || left!.count >= knownWarnings.count || left!.contains(where: { $0.id == task.id }) {
                            failedStage = "warning_check"
                            let now = (left ?? []).filter { $0.file == task.file }.map { "\($0.file):\($0.line):1: error: still warns: \($0.message)" }
                            testRes = (1, now.isEmpty ? "error: the warning count did not go down" : now.joined(separator: "\n"))
                        }
                    }
                    if testRes.exitCode == 0 {
                        succeeded = true
                        detailMsg = applyResult.info
                        break
                    } else {
                        let errSummary = extractCompilerErrors(testRes.output, maxLines: 20)
                        let cleanDetail = extractCompilerErrors(testRes.output, maxLines: 45)
                        lastErrorForLesson = errSummary
                        appendLiveStream("\n[BUILD/TEST FAILED]\n\(errSummary)\n", flushNow: true)
                        try? db.insertAutoLoopError(
                            taskID: task.id,
                            taskTitle: task.title,
                            targetFile: task.file,
                            attempt: attempt,
                            stage: failedStage,
                            model: activeModelLabel,
                            errorSummary: errSummary,
                            errorDetail: String(cleanDetail.prefix(2400)),
                            candidateSnippet: lastCandidate
                        )
                        TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.yellow, "Build/test failed on attempt \(attempt):\n\(errSummary)"))\n")
                        rollback()
                        let hints = repairHints(errors: errSummary, candidate: lastCandidate, functions: projectFunctions(repoRoot: repoRoot))
                        lookedUpFact = hints.first ?? lookedUpFact
                        if attempt < attemptsPerTask {
                            usedRepair = true
                            // The general lessons are left out here to make room for the code, its errors and the real signatures.
                            let facts = hints.isEmpty ? "" : "\nREAL PROJECT CODE you must match:\n" + String(hints.map { "- \($0)" }.joined(separator: "\n").prefix(1000)) + "\n"
                            currentPrompt = task.prompt
                                + "\n\nYour previous code was:\n```swift\n\(numberLines(lastCandidate))\n```\n"
                                + "It FAILED with these exact compiler/test errors:\n```\n\(errSummary.prefix(1300))\n```\n"
                                + facts
                                + "CRITICAL: DO NOT repeat the broken line(s) or nonexistent APIs from your previous attempt. "
                                + "Fix EVERY error above by changing the failing expression/approach and output ONLY the corrected result in the required format."
                        } else {
                            detailMsg = errSummary.components(separatedBy: .newlines).first ?? "Build/test failed after repair"
                        }
                    }
                }

                if !lastErrorForLesson.isEmpty,
                   let lesson = lookedUpFact ?? deriveLessonFromError(taskID: task.id, errorSummary: lastErrorForLesson),
                   recordLesson(lesson, database: db) {
                    lessonsLearned += 1
                    TerminalIO.writeOut("[\(timestamp())] 🧠 Learned Swift lesson -> zigvee.db: \(lesson)\n")
                }

                if succeeded {
                    #if os(macOS)
                    let needXcode = task.requireXcode || ((accepted + 1) % 3 == 0)
                    if needXcode {
                        TerminalIO.writeOut("[\(timestamp())] Running full Xcode macOS ZigveeGUI regression suite (74+ tests)…\n")
                        let xc = runProcess("xcodebuild", args: ["test", "-project", "Zigvee.xcodeproj", "-scheme", "ZigveeGUI", "-destination", "platform=macOS", "-quiet"], cwd: repoRoot)
                        if xc.exitCode != 0 {
                            let xcClean = stripANSI(xc.output)
                            let xcErrLines = xcClean.components(separatedBy: .newlines).filter {
                                $0.contains("error:") || $0.contains("failed") || $0.contains("XCTAssert")
                            }.suffix(8)
                            let xcReason = xcErrLines.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Xcode suite failed (exit \(xc.exitCode))"
                            TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.red, "Full Xcode regression FAILED — reverting!\n\(xcErrLines.joined(separator: "\n"))"))\n")
                            try? db.insertAutoLoopError(
                                taskID: task.id,
                                taskTitle: task.title,
                                targetFile: task.file,
                                attempt: attemptsPerTask,
                                stage: "xcode_test",
                                model: activeModelLabel,
                                errorSummary: xcErrLines.isEmpty ? xcReason : xcErrLines.joined(separator: "\n"),
                                errorDetail: String(xcClean.suffix(2200)),
                                candidateSnippet: lastCandidate
                            )
                            rollback()
                            reverted += 1
                            recordTaskOutcome(task, committed: false, detail: xcReason)
                            updateMCPTask(status: "failed", stage: "Reverted (Xcode)", error: String(xcReason.prefix(180)), finished: true)
                            try? db.upsertAutoLoopFeature(id: task.id, title: task.title, category: task.category, status: "reverted", targetFile: task.file, description: String(xcReason.prefix(240)))
                            reportRows.append("| \(iteration) | `\(task.id)` | ↩️ REVERTED (Xcode) | \(xcReason.prefix(120)) |")
                            writeBrief()
                            continue
                        }
                        TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.green, "Full Xcode macOS regression PASS!"))\n")
                    }
                    #endif

                    // Stage ONLY the intended target file so stray test artifacts are never committed.
                    _ = runProcess("git", args: ["add", "--", task.file], cwd: repoRoot)
                    _ = runProcess("git", args: ["commit", "-m", "autoloop(\(task.id)): \(task.title)"], cwd: repoRoot)
                    let sha = runProcess("git", args: ["rev-parse", "--short", "HEAD"], cwd: repoRoot).output.trimmingCharacters(in: .whitespacesAndNewlines)
                    accepted += 1
                    recordTaskOutcome(task, committed: true, detail: detailMsg)
                    if usedRepair { repaired += 1 }
                    completedIDs.insert(task.id)
                    let tag = usedRepair ? "COMMITTED (self-repaired)" : "COMMITTED"
                    retiredIDs.insert(task.id)
                    appendLiveStream("\n✅ \(tag) [\(sha)] — \(task.title)\n", flushNow: true)
                    publishLiveState(running: true, mode: modeLabel, taskTitle: task.title, targetFile: task.file, attempt: attemptsPerTask, stage: "✅ Committed [\(sha)]")
                    updateMCPTask(status: "completed", stage: "✅ \(tag) [\(sha)]", finished: true)
                    if modeLabel == "User Feature Request" {
                        finishStep(id: task.id, committed: true, commitSHA: sha, detail: detailMsg, database: db)
                    } else {
                        try? db.upsertAutoLoopFeature(id: task.id, title: task.title, category: task.category, status: "committed", commitSHA: sha, targetFile: task.file, description: detailMsg)
                    }
                    TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.bold + ANSI.green, "✅ \(tag) [\(sha)] — \(task.title)"))\n")
                    reportRows.append("| \(iteration) | `\(task.id)` | ✅ \(tag) (`\(sha)`) | \(detailMsg) |")
                } else {
                    rollback()
                    reverted += 1
                    recordTaskOutcome(task, committed: false, detail: detailMsg)
                    taskFailures[task.id, default: 0] += 1
                    // Retire autonomous tasks after 1 attempt and curated tasks after 2 failures so it NEVER loops endlessly on stuck tasks
                    if modeLabel != "Curated" || (taskFailures[task.id] ?? 0) >= 2 {
                        retiredIDs.insert(task.id)
                    }
                    appendLiveStream("\n↩️ REVERTED — \(task.title) (\(detailMsg.prefix(160)))\n", flushNow: true)
                    publishLiveState(running: true, mode: modeLabel, taskTitle: task.title, targetFile: task.file, attempt: attemptsPerTask, stage: "Reverted — moving to next smart task")
                    updateMCPTask(status: "failed", stage: "Reverted after \(attemptsPerTask) attempts", error: String(detailMsg.prefix(180)), finished: true)
                    if modeLabel == "User Feature Request" {
                        finishStep(id: task.id, committed: false, detail: detailMsg, database: db)
                    } else {
                        try? db.upsertAutoLoopFeature(id: task.id, title: task.title, category: task.category, status: "reverted", targetFile: task.file, description: String(detailMsg.prefix(240)))
                    }
                    TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.red, "↩️ REVERTED — \(task.title) (\(detailMsg.prefix(120)))"))\n")
                    reportRows.append("| \(iteration) | `\(task.id)` | ↩️ REVERTED | \(detailMsg.prefix(120)) |")
                }

                // A forever loop never reaches the end of the run, so learn along the way.
                outcomesSinceLearning += 1
                if runtime.jepaEnabled, outcomesSinceLearning >= 5, let learned = try? runtime.jepa.learnFromEpisodes() {
                    outcomesSinceLearning = 0
                    TerminalIO.writeOut("[\(timestamp())] \(ZigveeRuntime.learnText(learned))\n")
                }

                let totalDone = accepted + reverted
                let rate = totalDone > 0 ? (Double(accepted) / Double(totalDone) * 100.0) : 0.0
                let savings = db.localTokenSavingsSummary()
                TerminalIO.writeOut(String(format: "Scoreboard: %d committed (%d self-repaired) | %d reverted | %d lessons | %d local tok (~$%.2f saved) | %.0f%% pass | elapsed %@\n",
                                           accepted, repaired, reverted, lessonsLearned, savings.totalTokens, savings.estimatedUSDSaved, rate, fmtDuration(Date().timeIntervalSince(startTime))))
                writeBrief()
            }

            if hasRequests { continue }

            if !idleJob.isEmpty && Date() < deadline {
                await waitWhilePaused(mode: idleJob, taskTitle: "Paused before the next job", targetFile: "", taskID: nil, startedAt: isoFmt.string(from: Date()))
            }
            switch idleJob {
            case "idea":
                brainstormRound += 1
                await runBrainstormRound(brainstormRound + firstIdeaRound)
                writeBrief()
            case "self-check":
                if let finding = nextSelfFinding() { await runSelfCheck(finding) }
            case "recheck":
                runRecheck()
            default:
                break
            }

            if !isForever && cycle >= 3 { break }
            if isForever {
                publishLiveState(running: true, mode: "Cooldown", taskTitle: "Choosing the next job", targetFile: "", attempt: 0, stage: "Your requests and approved ideas go first")
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }

        publishLiveState(running: false, mode: "Idle", taskTitle: "Completed", targetFile: "", attempt: 0, stage: "AutoLoop finished (\(accepted) committed)")

        if runtime.jepaEnabled, let learned = try? runtime.jepa.learnFromEpisodes() {
            TerminalIO.writeOut("[\(timestamp())] \(ZigveeRuntime.learnText(learned))\n")
        }

        #if os(macOS)
        if accepted > 0 {
            TerminalIO.writeOut("\n[\(timestamp())] Running final full macOS Xcode audit (74+ tests)…\n")
            let xc = runProcess("xcodebuild", args: ["test", "-project", "Zigvee.xcodeproj", "-scheme", "ZigveeGUI", "-destination", "platform=macOS", "-quiet"], cwd: repoRoot)
            TerminalIO.writeOut("[\(timestamp())] Final Xcode audit: \(xc.exitCode == 0 ? "PASS" : "FAIL")\n")
        }
        #endif

        writeBrief()
        TerminalIO.writeOut("\n\(ANSI.style(ANSI.bold + ANSI.cyan, "=== Zigvee Swift AutoLoop Complete ==="))\n")
        TerminalIO.writeOut("  Branch        : \(branch) (main untouched)\n")
        TerminalIO.writeOut("  Committed     : \(accepted)\n")
        TerminalIO.writeOut("  Morning Brief : \(briefURL.path)\n\n")
    }

    // MARK: - 100% Swift Local AI Codebase-to-Wiki Documentation Loop (`zigvee --wiki-loop`)

    struct WikiDocTarget: Sendable {
        let pageFile: String
        let title: String
        let sourceFiles: [String]
        let focus: String
    }

    static let wikiDocTargets: [WikiDocTarget] = [
        WikiDocTarget(
            pageFile: "Codebase-Architecture-Overview.md",
            title: "Codebase Architecture Overview",
            sourceFiles: ["Package.swift", "zigvee/Zigvee.swift", "zigvee/ZigveeDatabase.swift", "zigvee/MCPServer.swift", "zigvee/AutoLoop.swift"],
            focus: "High-level architecture of Zigvee's 100% Swift cross-platform codebase (CLI, macOS ZigveeGUI, Linux GTK/WebKit2GTK ZigveeApp, Windows desktop, shared zigvee/ core modules, SQLite zigvee.db, and SwiftPM targets)."
        ),
        WikiDocTarget(
            pageFile: "Native-Inference-and-Chat-Formatters.md",
            title: "Native Inference & Chat Formatters",
            sourceFiles: ["zigvee/NativeLlamaEngine.swift", "zigvee/LlamaServer.swift", "zigvee/ChatClient.swift", "zigvee/QwenChatFormatter.swift"],
            focus: "In-process llama.cpp Apple Silicon Metal engine (NativeLlamaActor), streaming callbacks, llama-server/Ollama client, ChatTemplateFamily auto-detection (Qwen, Gemma, Phi-4, Llama 3), tool-call parsing, and StreamTagSplitter."
        ),
        WikiDocTarget(
            pageFile: "Cross-Platform-Desktop-Backend.md",
            title: "Cross-Platform Desktop Backend",
            sourceFiles: ["zigvee/DesktopApp.swift", "zigvee/DesktopProviders.swift", "zigvee/DesktopModels.swift", "zigvee/DesktopStudio.swift", "zigvee/DesktopTools.swift"],
            focus: "Shared 100% Swift desktop backend powering Linux and Windows apps: local HTTP /desktop-api/* bridge, providers, conversation/folder/tag management, local-only privacy guard, and studio integrations."
        ),
        WikiDocTarget(
            pageFile: "Built-In-Web-Server-and-SQLite-API.md",
            title: "Built-In Web Server & SQLite API",
            sourceFiles: ["zigvee/WebServer.swift", "zigvee/SQLiteStore.swift", "zigvee/WindowsCompat.swift"],
            focus: "BuiltInWebServer static & dynamic serving, MIME types, POSIX/Winsock networking compatibility, SQLiteStore salted PBKDF2-HMAC-SHA256 auth, Bearer tokens, and authenticated JSON collection CRUD API."
        ),
        WikiDocTarget(
            pageFile: "CLI-Reference.md",
            title: "CLI Reference",
            sourceFiles: ["zigvee/CLIOptions.swift", "zigvee/Zigvee.swift", "zigvee/TerminalUI.swift"],
            focus: "Complete reference of every Zigvee CLI flag, interactive slash command, JSON output modes, media generation flags, optimizer/RAG flags, Hot-Swap, JEPA, AutoLoop, and Wiki-Loop usage examples."
        ),
        WikiDocTarget(
            pageFile: "MCP-Server-and-Web-Console.md",
            title: "MCP Server & Web Console",
            sourceFiles: ["zigvee/MCPServer.swift"],
            focus: "BuiltInMCPServer REST API routes, OpenAI-compatible endpoints, JSON-RPC /mcp tools, /login PBKDF2 session cookies, /coder live streaming window, Live Task Queue, workspace config, and feature request queue."
        ),
        WikiDocTarget(
            pageFile: "Autonomous-AI-Loop.md",
            title: "Autonomous AI Loop",
            sourceFiles: ["zigvee/AutoLoop.swift"],
            focus: "100% Swift AutoLoop architecture: isolated branches, user feature request queue, .appendExtension & fuzzy SEARCH/REPLACE engines, brace-balance & hygiene guardrails, episodic Swift lessons, error telemetry, and token savings accounting."
        ),
        WikiDocTarget(
            pageFile: "Hot-Code-Swapping.md",
            title: "3-Level Hot Code Swapping",
            sourceFiles: ["zigvee/HotCodeSwap.swift"],
            focus: "Erlang/OTP-inspired 100% Swift 3-level hot swapping: Level 1 dlopen/dlsym two-version Current/Old modules & purge rules, Level 2 .appup/.relup stateful upgrades & socket FD handoff, Level 3 signed/SHA-256 system patches, rollback, and sanity checks."
        ),
        WikiDocTarget(
            pageFile: "JEPA-World-Model.md",
            title: "JEPA World Model & REST APIs",
            sourceFiles: ["zigvee/JEPAEngine.swift"],
            focus: "100% Swift Joint-Embedding Predictive Architecture: 256-dim perception, 64-dim Context Encoder & Action-Conditioned Predictor, stop-gradient EMA Target Encoder with VICReg anti-collapse regularization, Episodic Latent Memory, Critic, and Multi-Step Planner."
        ),
        WikiDocTarget(
            pageFile: "SQLite-Database-RAG-and-Optimizer.md",
            title: "SQLite Database, FTS5 RAG & Model Optimizer",
            sourceFiles: ["zigvee/ZigveeDatabase.swift", "zigvee/LocalRAG.swift", "zigvee/ModelOptimizer.swift"],
            focus: "Unified zigvee.db WAL schema & tables, FTS5 BM25 Local RAG indexing/search/citations, GGUF v2/v3 header inspection, pure-Swift F16/Q8_0 quantization, magnitude pruning, and local benchmark tracking."
        ),
        WikiDocTarget(
            pageFile: "Markdown-Memory-System.md",
            title: "Markdown Memory System",
            sourceFiles: ["zigvee/MemoryStore.swift"],
            focus: "MemoryStore cross-platform Markdown topic persistence backed by zigvee.db, topic sanitization, path-traversal protection, /remember & /forget workflows, and episodic memory integration."
        ),
        WikiDocTarget(
            pageFile: "Tools-and-Safety.md",
            title: "Local Tools & Safety Guardrails",
            sourceFiles: ["zigvee/Tools.swift"],
            focus: "Built-in local agent tools (read_file, write_file, list_dir, run_command, search_knowledge, memory tools), approval prompts, output truncation, path safety, and cross-platform subprocess handling."
        ),
        WikiDocTarget(
            pageFile: "Music-Studio.md",
            title: "Music Studio",
            sourceFiles: ["zigvee/MusicModels.swift", "zigvee/DesktopMusic.swift"],
            focus: "100% Swift Music Studio data models, genre presets, singer profiles, ACE-Step v1.5 / Stable Audio / MusicGen / DiffRhythm support, tiled VAE decoding for long tracks, and CLI/MCP audio generation."
        ),
        WikiDocTarget(
            pageFile: "Local-Model-Training.md",
            title: "Local Model Training & Export",
            sourceFiles: ["zigvee/DesktopTrainer.swift"],
            focus: "Local dataset management, fine-tuning / training configuration, magnitude pruning, and quantized GGUF export (F32/F16/Q8_0) across Zigvee."
        ),
        WikiDocTarget(
            pageFile: "Building-and-Testing.md",
            title: "Building & Testing Zigvee",
            sourceFiles: ["Package.swift", "Tests/ZigveeLinuxTests/LinuxCoreTests.swift", "Tests/ZigveeLinuxTests/LocalAILoopTests.swift"],
            focus: "SwiftPM & Xcode builds across macOS Apple Silicon, Linux ARM64/x86_64, and Windows x64, plus LinuxCoreTests and LocalAILoopTests regression suites."
        )
    ]

    static func extractSwiftCodebaseDigest(repoRoot: URL, sourceFiles: [String], maxChars: Int = 5200) -> String {
        var sections: [String] = []
        for rel in sourceFiles {
            let url = repoRoot.appendingPathComponent(rel)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let lines = text.components(separatedBy: .newlines)
            var picked: [String] = ["// File: \(rel) (\(lines.count) lines)"]
            for line in lines {
                let t = line.trimmingCharacters(in: .whitespaces)
                let isSig = t.hasPrefix("///") ||
                    t.hasPrefix("// MARK:") ||
                    t.hasPrefix("enum ") || t.hasPrefix("struct ") || t.hasPrefix("final class ") || t.hasPrefix("class ") || t.hasPrefix("actor ") || t.hasPrefix("extension ") ||
                    t.hasPrefix("case ") && !t.contains(":") ||
                    t.hasPrefix("init(") || t.hasPrefix("static func ") || t.hasPrefix("func ") ||
                    t.contains("\"/api/v1/") || t.contains("\"/v1/") ||
                    (rel.hasSuffix("CLIOptions.swift") && t.hasPrefix("case \"--"))
                if isSig && !t.hasPrefix("private ") {
                    let clean = t.components(separatedBy: "{").first?.trimmingCharacters(in: .whitespaces) ?? t
                    picked.append(String(clean.prefix(140)))
                }
                if picked.count >= 65 { break }
            }
            sections.append(picked.joined(separator: "\n"))
        }
        let joined = sections.joined(separator: "\n\n")
        return joined.count > maxChars ? String(joined.prefix(maxChars)) + "\n// ... (truncated)" : joined
    }

    static func sanitizeWikiMarkdown(_ raw: String) -> String {
        var text = stripANSI(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip outer ```markdown ... ``` wrapper if the model wrapped the whole document
        if let m = firstRegexMatch(#"^```(?:markdown|md)?\s*\r?\n([\s\S]*?)\r?\n```\s*$"#, in: text), m.count >= 2 {
            text = m[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    static func isCleanPublicWikiMarkdown(_ markdown: String, existingLength: Int) -> (ok: Bool, reason: String) {
        if markdown.count < 500 {
            return (false, "Output too short (\(markdown.count) chars < 500)")
        }
        if !markdown.hasPrefix("# ") {
            return (false, "Missing top-level '# Title' Markdown heading")
        }
        if existingLength > 1200 && markdown.count < Int(Double(existingLength) * 0.45) {
            return (false, "Safety guard: new doc (\(markdown.count) chars) would shrink existing page (\(existingLength) chars) by >55%")
        }
        let extraPrivatePatterns = forbiddenPatterns + [
            #"192\.168\.\d+\.\d+"#,
            #"10\.\d+\.\d+\.\d+"#,
            #"172\.(?:1[6-9]|2\d|3[01])\.\d+\.\d+"#
        ]
        for pat in extraPrivatePatterns {
            if markdown.range(of: pat, options: [.regularExpression, .caseInsensitive]) != nil {
                return (false, "Public-hygiene guard rejected output (matched pattern `\(pat)`)")
            }
        }
        return (true, "clean")
    }

    static func ensureSidebarLink(wikiDir: URL, pageFile: String, title: String) {
        let sidebarURL = wikiDir.appendingPathComponent("_Sidebar.md")
        guard var sidebar = try? String(contentsOf: sidebarURL, encoding: .utf8) else { return }
        let slug = URL(fileURLWithPath: pageFile).deletingPathExtension().lastPathComponent
        if sidebar.contains("(\(slug))") || sidebar.contains("[[\(slug)") { return }
        if !sidebar.hasSuffix("\n") { sidebar.append("\n") }
        sidebar.append("- [\(title)](\(slug))\n")
        try? sidebar.write(to: sidebarURL, atomically: true, encoding: .utf8)
    }

    static func runWikiLoop(options: CLIOptions) async {
        let db: ZigveeDatabase
        do {
            db = try ZigveeDatabase.shared()
        } catch {
            TerminalIO.writeErr("Failed opening zigvee.db: \(error.localizedDescription)\n")
            terminate(1)
        }

        let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("Package.swift").path) else {
            TerminalIO.writeErr("Error: Run `zigvee --wiki-loop` from the Zigvee repository root.\n")
            terminate(1)
        }
        let wikiDir = options.wikiDir.standardizedFileURL
        guard FileManager.default.fileExists(atPath: wikiDir.appendingPathComponent(".git").path) else {
            TerminalIO.writeErr("Error: Wiki git repo not found at \(wikiDir.path). Pass --wiki-dir <path>.\n")
            terminate(1)
        }

        let wikiBranch = options.wikiBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wikiBranch.isEmpty, wikiBranch != "main", wikiBranch != "master" else {
            TerminalIO.writeErr("Safety guard: refusing to run --wiki-loop directly on '\(wikiBranch)'. Use --wiki-branch docs/local-ai-wiki-loop.\n")
            terminate(1)
        }

        let curWikiBranch = runProcess("git", args: ["rev-parse", "--abbrev-ref", "HEAD"], cwd: wikiDir).output.trimmingCharacters(in: .whitespacesAndNewlines)
        if curWikiBranch != wikiBranch {
            let exists = runProcess("git", args: ["rev-parse", "--verify", wikiBranch], cwd: wikiDir).exitCode == 0
            let sw = runProcess("git", args: exists ? ["checkout", wikiBranch] : ["checkout", "-b", wikiBranch], cwd: wikiDir)
            guard sw.exitCode == 0 else {
                TerminalIO.writeErr("Failed switching wiki repo to branch \(wikiBranch): \(sw.output)\n")
                terminate(1)
            }
        }

        let remoteMCPURL = options.mcpClientURL ?? options.url
        let modelURL: URL
        let activeModelLabel: String
        if remoteMCPURL != nil {
            modelURL = URL(fileURLWithPath: "/dev/null")
            activeModelLabel = (options.model?.isEmpty == false) ? options.model! : "qwen2.5-coder:7b-instruct-q5_K_M"
        } else {
            if let m = options.model {
                let candidate = expandPath(m)
                modelURL = FileManager.default.fileExists(atPath: candidate.path)
                    ? candidate
                    : options.modelsDir.appendingPathComponent(m)
            } else {
                let preferred = options.modelsDir.appendingPathComponent(defaultModelFile)
                let fallback = options.modelsDir.appendingPathComponent(fallbackModelFile)
                if FileManager.default.fileExists(atPath: preferred.path) {
                    modelURL = preferred
                } else if FileManager.default.fileExists(atPath: fallback.path) {
                    modelURL = fallback
                } else {
                    modelURL = ModelStore.listGGUFModels(in: options.modelsDir).first ?? preferred
                }
            }
            guard FileManager.default.fileExists(atPath: modelURL.path) else {
                TerminalIO.writeErr("Error: Local GGUF model not found at \(modelURL.path)\n")
                terminate(1)
            }
            activeModelLabel = modelURL.lastPathComponent
        }

        let startTime = Date()
        let isForever = options.autoloopForever
        let hours = max(0.05, options.autoloopHours)
        let deadline = isForever ? Date.distantFuture : startTime.addingTimeInterval(hours * 3600.0)
        let maxIterations = isForever ? Int.max : max(1, options.autoloopMaxIterations)

        TerminalIO.writeOut(ANSI.style(ANSI.bold + ANSI.cyan, """
        \n==============================================================================
          Zigvee 100% Swift Local AI Codebase-to-Wiki Documentation Loop ($0 Tokens!)
        ==============================================================================\n
        """))
        TerminalIO.writeOut("  Codebase        : \(repoRoot.path)\n")
        TerminalIO.writeOut("  Wiki Repo       : \(wikiDir.path) [branch: \(wikiBranch) — master untouched]\n")
        TerminalIO.writeOut("  Local Model     : \(activeModelLabel)\(remoteMCPURL.map { " (Remote MCP: \($0.absoluteString))" } ?? " (Local Metal GPU)")\n")
        TerminalIO.writeOut("  Database        : \(db.databaseURL.path) (token savings tracked live!)\n")
        TerminalIO.writeOut("  Targets         : \(wikiDocTargets.count) codebase documentation pages\n")
        TerminalIO.writeOut("  Budget          : \(isForever ? "FOREVER (Ctrl+C to stop cleanly)" : "\(String(format: "%.1fh", hours)) / max \(maxIterations) pages")\n\n")

        #if canImport(llama)
        var persistentActor: NativeLlamaActor? = nil
        if remoteMCPURL == nil {
            TerminalIO.writeOut("[\(timestamp())] Loading \(modelURL.lastPathComponent) ONCE into Apple Silicon Metal VRAM…\n")
            do {
                persistentActor = try NativeLlamaActor(modelPath: modelURL, ctxSize: 4096, gpuLayers: 99, verbose: false)
                TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.green, "Metal GPU model loaded and ready!"))\n\n")
            } catch {
                TerminalIO.writeErr("Failed loading GGUF model: \(error.localizedDescription)\n")
                terminate(1)
            }
        }
        defer { persistentActor?.releaseResourcesSync() }
        #endif

        var iteration = 0
        var pass = 0
        var committed = 0
        var skipped = 0

        while iteration < maxIterations && Date() < deadline {
            pass += 1
            TerminalIO.writeOut(ANSI.style(ANSI.bold + ANSI.cyan, "\n=== Wiki Documentation Pass #\(pass) (\(wikiDocTargets.count) modules) ===\n"))
            for target in wikiDocTargets {
                if iteration >= maxIterations || Date() >= deadline { break }
                iteration += 1
                let pageURL = wikiDir.appendingPathComponent(target.pageFile)
                let existing = (try? String(contentsOf: pageURL, encoding: .utf8)) ?? ""
                let digest = extractSwiftCodebaseDigest(repoRoot: repoRoot, sourceFiles: target.sourceFiles, maxChars: 4400)

                let existingPreview = existing.isEmpty
                    ? "(New page — does not exist yet!)"
                    : String(existing.prefix(2400))

                let prompt = """
                You are documenting the open-source **Zigvee** 100% Swift codebase for the public GitHub Wiki (`\(target.pageFile)`).
                Copyright: MIT — Zigvee LLC (Brandon McClain, zigvee.com).

                Documentation Goal:
                - Page Title: `\(target.title)`
                - Focus: \(target.focus)
                - Pass #\(pass): \(existing.isEmpty ? "Write a thorough, accurate, well-structured developer wiki page." : "Improve, verify, and expand the existing wiki page using the live Swift source code below — keep all accurate sections, add missing APIs/types/examples/architecture tables, and tighten clarity.")

                LIVE SWIFT CODEBASE SIGNATURES & ROUTES (`\(target.sourceFiles.joined(separator: ", "))`):
                ```swift
                \(digest)
                ```

                EXISTING WIKI PAGE (`\(target.pageFile)`):
                \(existingPreview)

                STRICT RULES:
                1. Start directly with `# \(target.title)` on line 1 (NO outer markdown code fence around the whole page).
                2. Document ONLY real types, methods, CLI flags, SQLite tables, and REST routes verified in the Swift signatures above.
                3. Include clean Markdown sections: Overview, Key Components / Architecture (table), Key APIs / Usage Examples (Swift or CLI snippets), and Safety / Cross-Platform Notes.
                4. PUBLIC REPO HYGIENE: NEVER include any private IP addresses, real passwords, API keys, or secrets (use placeholders like `<host>`, `<your-api-key>`).
                """

                TerminalIO.writeOut("\n\(ANSI.style(ANSI.bold, "▶ [Pass \(pass) · #\(iteration)] Documenting \(target.pageFile) from \(target.sourceFiles.count) Swift file(s)…"))\n")
                TerminalIO.writeOut(ANSI.style(ANSI.dim, "--- Local AI (\(activeModelLabel)) streaming ---\n"))

                let rawOut: String
                do {
                    if let remote = remoteMCPURL {
                        rawOut = try await generateRemoteMCPSwift(
                            baseURL: remote,
                            modelName: activeModelLabel,
                            apiKey: options.mcpAPIKey,
                            prompt: prompt,
                            maxTokens: 1800,
                            temperature: pass == 1 ? 0.30 : 0.45,
                            database: db,
                            logHandle: nil
                        )
                    } else {
                        #if canImport(llama)
                        guard let actor = persistentActor else { throw NSError(domain: "WikiLoop", code: 1) }
                        let callbacks = StreamCallbacks(onContent: { tok in
                            TerminalIO.writeOut(ANSI.style(ANSI.dim, tok))
                        })
                        let res = try await actor.generate(
                            messages: [
                                ["role": "system", "content": "You are a senior Swift technical writer documenting the open-source Zigvee codebase for GitHub Wiki. Be accurate, clear, and never invent private data."],
                                ["role": "user", "content": prompt]
                            ],
                            tools: nil,
                            temperature: pass == 1 ? 0.30 : 0.45,
                            maxTokens: 1800,
                            enableThinking: false,
                            callbacks: callbacks
                        )
                        let pTok = (res.timings["prompt_n"] as? Int) ?? max(1, prompt.count / 4)
                        let cTok = (res.timings["predicted_n"] as? Int) ?? max(1, res.content.count / 4)
                        try? db.insertTokenUsage(
                            provider: "local-wiki-loop",
                            model: modelURL.lastPathComponent,
                            promptTokens: pTok,
                            completionTokens: cTok
                        )
                        rawOut = res.content
                        #else
                        throw NSError(domain: "WikiLoop", code: 1, userInfo: [NSLocalizedDescriptionKey: "In-process llama.cpp unavailable; pass --mcp-url"])
                        #endif
                    }
                } catch {
                    TerminalIO.writeOut("\n[\(timestamp())] \(ANSI.style(ANSI.red, "Generation error: \(error.localizedDescription)"))\n")
                    skipped += 1
                    continue
                }
                TerminalIO.writeOut(ANSI.style(ANSI.dim, "\n--- End local AI output ---\n"))

                let cleaned = sanitizeWikiMarkdown(rawOut)
                let check = isCleanPublicWikiMarkdown(cleaned, existingLength: existing.count)
                if !check.ok {
                    TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.yellow, "↩️ Skipped \(target.pageFile): \(check.reason)"))\n")
                    skipped += 1
                    continue
                }

                do {
                    try (cleaned + "\n").write(to: pageURL, atomically: true, encoding: .utf8)
                    ensureSidebarLink(wikiDir: wikiDir, pageFile: target.pageFile, title: target.title)
                    let diffStatus = runProcess("git", args: ["status", "--porcelain"], cwd: wikiDir).output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if diffStatus.isEmpty {
                        TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.dim, "No changes for \(target.pageFile)"))\n")
                        skipped += 1
                    } else {
                        _ = runProcess("git", args: ["add", target.pageFile, "_Sidebar.md"], cwd: wikiDir)
                        let verb = existing.isEmpty ? "create" : "update"
                        _ = runProcess("git", args: ["commit", "-m", "docs(wiki-loop): \(verb) \(target.pageFile) from Swift codebase (pass \(pass))"], cwd: wikiDir)
                        let sha = runProcess("git", args: ["rev-parse", "--short", "HEAD"], cwd: wikiDir).output.trimmingCharacters(in: .whitespacesAndNewlines)
                        committed += 1
                        TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.bold + ANSI.green, "✅ COMMITTED [\(sha)] \(target.pageFile) (\(cleaned.count) chars)"))\n")
                    }
                } catch {
                    TerminalIO.writeOut("[\(timestamp())] \(ANSI.style(ANSI.red, "Write failed for \(target.pageFile): \(error.localizedDescription)"))\n")
                    skipped += 1
                }

                let savings = db.localTokenSavingsSummary()
                TerminalIO.writeOut(String(format: "Wiki Scoreboard: %d committed | %d skipped | %d total local tok (~$%.2f saved) | elapsed %@\n",
                                           committed, skipped, savings.totalTokens, savings.estimatedUSDSaved, fmtDuration(Date().timeIntervalSince(startTime))))
            }
            if !isForever { break }
        }

        TerminalIO.writeOut("\n\(ANSI.style(ANSI.bold + ANSI.cyan, "=== Zigvee Local AI Wiki Loop Complete ==="))\n")
        TerminalIO.writeOut("  Wiki Branch : \(wikiBranch) (master untouched)\n")
        TerminalIO.writeOut("  Committed   : \(committed) page update(s)\n\n")
    }
}

// MARK: - Useful Work: Compiler Warnings, Planned Requests & Real Signatures

extension AutoLoop {
    /// One compiler warning in the app's own code. `id` survives line shifts, so a failed fix is not retried under a new name.
    struct BuildWarning: Equatable {
        let id: String
        let file: String
        let line: Int
        let message: String
    }

    /// Builds from scratch in a private folder: a cached build does not repeat its warnings. Returns nil if the build fails.
    static func scanCompilerWarnings(repoRoot: URL) -> [BuildWarning]? {
        let scratch = repoRoot.appendingPathComponent(".build/autoloop-warnings")
        try? FileManager.default.removeItem(at: scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let build = runProcess("swift", args: ["build", "--scratch-path", scratch.path], cwd: repoRoot, timeoutSeconds: 900)
        return build.exitCode == 0 ? parseWarnings(build.output, repoRoot: repoRoot) : nil
    }

    static func parseWarnings(_ output: String, repoRoot: URL) -> [BuildWarning] {
        let prefix = repoRoot.path.hasSuffix("/") ? repoRoot.path : repoRoot.path + "/"
        var seen = Set<String>()
        var sources: [String: [String]] = [:]
        var found: [BuildWarning] = []
        for line in stripANSI(output).components(separatedBy: .newlines) {
            guard let m = firstRegexMatch(#"^(/.+?\.swift):(\d+):\d+: warning: (.+)$"#, in: line),
                  let number = Int(m[2]) else { continue }
            // macOS compilers print /private/tmp for /tmp.
            let path = m[1].hasPrefix("/private" + prefix) ? String(m[1].dropFirst(8)) : m[1]
            guard path.hasPrefix(prefix) else { continue }
            let file = String(path.dropFirst(prefix.count))
            guard file.hasPrefix("zigvee/") else { continue }
            // Drop the documentation link that Linux Swift adds after the message.
            let message = (m[3].components(separatedBy: " [#").first ?? m[3]).trimmingCharacters(in: .whitespaces)
            if sources[file] == nil {
                sources[file] = ((try? String(contentsOfFile: m[1], encoding: .utf8)) ?? "").components(separatedBy: "\n")
            }
            let lines = sources[file] ?? []
            let text = lines.indices.contains(number - 1) ? lines[number - 1].trimmingCharacters(in: .whitespaces) : ""
            var hash: UInt64 = 0xcbf29ce484222325 // FNV-1a: Swift's own hash changes on every launch
            for byte in "\(message)|\(text)".utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
            let slug = file.replacingOccurrences(of: #"[^A-Za-z0-9]+"#, with: "_", options: .regularExpression)
            guard seen.insert("\(file):\(number):\(message)").inserted else { continue }
            found.append(BuildWarning(id: "autofix_\(slug)_\(String(hash, radix: 16))", file: file, line: number, message: message))
        }
        return found
    }

    /// The member function around a 0-based line, by this repository's 4-space member indentation.
    static func enclosingFunction(in lines: [String], at index: Int) -> ClosedRange<Int>? {
        guard lines.indices.contains(index) else { return nil }
        let pattern = #"^    (?:(?:static|private|fileprivate|internal|public|mutating|override|@\w+)\s+)*(?:func\s+\w|init[?(])"#
        var start = index
        while start >= 0, lines[start].range(of: pattern, options: .regularExpression) == nil {
            if start < index && (lines[start] == "    }" || lines[start] == "}") { return nil }
            start -= 1
        }
        guard start >= 0 else { return nil }
        if lines[start].hasSuffix("}") { return start == index ? start...start : nil }
        var end = start + 1
        while end < lines.count && lines[end] != "    }" && lines[end] != "}" { end += 1 }
        return end < lines.count && lines[end] == "    }" && end >= index ? start...end : nil
    }

    /// Longest code excerpt a replace task may carry; prompt, retry and reply must fit a 4096-token context.
    static let maxReplaceCharacters = 2600

    /// One task per function or excerpt, covering every warning inside it.
    static func warningTasks(_ warnings: [BuildWarning], repoRoot: URL, retiredIDs: Set<String>) -> [AutoLoopTask] {
        var groups: [(range: ClosedRange<Int>, file: String, lines: [String], items: [BuildWarning])] = []
        for warning in warnings {
            if let i = groups.firstIndex(where: { $0.file == warning.file && $0.range.contains(warning.line - 1) }) {
                groups[i].items.append(warning)
                continue
            }
            guard let text = try? String(contentsOf: repoRoot.appendingPathComponent(warning.file), encoding: .utf8) else { continue }
            let lines = text.components(separatedBy: "\n")
            let index = warning.line - 1
            guard lines.indices.contains(index) else { continue }
            var range = max(0, index - 14)...min(lines.count - 1, index + 14)
            if let whole = enclosingFunction(in: lines, at: index), lines[whole].joined(separator: "\n").count <= maxReplaceCharacters {
                range = whole
            }
            groups.append((range, warning.file, lines, [warning]))
        }
        return groups.compactMap { group in
            guard let first = group.items.first, !retiredIDs.contains(first.id) else { return nil }
            let original = group.lines[group.range].joined(separator: "\n")
            var recipe = ""
            if group.items.contains(where: { $0.message.contains("mutation of captured var") }) {
                recipe = """

                How to fix "mutation of captured var": the project has `LockedValue`, a thread-safe box.
                Change `var x = start` to `let x = LockedValue(start)`.
                If it has a type, change `var x: T = start` to `let x = LockedValue<T>(start)`: the start value goes in the parentheses, never the type. Then use `x.value` everywhere `x` was read or written,
                for example `x.value = data`, `x.value.status = 200` and `return x.value`. Change nothing else.
                """
            }
            let list = Set(group.items.map(\.message)).sorted().map { "- \($0)" }.joined(separator: "\n")
            return AutoLoopTask(
                id: first.id, category: "bugfix", mode: .replaceSnippet,
                title: "Fix compiler warning in \(first.file):\(first.line) (\(first.message.prefix(70)))",
                file: first.file, preserveSearch: false, requireXcode: false, skipIfContains: nil,
                original: original,
                prompt: """
                Fix these Swift compiler warnings in `\(first.file)`:
                \(list)
                \(recipe)

                Current code:
                ```swift
                \(original)
                ```

                Return the COMPLETE corrected version of exactly this code, first line to last line, in one ```swift code block.
                Keep the behavior the same. Do not add a type, extension or import around it, and do not leave anything out.
                """
            )
        }
    }

    /// Swaps `original` for `replacement`, restoring the original indentation.
    /// Every test group must pass before a change is kept.
    static let testGroups = ["LinuxCoreTests", "LocalAILoopTests", "RuntimeIntegrationTests", "DesktopFeatureTests", "ChatAssistTests"]

    /// Code with whole-line and trailing `//` comments and all spacing removed, to spot changes that do nothing.
    static func codeOnly(_ text: String) -> String {
        text.components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: #"(^|\s)//.*$"#, with: "", options: .regularExpression) }
            .joined().filter { !$0.isWhitespace }
    }

    static func applyReplaceSnippet(fileURL: URL, original: String, replacement: String) -> (ok: Bool, info: String) {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return (false, "Target file not found: \(fileURL.path)") }
        guard let range = content.range(of: original), content[range.upperBound...].range(of: original) == nil else {
            return (false, "The original code is no longer in \(fileURL.lastPathComponent) exactly once")
        }
        func indent(_ line: String) -> Int { line.prefix(while: { $0 == " " }).count }
        func body(_ text: String) -> [String] {
            text.components(separatedBy: "\n").dropFirst().filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        func braces(_ text: String) -> Int { text.filter { $0 == "{" }.count - text.filter { $0 == "}" }.count }

        var lines = replacement.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let originalLines = original.components(separatedBy: "\n")
        let shift = (body(original).map(indent).min() ?? 0) - (body(replacement).map(indent).min() ?? 0)
        for i in lines.indices {
            let text = lines[i].trimmingCharacters(in: .whitespaces)
            if text.isEmpty { lines[i] = ""; continue }
            let width = i == 0 ? indent(originalLines[0]) : max(0, indent(lines[i]) + shift)
            lines[i] = String(repeating: " ", count: width) + text
        }
        let updated = lines.joined(separator: "\n")
        if updated == original { return (false, "The code is unchanged. Make the requested change") }
        let normOrig = original.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        let normUpd = updated.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        if normUpd == normOrig {
            return (false, "Only whitespace changed. Make a real functional improvement")
        }
        if codeOnly(updated) == codeOnly(original) {
            return (false, "Only comments changed. Make a real functional improvement")
        }
        if fileURL.lastPathComponent != "AutoLoop.swift", updated.contains("AutoLoop."), !original.contains("AutoLoop.") {
            return (false, "Do not call `AutoLoop` here: it is the tool making this change, not part of this feature")
        }
        if let reason = placeholderOrNoOpReason(in: updated) {
            return (false, reason)
        }
        if let name = firstRegexMatch(#"\bfunc\s+(\w+)"#, in: originalLines[0])?[1],
           lines[0].range(of: "func \(name)\\b", options: .regularExpression) == nil {
            return (false, "The reply must start with `func \(name)` and contain only that function")
        }
        let origThrows = originalLines[0].range(of: #"\bthrows\b"#, options: .regularExpression) != nil
        let newThrows = lines[0].range(of: #"\bthrows\b"#, options: .regularExpression) != nil
        if !origThrows && newThrows {
            return (false, "Do not add `throws` to a non-throwing function signature; keep existing callers compatible")
        }
        if braces(updated) != braces(original) { return (false, "Unbalanced `{` / `}`: return the complete code, first line to last line") }
        if Double(updated.count) < Double(original.count) * 0.6 { return (false, "Code is missing from the reply: return the complete code") }
        do {
            try content.replacingCharacters(in: range, with: updated).write(to: fileURL, atomically: true, encoding: .utf8)
            return (true, "\(fileURL.lastPathComponent) (changed \(lines.count) lines)")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: Real signatures for repairs

    struct ProjectFunction: Equatable {
        let name: String
        let owner: String
        /// `Owner.name(label: Type) -> Result`, or the signature plus what it must be called on.
        let usage: String
    }

    /// Every non-private function in the app, with the type that owns it.
    static func projectFunctions(repoRoot: URL) -> [ProjectFunction] {
        let folder = repoRoot.appendingPathComponent("zigvee")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".swift") }.sorted()
        var out: [ProjectFunction] = []
        for file in files {
            guard let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8) else { continue }
            var owner = ""
            for line in memberSignatures(in: text, limit: .max, maxCharacters: .max) {
                if line.hasPrefix("// Inside ") {
                    owner = firstRegexMatch(#"(?:enum|struct|class|actor|extension)\s+([\w.]+)"#, in: line)?[1] ?? ""
                    continue
                }
                guard !owner.isEmpty, let m = firstRegexMatch(#"\bfunc\s+((\w+).*)$"#, in: line) else { continue }
                let isStatic = line.contains("static func")
                out.append(ProjectFunction(name: m[2], owner: owner, usage: isStatic ? "\(owner).\(m[1])" : "\(m[1]) — call it on a `\(owner)` value"))
            }
        }
        return out
    }

    private static func captures(_ pattern: String, in text: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : ns.substring(with: match.range(at: $0)) }
        }
    }

    /// Looks up what a failed build got wrong and returns the real calls, most useful first.
    static func repairHints(errors: String, candidate: String, functions: [ProjectFunction]) -> [String] {
        var hints: [String] = []
        func add(_ hint: String) { if hints.count < 6, !hints.contains(hint) { hints.append(hint) } }
        for m in captures(#"cannot find '(\w+)' in scope"#, in: errors) {
            for match in functions.filter({ $0.name == m[1] }).prefix(2) { add("`\(m[1])` exists. Use exactly: `\(match.usage)`") }
        }
        let created = Set(captures(#"\b([A-Z]\w+)\("#, in: candidate).map { $0[1] })
        if errors.range(of: "argument|cannot be constructed", options: .regularExpression) != nil {
            for object in testObjects where created.contains(object.type) { add("Create `\(object.type)` exactly like this: `\(object.line)`") }
        }
        for m in captures(#"extraneous argument label '(\w+):'"#, in: errors) { add("Write the value without the label `\(m[1]):`") }
        for m in captures(#"static member '(\w+)' cannot be used on instance of type '(\w+)'"#, in: errors) {
            add("Call `\(m[2]).\(m[1])(...)` on the type itself. Do not create a `\(m[2])`")
        }
        for m in captures(#"'(\w+)' cannot be constructed"#, in: errors) { add("Never create a `\(m[1])`; call its functions on the type: `\(m[1]).name(...)`") }
        let typeErrors = captures(#"(?:value of type|type) '([\w.]+)' has no member"#, in: errors)
            + captures(#"'(\w+)' cannot be constructed"#, in: errors)
        for m in typeErrors {
            let real = functions.filter { $0.owner == m[1] }.prefix(8).map { "`\($0.usage)`" }
            if !real.isEmpty { add("Real functions of `\(m[1])`: \(real.joined(separator: "; "))") }
        }
        if errors.contains("cannot conform to 'Equatable'") {
            add("Cannot call `XCTAssertEqual` on `Any`, `[String: Any]`, or tuples. Cast values first (`as? String`, `as? Int`) or compare fields separately.")
        }
        if errors.contains("is inaccessible due to 'private'") || errors.contains("is inaccessible due to 'fileprivate'") {
            add("Do not access `private` or `fileprivate` members; call only public/internal methods and properties listed in the API signatures.")
        }
        if errors.contains("initializer for conditional binding must have Optional type") {
            add("Do not wrap a non-Optional value in `if let` or `guard let`; bind it directly with `let`.")
        }
        if errors.range(of: #"argument|cannot convert value"#, options: .regularExpression) != nil {
            // The error does not name the function, so list the real form of each project function the code calls,
            // starting with those that have the parameter the compiler asked for.
            let labels = captures(#"missing argument for parameter '(\w+)'"#, in: errors).map { $0[1] }
                + captures(#"expected '(\w+):"#, in: errors).map { $0[1] }
            var matches: [ProjectFunction] = []
            for m in captures(#"(\w+)\.(\w+)\("#, in: candidate) {
                let named = functions.filter { $0.name == m[2] }
                let exact = named.filter { $0.owner == m[1] }
                if let match = (exact.isEmpty ? named : exact).first, !matches.contains(match) { matches.append(match) }
            }
            func wanted(_ f: ProjectFunction) -> Bool {
                labels.contains { f.usage.range(of: "\\b\($0)( \\w+)?:", options: .regularExpression) != nil }
            }
            for match in matches.filter(wanted) + matches.filter({ !wanted($0) }) { add("Real signature: `\(match.usage)`") }
        }
        return hints
    }

    /// Existing helpers whose names share words with a request, so new code reuses them.
    static func reusableFunctions(for text: String, functions: [ProjectFunction], limit: Int = 8) -> [String] {
        let words = Set(text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 4 })
        let scored: [(score: Int, usage: String)] = functions.compactMap { item in
            guard !item.usage.contains(" — ") else { return nil }
            let name = item.name.lowercased()
            let score = words.filter { name.contains($0) }.count
            return score > 0 ? (score, item.usage) : nil
        }
        return scored.sorted { $0.score > $1.score }.prefix(limit).map(\.usage)
    }

    // MARK: Requests, split into small steps

    struct PlanStep: Equatable {
        /// The existing function to change, or nil to add a new one.
        let function: String?
        let work: String

        var stored: String { function.map { "CHANGE \($0): \(work)" } ?? "NEW: \(work)" }

        init(function: String?, work: String) {
            self.function = function
            self.work = work
        }

        init(stored: String) {
            if let m = AutoLoop.firstRegexMatch(#"^CHANGE (\w+): ([\s\S]+)$"#, in: stored) {
                self.init(function: m[1], work: m[2])
            } else {
                self.init(function: nil, work: stored.hasPrefix("NEW: ") ? String(stored.dropFirst(5)) : stored)
            }
        }
    }

    static func isStepID(_ id: String) -> Bool { id.range(of: #"-s\d+$"#, options: .regularExpression) != nil }

    static func parentID(ofStep id: String) -> String { id.replacingOccurrences(of: #"-s\d+$"#, with: "", options: .regularExpression) }

    /// Functions short enough to be rewritten whole, by name. Overloaded names are left out because they are ambiguous.
    static func changeableFunctions(in source: String) -> [String: String] {
        let lines = source.components(separatedBy: "\n")
        var found: [String: String] = [:]
        var repeated = Set<String>()
        for (i, line) in lines.enumerated() {
            guard let name = firstRegexMatch(#"^    (?:[a-z@]\w*\s+)*func\s+(\w+)"#, in: line)?[1], let range = enclosingFunction(in: lines, at: i) else { continue }
            if found[name] != nil { repeated.insert(name) }
            found[name] = lines[range].joined(separator: "\n")
        }
        return found.filter { !repeated.contains($0.key) && $0.value.count <= maxReplaceCharacters }
    }

    static func planPrompt(title: String, description: String, file: String, source: String) -> String {
        let names = changeableFunctions(in: source).keys.sorted().joined(separator: ", ")
        return """
        Split this work on the Swift file `\(file)` into 1 to 4 very small steps for a junior programmer.
        Request: \(title)
        Details: \(description.isEmpty ? title : description)

        Existing functions that can be changed: \(names.prefix(3500))

        Each step changes ONE existing function or adds ONE new function. Prefer changing existing functions.
        If you add a new function, a later step MUST change an existing function so that it is really used.
        Answer with only these lines, one per step, and nothing else:
        CHANGE functionName: what to change
        NEW: what the new function does, with its name, parameters and result
        """
    }

    /// Reads a plan reply. Steps naming unknown functions are dropped; nil means the plan is unusable.
    static func parsePlan(_ reply: String, changeable: Set<String>) -> [PlanStep]? {
        var steps: [PlanStep] = []
        for raw in stripANSI(reply).components(separatedBy: .newlines) {
            let line = raw.replacingOccurrences(of: #"^[\s\-*\d.)`]+"#, with: "", options: .regularExpression).replacingOccurrences(of: "`", with: "")
            if let m = firstRegexMatch(#"^CHANGE\s+(?:\w+\.)?(\w+)(?:\([^)]*\))?\s*:\s*(.{4,})$"#, in: line) {
                guard changeable.contains(m[1]) else { return nil }
                steps.append(PlanStep(function: m[1], work: m[2]))
            } else if let m = firstRegexMatch(#"^NEW\s*:\s*(.{4,})$"#, in: line) {
                steps.append(PlanStep(function: nil, work: m[1]))
            }
        }
        // A new function at the end is never used by anything, so leave it out.
        if steps.contains(where: { $0.function != nil }) {
            while steps.last?.function == nil { steps.removeLast() }
        }
        return (1...4).contains(steps.count) ? steps : nil
    }

    /// Without a usable plan, change the function the request names, or add one new function.
    static func fallbackPlan(title: String, description: String, changeable: Set<String>) -> [PlanStep] {
        let text = "\(title). \(description)"
        let named = captures(#"\b(\w+)\b"#, in: text).map { $0[1] }.first { changeable.contains($0) && $0.count > 3 }
        return [PlanStep(function: named, work: description.isEmpty ? title : "\(title). \(description)")]
    }

    /// Stores the steps as `<request>-s1`, `-s2`, … A retried request keeps its steps and continues where it stopped.
    static func storePlan(_ steps: [PlanStep], requestID: String, title: String, category: String, file: String, database: ZigveeDatabase) throws {
        for (i, step) in steps.enumerated() {
            try database.upsertAutoLoopFeature(
                id: "\(requestID)-s\(i + 1)", title: "\(title) — step \(i + 1) of \(steps.count)", category: category,
                status: "requested", targetFile: file, description: step.stored, rationale: title
            )
        }
        try database.updateAutoLoopFeatureStatus(id: requestID, status: "in_progress", rationale: "Split into \(steps.count) step(s)")
    }

    static func steps(ofRequest id: String, database: ZigveeDatabase) -> [[String: Any]] {
        database.listAutoLoopFeatures(limit: 1000)
            .filter { ($0["id"] as? String).map { isStepID($0) && parentID(ofStep: $0) == id } ?? false }
            .sorted { (($0["id"] as? String) ?? "") < (($1["id"] as? String) ?? "") }
    }

    /// Updates a request after one of its steps ends. A failed step stops the steps that build on it.
    static func finishStep(id: String, committed: Bool, commitSHA: String = "", detail: String, database: ZigveeDatabase) {
        try? database.updateAutoLoopFeatureStatus(id: id, status: committed ? "committed" : "reverted", commitSHA: committed ? commitSHA : nil, rationale: String(detail.prefix(240)))
        guard isStepID(id) else { return }
        let parent = parentID(ofStep: id)
        let all = steps(ofRequest: parent, database: database)
        if committed {
            if all.allSatisfy({ ($0["status"] as? String) == "committed" }) {
                try? database.updateAutoLoopFeatureStatus(id: parent, status: "committed", commitSHA: commitSHA, rationale: "All \(all.count) step(s) committed")
            }
            return
        }
        for step in all where (step["status"] as? String) == "requested" {
            guard let other = step["id"] as? String else { continue }
            try? database.updateAutoLoopFeatureStatus(id: other, status: "reverted", rationale: "Skipped: an earlier step failed")
        }
        try? database.updateAutoLoopFeatureStatus(id: parent, status: "reverted", rationale: "A step failed: \(detail.prefix(180)). Retry continues from that step")
    }

    /// Requeues the unfinished steps of a retried request. Returns false if it was never split.
    static func resumeRequest(_ id: String, database: ZigveeDatabase) -> Bool {
        let all = steps(ofRequest: id, database: database)
        guard !all.isEmpty else { return false }
        for step in all where (step["status"] as? String) != "committed" {
            if let stepID = step["id"] as? String { try? database.updateAutoLoopFeatureStatus(id: stepID, status: "requested") }
        }
        try? database.updateAutoLoopFeatureStatus(id: id, status: "in_progress")
        return true
    }

    /// Turns a stored step into a task against the file as it is now.
    static func stepTask(id: String, title: String, category: String, file: String, step: PlanStep, repoRoot: URL) -> AutoLoopTask? {
        guard let source = try? String(contentsOf: repoRoot.appendingPathComponent(file), encoding: .utf8) else { return nil }
        let reusable = reusableFunctions(for: "\(title) \(step.work)", functions: projectFunctions(repoRoot: repoRoot))
        let reuse = reusable.isEmpty ? "" : "\nExisting helpers you may call (use exactly these forms):\n" + reusable.map { "- `\($0)`" }.joined(separator: "\n") + "\n"
        if let name = step.function {
            guard let original = changeableFunctions(in: source)[name] else { return nil }
            return AutoLoopTask(
                id: id, category: category, mode: .replaceSnippet, title: title, file: file,
                preserveSearch: false, requireXcode: false, skipIfContains: nil, original: original,
                prompt: """
                Change the Swift function `\(name)` in `\(file)`.
                What to do: \(step.work)
                \(reuse)
                Current code:
                ```swift
                \(original)
                ```

                Return the COMPLETE new version of `\(name)`, first line to last line, in one ```swift code block.
                Keep its parameters, and keep all other behavior the same. Do not add a type, extension or import around it.
                """
            )
        }
        guard let typeName = primaryTypeName(in: source, filename: file) else { return nil }
        return AutoLoopTask(
            id: id, category: category, mode: .appendExtension, title: title, file: file,
            preserveSearch: false, requireXcode: false, skipIfContains: nil, extensionTypeName: typeName,
            prompt: """
            Add one new function to `\(typeName)` in `\(file)`.
            What to do: \(step.work)
            \(reuse)
            Real members of this file:
            \(memberSignatures(in: source, limit: 30, maxCharacters: 1800).joined(separator: "\n"))

            Output ONLY one Swift `extension \(typeName) { ... }` in one ```swift code block. No imports.
            It must work on macOS, Linux and Windows. Throw `NSError(domain:code:userInfo:)` if you must throw.
            """
        )
    }

    // MARK: The loop's own ideas

    /// Files whose behavior users see. Sign-in, mail, web access and command-running code is left out on purpose:
    /// an unattended small model should not redesign those.
    static let ideaFiles = [
        "zigvee/TerminalUI.swift", "zigvee/LocalRAG.swift", "zigvee/ModelOptimizer.swift", "zigvee/MemoryStore.swift",
        "zigvee/Zigvee.swift", "zigvee/MusicModels.swift", "zigvee/CLIOptions.swift", "zigvee/ZigveeDatabase.swift",
        "zigvee/ChatMarkdown.swift", "zigvee/DesktopStudio.swift", "zigvee/DesktopModels.swift", "zigvee/DesktopMusic.swift",
        "zigvee/DesktopTrainer.swift", "zigvee/QwenChatFormatter.swift", "zigvee/AIMLEngine.swift", "zigvee/ZigveeRuntime.swift",
        "zigvee/NeuralModelBuilder.swift", "zigvee/JEPAEngine.swift", "zigvee/LlamaServer.swift"
    ]

    /// One question per round, so a small model does not give the same answer every time.
    static let ideaQuestions = [
        "Which text shown to the user is unclear, too long or missing a fact they need?",
        "Which input that a person could easily type is ignored or misunderstood?",
        "Which list is in an unhelpful order, shows the same thing twice, or includes things it should not?",
        "Which number, size, date or time is hard to read?",
        "Which result is wrong or cut off for a real input? Work one example through the code."
    ]

    struct Idea: Equatable {
        let title: String
        let function: String
        let change: String
        let why: String
    }

    /// A few whole functions to study, skipping ones already improved and any that handle secrets, deletion or processes.
    static func ideaFunctions(in source: String, used: Set<String>, rotation: Int, maxCharacters: Int = 4200) -> [(name: String, code: String)] {
        let risky = #"(?i)password|secret|api_?key|token|authoriz|delete|drop table|removeItem|Process\(\)|exit\("#
        let all = changeableFunctions(in: source)
            .filter { !used.contains($0.key) && $0.value.count >= 160 && $0.value.range(of: risky, options: .regularExpression) == nil }
            .sorted { $0.key < $1.key }
        guard !all.isEmpty else { return [] }
        var picked: [(name: String, code: String)] = []
        var size = 0
        for k in 0..<all.count {
            let item = all[(max(0, rotation) * 3 + k) % all.count]
            if size + item.value.count > maxCharacters { continue }
            picked.append((item.key, item.value))
            size += item.value.count
            if picked.count == 5 { break }
        }
        return picked
    }

    static func ideaPrompt(file: String, functions: [(name: String, code: String)], round: Int = 0) -> String {
        return """
        Zigvee is a local AI app: chat, document search, memory notes, model tools and music, on macOS, Linux and Windows.
        Study this code from `\(file)` and think of ONE small improvement that a user would notice, made by changing ONE of these functions.
        Good: something visible on screen that is missing, wrong or hard to use today.
        Bad: comments, renaming, refactoring, logging, error handling, default or fallback values, confirmation prompts, or anything needing new files or libraries.
        Never hide a failure by returning a made-up value. Do not rely on names, codes or facts that are not in the code below.
        Answer this question about the code: \(ideaQuestions[abs(round) % ideaQuestions.count])

        ```swift
        \(functions.map(\.code).joined(separator: "\n\n"))
        ```

        Answer with exactly these eight lines:
        TITLE: short name of the improvement
        FUNCTION: the one function to change (\(functions.map(\.name).joined(separator: ", ")))
        FIND: the ONE line of that function to change, copied exactly from the code above
        REPLACE: the new line of Swift that takes its place
        CHANGE: what the function does differently after this
        NOW: the exact text or value a user gets today, for one real input
        AFTER: the exact text or value they get after the change, for the same input
        WHY: what the user gains
        """
    }

    static let maxWaitingIdeas = 30

    static func ideasAwaitingApproval(database: ZigveeDatabase) -> Int {
        database.listAutoLoopFeatures(limit: 1000, status: "proposed").filter { (($0["title"] as? String) ?? "").hasPrefix("Idea: ") }.count
    }

    /// Saves an idea without queuing it. Only the user's approval turns "proposed" into "requested".
    static func proposeIdea(_ idea: Idea, id: String, file: String, database: ZigveeDatabase) throws {
        try database.upsertAutoLoopFeature(
            id: id, title: "Idea: \(idea.title)", category: "feature", status: "proposed", targetFile: file,
            description: PlanStep(function: idea.function, work: "\(idea.change) Why: \(idea.why)").stored, rationale: idea.why
        )
    }

    /// True if two titles share most of their words, so "Improve Note Migration" and "Improved Notes Migration" are one idea.
    static func sameIdea(_ a: String, _ b: String) -> Bool {
        func words(_ text: String) -> Set<String> {
            Set(text.lowercased().replacingOccurrences(of: "idea: ", with: "").split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 3 }.map { String($0.prefix(5)) })
        }
        let x = words(a), y = words(b)
        guard !x.isEmpty, !y.isEmpty else { return a.lowercased() == b.lowercased() }
        return Double(x.intersection(y).count) >= 0.6 * Double(min(x.count, y.count))
    }

    /// True if `find` is one real line of `code` and `replacement` is a different line that can take its place.
    static func isExactChange(find: String, replacement: String, code: String) -> Bool {
        let lines = code.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "`", with: "") }
        func depth(_ text: String, _ open: Character, _ close: Character) -> Int { text.filter { $0 == open }.count - text.filter { $0 == close }.count }
        return find.count >= 6 && !find.contains("func ") && lines.filter { $0 == find }.count == 1
            && !replacement.hasPrefix("//") && find.filter { !$0.isWhitespace } != replacement.filter { !$0.isWhitespace }
            && depth(find, "{", "}") == depth(replacement, "{", "}") && depth(find, "(", ")") == depth(replacement, "(", ")")
    }

    /// nil if the reply is incomplete, names an unknown function, repeats an idea, or changes nothing a user would see.
    static func parseIdea(_ reply: String, functions: [(name: String, code: String)], tried: [String]) -> Idea? {
        func field(_ name: String) -> String? {
            firstRegexMatch("(?m)^[\\s*#-]*\(name)[*]*:[*\\s]*(.+)$", in: stripANSI(reply))?[1]
                .replacingOccurrences(of: "`", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let title = field("TITLE"), let change = field("CHANGE"), let raw = field("FUNCTION"),
              let function = firstRegexMatch(#"(?:\w+\.)?(\w+)"#, in: raw)?[1], let code = functions.first(where: { $0.name == function })?.code,
              let find = field("FIND"), let replacement = field("REPLACE"), isExactChange(find: find, replacement: replacement, code: code),
              title.count >= 5, change.count >= 20,
              let now = field("NOW"), let after = field("AFTER"), after.count >= 2,
              now.lowercased().filter({ !$0.isWhitespace }) != after.lowercased().filter({ !$0.isWhitespace }) else { return nil }
        let short = String(title.prefix(80))
        if tried.contains(where: { sameIdea($0, short) }) { return nil }
        let pointless = #"(?i)\b(rename|refactor|comments?|documentation|logging|error[- ]handling|handle errors?|gracefully|non-finite|NaN|fallback|default (case|value)|custom error|confirmation|robust(ness)?|readability|clarity|consisten(t|cy))\b"#
        if "\(title) \(change)".range(of: pointless, options: .regularExpression) != nil { return nil }
        return Idea(title: short, function: function, change: "Replace the line `\(find)` with `\(replacement)`. Change nothing else. \(change.prefix(300)) Now: \(now.prefix(150)) After: \(after.prefix(150))", why: String((field("WHY") ?? "").prefix(200)))
    }
}

// MARK: - Spending less time on tests that fail

extension AutoLoop {
    /// How long a file is left alone after two failed tests in a row.
    static let testRest: TimeInterval = 24 * 3600

    /// What past runs say about generated tests. `rows` must be newest first. Reading it from the database
    /// means a restart neither repeats a test number nor forgets which files keep failing.
    static func testHistory(_ rows: [[String: Any]], now: Date = Date()) -> (nextNumber: Int, resting: Set<String>) {
        let dates = ISO8601DateFormatter()
        var highest = 0
        var results: [String: [(failed: Bool, date: Date)]] = [:]
        for row in rows {
            guard let id = row["id"] as? String, let m = firstRegexMatch(#"^autotest_(.+)_c(\d+)$"#, in: id), let number = Int(m[2]) else { continue }
            highest = max(highest, number)
            let date = (row["updatedAt"] as? String).flatMap { dates.date(from: $0) } ?? .distantPast
            results[m[1], default: []].append(((row["status"] as? String) == "reverted", date))
        }
        let resting = results.filter { _, tries in
            tries.count >= 2 && tries[0].failed && tries[1].failed && now.timeIntervalSince(tries[0].date) < testRest
        }
        return (highest + 1, Set(resting.keys))
    }

    /// How a test creates each app object without touching real data; later ones use earlier ones.
    /// `testAutoLoopSetupLinesWork` runs these same lines.
    static let testObjects: [(type: String, name: String, line: String, needs: [String])] = [
        ("ZigveeDatabase", "db", #"let db = try ZigveeDatabase(url: tmp.appendingPathComponent("test.db"))"#, []),
        ("MemoryStore", "store", #"let store = MemoryStore(directory: tmp.appendingPathComponent("memory"))"#, []),
        ("ZigveeRuntime", "runtime", #"let runtime = ZigveeRuntime(database: db, storageDir: tmp.appendingPathComponent("hot"))"#, ["ZigveeDatabase"]),
        ("DesktopApp", "app", #"let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("app"), memoryStore: store)"#, ["MemoryStore"])
    ]

    /// The setup lines for every app object mentioned in `text`; empty if there are none.
    static func testSetup(for text: String) -> String {
        var wanted = Set(testObjects.map(\.type).filter { text.range(of: "\\b\($0)\\b(?!\\.)", options: .regularExpression) != nil })
        for object in testObjects where wanted.contains(object.type) { wanted.formUnion(object.needs) }
        guard !wanted.isEmpty else { return "" }
        return (["let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)",
                 "try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)",
                 "defer { try? FileManager.default.removeItem(at: tmp) }"]
            + testObjects.filter { wanted.contains($0.type) }.map(\.line)).joined(separator: "\n")
    }

    /// The setup lines plus how to call `function`, or nil if a short test cannot check it: it returns nothing,
    /// takes no input, is asynchronous, runs a whole command, or belongs to an object we cannot create.
    static func testCall(for function: ProjectFunction) -> String? {
        let usage = function.usage
        guard let arrow = usage.range(of: #"\)( throws)? -> "#, options: .regularExpression), !usage.contains(" async"), !usage.contains("-> Int32") else { return nil }
        let parameters = String(usage[..<arrow.upperBound])
        let attempt = usage[arrow].contains("throws") ? "\nIt can throw, so write `try` before the call." : ""
        if usage.hasPrefix("\(function.owner).") {
            guard !usage.contains("\(function.name)()") else { return nil }
            let setup = testSetup(for: parameters)
            return (setup.isEmpty ? "" : "Start with exactly these lines:\n```swift\n\(setup)\n```\n")
                + "Call it on the type, exactly like this: `\(usage)`\nNever create a `\(function.owner)`." + attempt
        }
        guard let object = testObjects.first(where: { $0.type == function.owner }) else { return nil }
        let signature = usage.components(separatedBy: " — ")[0]
        return "Start with exactly these lines:\n```swift\n\(testSetup(for: parameters + " " + object.type))\n```\nCall it exactly like this: `\(object.name).\(signature)`" + attempt
    }

    /// Tests of code nobody changed almost always failed with small models, so only finished changes get tests.
    static let writesGeneralTests = false

    /// A test for something this loop built that no test mentions yet. The approved text says what to expect,
    /// so the model does not have to guess. Each change gets one such task. `rows` must be newest first.
    static func discoverBuiltTestTask(repoRoot: URL, rows: [[String: Any]]) -> AutoLoopTask? {
        let folder = repoRoot.appendingPathComponent("Tests/ZigveeLinuxTests")
        let tests = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".swift") }
            .compactMap { try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) }.joined(separator: "\n")
        let ids = Set(rows.compactMap { $0["id"] as? String })
        let callable = projectFunctions(repoRoot: repoRoot)
        for row in rows where (row["status"] as? String) == "committed" {
            guard let id = row["id"] as? String, id.hasPrefix("idea_"), !isStepID(id), !ids.contains("autotest_built_\(id.dropFirst(5))"),
                  let file = row["targetFile"] as? String, file.hasPrefix("zigvee/"), file != "zigvee/AutoLoop.swift",
                  let source = try? String(contentsOf: repoRoot.appendingPathComponent(file), encoding: .utf8) else { continue }
            let step = PlanStep(stored: (row["description"] as? String) ?? "")
            // Private functions are not in `callable`, and a test cannot reach them.
            // Without an example of the result there is nothing certain to check.
            guard step.work.contains("After: "), let name = step.function, !tests.contains("\(name)("), let code = changeableFunctions(in: source)[name],
                  let function = callable.first(where: { $0.name == name && source.contains($0.owner) }),
                  let call = testCall(for: function) else { continue }
            let words = id.dropFirst(5).split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
            let fnName = "testLocalAI_Built_\(words)"
            return AutoLoopTask(
                id: "autotest_built_\(id.dropFirst(5))", category: "test", mode: .appendTest,
                title: "Test for \((row["title"] as? String) ?? name)",
                file: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift", preserveSearch: false, requireXcode: false,
                skipIfContains: "func \(fnName)(",
                prompt: """
                Write ONE Swift XCTest method named `func \(fnName)() throws` for `LocalAILoopTests` that proves this change works:
                \(step.work)

                \(call)
                Its code today:
                ```swift
                \(code)
                ```
                Rules:
                - Test the exact example from the change, one more normal input, and one input that must behave as before.
                - Work out every expected value from the change and the code. Never guess.
                - `_` before a parameter means: write the value without a label.
                - Compare the parts of a tuple one by one, for example `result.0`.
                - Use only the function above, the setup lines and Foundation. Unwrap optionals with `try XCTUnwrap(...)`.
                - For files, make a new folder in `FileManager.default.temporaryDirectory` with a UUID name and remove it with `defer`.
                - Keep it under 30 lines.

                Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.
                """
            )
        }
        return nil
    }

    /// Private functions and properties of each type in a source file.
    static func privateMembers(in source: String) -> [String: Set<String>] {
        let typePattern = #"^ *(?:(?:public|internal|final|private|fileprivate|indirect|@\w+)\s+)*(?:enum|struct|class|actor|extension)\s+([A-Z]\w*)"#
        let memberPattern = #"^ *(?:(?:@\w+|public|internal|static|class|mutating|nonisolated|override|lazy|weak|final|private|fileprivate|private\(set\))\s+)*(?:func|var|let)\s+(\w+)"#
        var stack: [(indent: Int, name: String)] = []
        var hidden: [String: Set<String>] = [:]
        var open: [String: Set<String>] = [:]
        for line in source.components(separatedBy: .newlines) where !line.allSatisfy(\.isWhitespace) {
            let indent = line.prefix(while: { $0 == " " }).count
            while let top = stack.last, indent <= top.indent { stack.removeLast() }
            if let m = firstRegexMatch(typePattern, in: line) {
                if !line.hasSuffix("}") { stack.append((indent, m[1])) }
                continue
            }
            guard let owner = stack.last, indent == owner.indent + 4, let m = firstRegexMatch(memberPattern, in: line) else { continue }
            let head = line.components(separatedBy: m[1])[0]
            if head.range(of: #"\b(file)?private\s"#, options: .regularExpression) != nil {
                hidden[owner.name, default: []].insert(m[1])
            } else {
                open[owner.name, default: []].insert(m[1])
            }
        }
        for (type, names) in open { hidden[type]?.subtract(names) }
        return hidden
    }

    /// Private members a generated test touches, such as `server.listenFD`, found before a build is spent on it.
    /// Only values whose type is plain from the test itself are checked, so good code is not refused.
    static func privateUses(in code: String, repoRoot: URL) -> [String] {
        let text = code.replacingOccurrences(of: #"(?m)(^|\s)//.*$"#, with: "", options: .regularExpression)
        var types: [String: String] = [:]
        for pattern in [#"\b(?:let|var)\s+(\w+)\s*=\s*(?:try[?!]?\s+)?([A-Z]\w*)\("#, #"\b(?:let|var)\s+(\w+)\s*:\s*([A-Z]\w*)"#] {
            for m in captures(pattern, in: text) { types[m[1]] = m[2] }
        }
        let folder = repoRoot.appendingPathComponent("zigvee")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".swift") }
        var hidden: [String: Set<String>] = [:]
        for file in files {
            guard let source = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8), source.contains("private ") else { continue }
            for (type, names) in privateMembers(in: source) { hidden[type, default: []].formUnion(names) }
        }
        var found: [String] = []
        for m in captures(#"\b(\w+)\.(\w+)\b"#, in: text) {
            let use = "`\(m[1]).\(m[2])`"
            if hidden[types[m[1]] ?? m[1]]?.contains(m[2]) == true, !found.contains(use) { found.append(use) }
        }
        return found
    }
}

// MARK: - Self-check: debugging the loop itself

extension AutoLoop {
    /// A kind of failure that keeps coming back.
    struct SelfFinding: Equatable {
        let kind: String
        let label: String
        let count: Int
        let newestID: Int
        let example: String
        let functions: [String]
    }

    /// Failure kinds, first match wins, and the loop's own functions that could prevent each one. The checks that keep
    /// bad code out (`parseIdea`, `ideaFunctions`, `privateUses`, `applyReplaceSnippet`…) are left out on purpose:
    /// loosening a check is the easiest way to stop failing it.
    static let selfCheckKinds: [(kind: String, pattern: String, label: String, functions: [String])] = [
        ("recheck", #"^recheck\b"#, "A test only fails sometimes", []),
        ("generate", #"^generate\b"#, "The AI does not answer", []),
        ("parse", #"^parse\b|No complete .*code block"#, "It cannot read the AI's answer", ["extractSwiftBlock", "extractSearchReplace"]),
        ("unchanged", #"^apply\b.*(unchanged|Only whitespace|Only comments)"#, "The AI returns the same code", ["planPrompt", "fallbackPlan"]),
        ("private", #"is inaccessible due to|private code it cannot reach"#, "It uses private code", ["deriveLessonFromError"]),
        ("names", #"cannot find '|has no member"#, "It uses names that do not exist", ["deriveLessonFromError", "reusableFunctions"]),
        ("types", #"argument|cannot convert value|contextual type|cannot conform to"#, "It calls functions the wrong way", ["deriveLessonFromError"]),
        ("guess", #"XCTAssert|: failed - |threw error"#, "Its tests guess the wrong answer", ["functionExcerpts"])
    ]

    /// Kinds seen in at least three different tasks since they were last checked, most common first. `errors` must be newest first.
    static func selfFindings(_ errors: [[String: Any]], checked: [String: Int]) -> [SelfFinding] {
        var tasks: [String: Set<String>] = [:]
        var newest: [String: (id: Int, text: String)] = [:]
        for row in errors {
            let summary = stripANSI((row["errorSummary"] as? String) ?? "")
            // The first real error says most; the rest usually follow from it.
            let line = summary.components(separatedBy: "\n").first { $0.contains("error:") } ?? summary
            let text = "\((row["stage"] as? String) ?? "") \(line)"
            guard let id = (row["id"] as? NSNumber)?.intValue, let task = row["taskID"] as? String,
                  let kind = selfCheckKinds.first(where: { text.range(of: $0.pattern, options: .regularExpression) != nil })?.kind,
                  id > (checked[kind] ?? 0) else { continue }
            tasks[kind, default: []].insert(task)
            if newest[kind] == nil { newest[kind] = (id, String(line.prefix(400))) }
        }
        return selfCheckKinds.compactMap { entry -> SelfFinding? in
            guard let count = tasks[entry.kind]?.count, count >= 3, let last = newest[entry.kind] else { return nil }
            return SelfFinding(kind: entry.kind, label: entry.label, count: count, newestID: last.id, example: last.text, functions: entry.functions)
        }.sorted { $0.count > $1.count }
    }

    static func selfCheckPrompt(_ finding: SelfFinding, functions: [(name: String, code: String)]) -> String {
        """
        You are debugging AutoLoop, a Swift program that asks an AI to write code, tests it, and keeps it only if the tests pass.
        Problem: \(finding.label). It happened in \(finding.count) recent tasks. Newest example:
        \(finding.example)

        These are the parts of AutoLoop that could prevent it:
        ```swift
        \(functions.map(\.code).joined(separator: "\n\n"))
        ```
        Find ONE small change to ONE of these functions that makes this problem happen less often. Do not hide the problem and do not remove a check.

        Answer with exactly these eight lines:
        TITLE: short name of the fix
        FUNCTION: the one function to change (\(functions.map(\.name).joined(separator: ", ")))
        FIND: the ONE line of that function to change, copied exactly from the code above
        REPLACE: the new line of Swift that takes its place
        CHANGE: what the function does differently after this
        NOW: what it returns today for the example above
        AFTER: what it returns after the change, for the same example
        WHY: why the problem will happen less often
        """
    }
}

// MARK: - Status for the AutoLoop window

extension AutoLoop {
    struct LoopStatus: Equatable, Sendable {
        var isActive = false
        var isPaused = false
        var task = ""
        var waiting = 0
        var queued = 0

        var summary: String { isPaused ? "Paused" : (isActive ? "Running" : "Not running") }
    }

    /// A loop that was killed leaves "running" behind, so an old state counts as stopped. One AI reply can take up to
    /// `remoteReplyTimeoutSeconds` without an update.
    static func loopStatus(database: ZigveeDatabase, now: Date = Date()) -> LoopStatus {
        var status = LoopStatus()
        let paused = (database.getKV(namespace: "autoloop", key: "paused") ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\" \n")).lowercased()
        status.isPaused = paused == "true" || paused == "1"
        if let text = database.getKV(namespace: "autoloop", key: "live_state"),
           let state = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
           (state["running"] as? Bool) == true,
           let updated = (state["updatedAt"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }),
           now.timeIntervalSince(updated) < Double(remoteReplyTimeoutSeconds) + 60 {
            status.isActive = true
            status.task = (state["taskTitle"] as? String) ?? ""
        }
        let counts = database.autoLoopFeatureStatusCounts()
        status.waiting = counts["proposed"] ?? 0
        status.queued = (counts["requested"] ?? 0) + (counts["in_progress"] ?? 0)
        return status
    }
}
