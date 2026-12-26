#!/usr/bin/env python3
"""
Zigvee Local AI Self-Improvement & Regression Testing Loop
==========================================================
Runs 100% locally using Zigvee CLI + a local GGUF coding model (e.g., Qwen2.5-Coder-7B on Metal)
with ZERO paid API tokens. Every candidate improvement (real features, warning cleanups, docs,
and regression tests) is compiled, regression-tested, hygiene-checked, and either committed on
an isolated branch or automatically reverted.

Usage:
    python3 tools/local_ai_loop.py --hours 3
    python3 tools/local_ai_loop.py --max-iterations 25 --branch autoloop/local-ai-improvements
"""

import argparse
import datetime
import re
import subprocess
import sys
import time
from pathlib import Path

# ANSI colors for clear live terminal watching
BOLD = "\033[1m"
DIM = "\033[2m"
CYAN = "\033[36m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
RED = "\033[31m"
MAGENTA = "\033[35m"
RESET = "\033[0m"

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_MODEL = Path.home() / "Downloads/source/llm_modles/Qwen2.5-Coder-7B-Instruct-Q3_K_M.gguf"
DEFAULT_ZIGVEE_BIN = REPO_ROOT / ".build/debug/zigvee"
TESTS_FILE = REPO_ROOT / "Tests/ZigveeLinuxTests/LocalAILoopTests.swift"
INSERT_MARKER = "    // AUTOLOOP_INSERT_TESTS_HERE"

FORBIDDEN_PATTERNS = [
    re.compile(r"SupperAi1!", re.I),
    re.compile(r"0207m0JX", re.I),
    re.compile(r"91oR7Rn", re.I),
    re.compile(r"inframan", re.I),
    re.compile(r"sk-[A-Za-z0-9]{20,}"),
    re.compile(r"AIza[0-9A-Za-z\-_]{30,}"),
]

# Feature & Polish Task Pack FIRST, followed by Regression Test Hardening!
TASKS = [
    # =========================================================================
    # PART 1: FEATURE & POLISH TASK PACK (Real user-facing improvements)
    # =========================================================================
    {
        "id": "feat_cli_help_optimizer_rag",
        "mode": "search_replace",
        "file": "zigvee/CLIOptions.swift",
        "skip_if_contains": "--inspect-model <path>",
        "title": "Feature/Docs: Document Optimizer & FTS5 RAG flags in `zigvee --help`",
        "prompt": """Update `CLIOptions.usageText()` in `zigvee/CLIOptions.swift` so `zigvee --help` documents the new Model Optimizer and SQLite FTS5 Local RAG flags.

Exact existing lines in `zigvee/CLIOptions.swift`:
          --gui-no-open             Start the desktop app server without opening a window
          -v, --verbose             Show raw llama-server logs

Insert lines right between `--gui-no-open` and `-v, --verbose` documenting:
  --inspect-model <path>    Inspect GGUF header, RAM fit, and auto-tuned settings
  --optimize-model <path>   Quantize/prune a GGUF model (use with --quantize / --prune / -o)
  --quantize <fmt>          Target format for --optimize-model (f16, q8_0, q5_k_m, q4_k_m, q3_k_m)
  --prune <0.0-0.5>         Magnitude weight pruning ratio for --optimize-model (default: 0.0)
  --benchmark-model <path>  Benchmark local GGUF tok/s & TTFT and save to zigvee.db
  --benchmark-history       List saved model benchmarks from zigvee.db
  --rag-index <path>        Index folder/file + memory + chats into zigvee.db FTS5 RAG
  --rag-search <query>      Run BM25 full-text RAG search across zigvee.db

Output ONLY this exact format (preserve leading spaces exactly):
<<<SEARCH
          --gui-no-open             Start the desktop app server without opening a window
          -v, --verbose             Show raw llama-server logs
===REPLACE
<updated lines>
>>>END""",
    },
    {
        "id": "feat_fix_swift6_warning_optimizer",
        "mode": "search_replace",
        "file": "zigvee/ModelOptimizer.swift",
        "skip_if_contains": "final class BenchmarkMetricsBox",
        "title": "Polish: Eliminate Swift 6 Sendable capture warnings in ModelOptimizer.swift",
        "prompt": """Eliminate the Swift 6 `SendableClosureCaptures` compiler warnings in `ModelBenchmarker.runLocalBenchmark` (`zigvee/ModelOptimizer.swift`) by replacing the captured `var firstTokenDate` / `var generatedChars` locals with a thread-safe `final class BenchmarkMetricsBox: @unchecked Sendable`.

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

Define a local `final class BenchmarkMetricsBox: @unchecked Sendable` with an `NSLock`, `record(_ count: Int)`, and `snapshot() -> (firstTokenDate: Date?, generatedChars: Int)` so the `@Sendable` closure only captures `let box = BenchmarkMetricsBox()` (zero warnings!).

Output ONLY this exact format:
<<<SEARCH
<exact existing lines>
===REPLACE
<clean Swift replacement>
>>>END""",
    },
    {
        "id": "feat_fix_swift6_warning_tools",
        "mode": "search_replace",
        "file": "zigvee/Tools.swift",
        "skip_if_contains": "final class PipeDataBox",
        "title": "Polish: Eliminate Swift 6 Sendable capture warnings in Tools.swift runCommand",
        "prompt": """Eliminate the Swift 6 `SendableClosureCaptures` compiler warnings in `LocalTools.runCommand` (`zigvee/Tools.swift`) where `var outData` and `var errData` are mutated inside `DispatchQueue.global().async`.

Exact existing lines in `zigvee/Tools.swift`:
        let drained = DispatchGroup()
        var outData = Data()
        var errData = Data()
        DispatchQueue.global().async(group: drained) { outData = outPipe.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: drained) { errData = errPipe.fileHandleForReading.readDataToEndOfFile() }

        let deadline = Date().addingTimeInterval(120)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            return (jsonString(["error": "Command timed out after 120 seconds"]), "timed out (120s)")
        }
        process.waitUntilExit()
        // A background grandchild can keep the pipe open after the command itself has exited: don't wait for it forever.
        guard drained.wait(timeout: .now() + 10) == .success else {
            return (jsonString(["exit_code": Int(process.terminationStatus), "stdout": "", "stderr": "Output not captured: a background process is still holding it open."]),
                    "exit \\(process.terminationStatus)")
        }

Wrap `outData` and `errData` inside a local `final class PipeDataBox: @unchecked Sendable` (with `var out = Data()` and `var err = Data()`), mutate `box.out` / `box.err` in the closures, and after `drained.wait(...)` bind `let outData = box.out` and `let errData = box.err` so downstream code is untouched.

Output ONLY this exact format:
<<<SEARCH
<exact existing lines>
===REPLACE
<clean Swift replacement>
>>>END""",
    },
    {
        "id": "feat_db_table_counts",
        "mode": "search_replace",
        "file": "zigvee/ZigveeDatabase.swift",
        "skip_if_contains": "func tableCounts()",
        "title": "Feature: Add `ZigveeDatabase.tableCounts()` & DB size diagnostics",
        "prompt": """Add a `func tableCounts() -> [String: Int]` method at the bottom of `ZigveeDatabase` in `zigvee/ZigveeDatabase.swift` that returns row counts for all unified tables:
`["kv_store", "api_keys", "mcp_servers", "memory_notes", "folders", "conversations", "media_items", "singer_profiles", "token_usage", "tool_log", "mcp_tasks", "model_benchmarks", "rag_documents", "rag_chunks"]`.
Use `lock.lock(); defer { lock.unlock() }`, guard `let handle = db`, and run `SELECT count(*) FROM <table>` with `sqlite3_prepare_v2` / `sqlite3_step` / `sqlite3_column_int64` / `sqlite3_finalize`.

Exact existing ending lines of `zigvee/ZigveeDatabase.swift`:
            out.append([
                "docId": colString(stmt, 0),
                "sourceType": colString(stmt, 1),
                "sourceId": colString(stmt, 2),
                "title": colString(stmt, 3),
                "path": colString(stmt, 4),
                "snippet": String(content.prefix(240)),
                "content": content,
                "score": 1.0,
                "engine": "like"
            ])
        }
        return out
    }
}

Output ONLY this exact format:
<<<SEARCH
<exact existing lines>
===REPLACE
<existing lines plus `func tableCounts() -> [String: Int]` before final closing brace>
>>>END""",
    },
    {
        "id": "feat_cli_db_stats_and_json_flags",
        "mode": "search_replace",
        "file": "zigvee/CLIOptions.swift",
        "skip_if_contains": "var showDBStats",
        "title": "Feature: Add `--db-stats` and `--json` flags to CLIOptions",
        "prompt": """Add two new CLI options to `CLIOptions` in `zigvee/CLIOptions.swift`:
1. `var showDBStats: Bool = false` (parsed from `--db-stats`)
2. `var jsonOutput: Bool = false` (parsed from `--json`)

First let's add the properties AND switch cases in one exact SEARCH/REPLACE block? No, they are separate in `CLIOptions.swift`, so add `showDBStats` and `jsonOutput` to the struct properties and parsing:
Wait — only do the struct properties + parsing if they are close; here are the exact lines around `ragSearchQuery` in `parse(_:)`:
Actually add BOTH properties right after `var ragSearchQuery: String? = nil`? Let's do just the properties first? No — Swift won't fail if a property is unused, so let's add BOTH cleanly by doing properties in this task? Wait: better yet, look at how close they aren't (~200 lines apart). Let's add `var showDBStats: Bool = false` and `var jsonOutput: Bool = false` in THIS task, and wire parsing + handlers in the next tasks!

Exact existing lines in `zigvee/CLIOptions.swift`:
    var ragIndexPath: URL? = nil
    var ragSearchQuery: String? = nil

Output ONLY this exact format:
<<<SEARCH
    var ragIndexPath: URL? = nil
    var ragSearchQuery: String? = nil
===REPLACE
    var ragIndexPath: URL? = nil
    var ragSearchQuery: String? = nil
    var showDBStats: Bool = false
    var jsonOutput: Bool = false
>>>END""",
    },
    {
        "id": "feat_cli_db_stats_parse",
        "mode": "search_replace",
        "file": "zigvee/CLIOptions.swift",
        "skip_if_contains": "case \"--db-stats\":",
        "title": "Feature: Parse `--db-stats` and `--json` flags in CLIOptions.parse",
        "prompt": """Wire `--db-stats` and `--json` parsing inside `CLIOptions.parse` in `zigvee/CLIOptions.swift`.

Exact existing lines in `zigvee/CLIOptions.swift`:
            case "--rag-index":
                opts.ragIndexPath = expandPath(try requireValue(arg))
            case "--rag-search":
                opts.ragSearchQuery = try requireValue(arg)
            case "--":

Add `case "--db-stats": opts.showDBStats = true` and `case "--json": opts.jsonOutput = true` right before `case "--":`.

Output ONLY this exact format:
<<<SEARCH
            case "--rag-index":
                opts.ragIndexPath = expandPath(try requireValue(arg))
            case "--rag-search":
                opts.ragSearchQuery = try requireValue(arg)
            case "--":
===REPLACE
<updated lines>
>>>END""",
    },
    {
        "id": "feat_cli_db_stats_handler",
        "mode": "search_replace",
        "file": "zigvee/Zigvee.swift",
        "skip_if_contains": "if options.showDBStats",
        "title": "Feature: Implement `zigvee --db-stats` & `--json` output for RAG search",
        "prompt": """Implement `options.showDBStats` (prints `zigvee.db` path, size in KB, FTS5 status, and row counts per table using `db.tableCounts()` and `db.ragStats()`; supports `--json`!) and `--json` output for `--rag-search` inside `zigvee/Zigvee.swift`.

Exact existing lines in `zigvee/Zigvee.swift`:
        if let ragQuery = options.ragSearchQuery {
            do {
                let db = try ZigveeDatabase.shared()
                let hits = LocalRAG.search(query: ragQuery, database: db, limit: 10)
                if hits.isEmpty {
                    TerminalIO.writeOut("No matches found in zigvee.db for \"\\(ragQuery)\".\\n")
                    return
                }
                for (i, h) in hits.enumerated() {
                    TerminalIO.writeOut("[\\(i + 1)] (\\(h.sourceType)) \\(h.title) — \\(h.path)\\n    \\(h.snippet.replacingOccurrences(of: "\\n", with: " "))\\n")
                }
            } catch {
                TerminalIO.writeErr("RAG search failed: \\(error.localizedDescription)\\n")
                exitProcess(1)
            }
            return
        }

Add `if options.showDBStats { ... return }` right before `if let ragQuery = options.ragSearchQuery`, and inside `if let ragQuery` if `options.jsonOutput` is true, serialize `["query": ragQuery, "count": hits.count, "hits": hits.map { $0.toJSON() }]` via `JSONSerialization` and print it.

Output ONLY this exact format:
<<<SEARCH
<exact existing lines>
===REPLACE
<updated Swift code>
>>>END""",
    },
    {
        "id": "feat_rag_citation_formatter",
        "mode": "search_replace",
        "file": "zigvee/LocalRAG.swift",
        "skip_if_contains": "static func formatCitationSummary",
        "title": "Feature: Add `LocalRAG.formatCitationSummary(_:)` helper for cited answers",
        "prompt": """Add a `static func formatCitationSummary(_ hits: [RAGSearchHit]) -> String` method to `enum LocalRAG` in `zigvee/LocalRAG.swift` that returns `""` if `hits` is empty, or a clean numbered Markdown references list (`Sources:\n- [1] (<sourceType>) <title> — <path>`).

Exact existing ending lines of `zigvee/LocalRAG.swift`:
            lines.append(block)
            used += block.count
        }
        return lines.joined(separator: "\\n\\n")
    }
}

Output ONLY this exact format:
<<<SEARCH
<exact existing lines>
===REPLACE
<existing lines plus `static func formatCitationSummary(_ hits: [RAGSearchHit]) -> String` before final closing brace>
>>>END""",
    },
    {
        "id": "feat_music_studio_presets",
        "mode": "search_replace",
        "file": "ZigveeGUI/MusicStudio.swift",
        "require_xcode": True,
        "skip_if_contains": "id: \"cyberpunk-rock\"",
        "title": "Feature (macOS Music Studio): Add Cyberpunk Rock, Acoustic Folk & Ambient Space presets",
        "prompt": """Add 3 new `MusicGenrePreset` entries (`id: "cyberpunk-rock"`, `id: "indie-folk"`, `id: "ambient-space"`) to `MusicStudioViewModel.presets` in `ZigveeGUI/MusicStudio.swift`.

Exact existing tail of `presets` in `ZigveeGUI/MusicStudio.swift`:
        MusicGenrePreset(
            id: "lofi",
            name: "Chill Lo-Fi Beats",
            caption: "Warm lo-fi hip-hop instrumental, dusty Rhodes electric piano chords, mellow jazz guitar, gentle vinyl crackle, relaxed boom-bap groove, cozy late-night coding vibe",
            bpm: 82,
            keyScale: "F Major",
            timeSignature: "4/4",
            vocalGender: "auto",
            sampleLyrics: ""
        )
    ]

Keep the `lofi` preset unchanged and append 3 well-crafted presets (`Cyberpunk Rock`, `Acoustic Indie Folk`, `Ambient Space Focus`) with valid `bpm`, `keyScale`, `timeSignature: "4/4"`, `vocalGender: "auto"`, and `sampleLyrics: ""`.

Output ONLY this exact format:
<<<SEARCH
<exact existing lines>
===REPLACE
<updated lines>
>>>END""",
    },

    # =========================================================================
    # PART 2: REGRESSION TEST HARDENING PACK
    # =========================================================================
    {
        "id": "test_quant_nan_inf_zeros",
        "mode": "append_test",
        "title": "Regression test: GGMLQuantMath NaN, Inf, zero & negative edge cases",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_QuantMathEdgeCases() throws` for `LocalAILoopTests` (`@testable import zigvee` is already imported).
IMPORTANT SWIFT RULES:
- Always explicitly annotate Float arrays: `let xs: [Float] = [...]` (otherwise Swift infers `[Double]`).
- `XCTAssertEqual(_:_:accuracy:)` only works on single `Float` values, NOT arrays — loop `for (a, b) in zip(xs, ys) { XCTAssertEqual(a, b, accuracy: 0.01) }`.

Exact APIs:
- `GGMLQuantMath.quantizeF16(_ input: [Float]) -> Data`
- `GGMLQuantMath.dequantizeF16(_ data: Data, count: Int) -> [Float]`
- `GGMLQuantMath.quantizeQ8_0(_ input: [Float]) -> Data` (34 bytes per 32-float block)
- `GGMLQuantMath.dequantizeQ8_0(_ data: Data, count: Int) -> [Float]`
- `GGMLQuantMath.pruneMagnitude(_ weights: inout [Float], ratio: Float) -> (zeroed: Int, threshold: Float)`

Test:
1) `quantizeQ8_0([Float](repeating: 0, count: 32))` has `count == 34` and dequantizes to all `0.0`.
2) `quantizeQ8_0` with `[Float.nan, Float.infinity, -Float.infinity, 1.0]` produces finite dequantized floats (`allSatisfy { $0.isFinite }`).
3) `quantizeF16` + `dequantizeF16` round-trip `let nums: [Float] = [-1.5, -0.25, 0.0, 2.5]` element-by-element within `0.01`.
4) `pruneMagnitude` with `ratio: 0.0` returns `zeroed == 0`, and with `ratio: 0.25` on 8 distinct non-zero `[Float]` values zeroes at least 2 weights.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_rag_chunking_unicode",
        "mode": "append_test",
        "title": "Regression test: LocalRAG chunkText & sanitizeFTS5Query edge cases",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_RAGChunkAndSanitizeEdgeCases() throws` for `LocalAILoopTests`.
Exact APIs:
- `LocalRAG.chunkText(_ text: String, maxChars: Int = 900, overlap: Int = 140) -> [String]`
- `LocalRAG.extractTerms(_ raw: String) -> [String]`
- `LocalRAG.sanitizeFTS5Query(_ raw: String) -> String` (returns quoted prefix tokens joined by ` OR `, e.g. `"foo"* OR "bar"*`, stripping stop words like `"and"` and punctuation)

Test:
1) `LocalRAG.chunkText("   \\n\\n  ")` is empty.
2) Long multi-paragraph text `Array(repeating: "Swift SQLite FTS5 local RAG paragraph.", count: 80).joined(separator: "\\n\\n")` splits into `>= 3` chunks, each non-empty and `<= 900` chars.
3) `let q = LocalRAG.sanitizeFTS5Query("DROP TABLE; (foo*) AND \\"bar\\" -- baz!")` is non-empty, contains `"foo"`, contains `"bar"`, contains `"baz"`, and does NOT contain `";"` or `"("`.
4) `LocalRAG.sanitizeFTS5Query("!!! ??? ...")` is empty.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_cli_optimizer_rag_flags",
        "mode": "append_test",
        "title": "Regression test: CLIOptions parsing for optimizer & RAG flags",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_CLIOptimizerAndRAGFlags() throws` for `LocalAILoopTests`.
Exact APIs:
- `try CLIOptions.parse(_ args: [String]) -> CLIOptions`
Properties: `inspectModelPath: URL?`, `optimizeModelPath: URL?`, `quantizeFormat: String`, `pruneRatio: Float`, `showBenchmarkHistory: Bool`, `ragSearchQuery: String?`.

Test:
1) `CLIOptions.parse(["zigvee", "--inspect-model", "/tmp/a.gguf"]).inspectModelPath?.path == "/tmp/a.gguf"`
2) `let opt = try CLIOptions.parse(["zigvee", "--optimize-model", "/tmp/a.gguf", "--quantize", "F16", "--prune", "0.25"])` has `opt.quantizeFormat == "f16"` and `XCTAssertEqual(opt.pruneRatio, Float(0.25), accuracy: 0.0001)`
3) `XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "--prune", "0.9"]))`
4) `let rag = try CLIOptions.parse(["zigvee", "--rag-search", "sqlite wal", "--benchmark-history"])` has `rag.ragSearchQuery == "sqlite wal"` and `rag.showBenchmarkHistory == true`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_db_concurrency_and_crud",
        "mode": "append_test",
        "title": "Regression test: ZigveeDatabase CRUD, update, delete & search isolation",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_ZigveeDatabaseUpdateDeleteSearch() throws` for `LocalAILoopTests`.
Exact APIs on `ZigveeDatabase`:
- `let db = try ZigveeDatabase(url: dbURL)`
- `try db.setKV(namespace: String, key: String, json: String)`
- `db.getKV(namespace: String, key: String) -> String?`
- `try db.deleteKV(namespace: String, key: String)`
- `try db.upsertAPIKey(provider: String, apiKey: String, selectedModel: String = "")`
- `try db.deleteAPIKey(provider: String)`
- `db.getAPIKey(provider: String) -> (apiKey: String, selectedModel: String)?`
- `try db.upsertConversation(id: String, title: String, payloadJSON: String)`
- `db.searchConversations(query: String, limit: Int = 50) -> [String]`
- `try db.deleteConversation(id: String)`
- `db.close()`

Create a temp folder in `FileManager.default.temporaryDirectory` with `defer { try? FileManager.default.removeItem(at: tmp) }`, test KV set/get/delete, API key upsert/get/delete, and conversation upsert/search/delete.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_memory_store_topics_forget",
        "mode": "append_test",
        "title": "Regression test: MemoryStore topics, forget, delete & traversal rejection",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_MemoryStoreTopicsAndSecurity() throws` for `LocalAILoopTests`.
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
3) Appending 2 entries to `"Swift Notes"` creates `"swift-notes.md"`, `forget` removes 1 line while preserving `# Swift Notes`, and `deleteFile` removes it from `listFiles()`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_qwen_formatter_tool_parsing",
        "mode": "append_test",
        "title": "Regression test: QwenChatFormatter tool calls & truncated tag safety",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_QwenFormatterEdgeCases() throws` for `LocalAILoopTests`.
Exact API:
- `QwenChatFormatter.extractToolCalls(from raw: String) -> (visibleText: String, toolCalls: [ToolCallItem])`
Where `ToolCallItem` has `.name: String` and `.arguments: [String: Any]`.

Test:
1) Plain text `"Hello Zigvee!"` returns `visibleText == "Hello Zigvee!"` and `toolCalls.isEmpty`.
2) Truncated `"<tool_call><function=read_file>"` returns `toolCalls.isEmpty` and `!visibleText.contains("<tool_call>")`.
3) Valid `"<tool_call>\\n<function=list_dir>\\n<parameter=path>.</parameter>\\n</function>\\n</tool_call>"` extracts 1 tool call with `name == "list_dir"` and `arguments["path"] as? String == "."`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_desktop_tags_and_ids",
        "mode": "append_test",
        "title": "Regression test: DesktopApp ID validation, tags & MCP URL sanitization",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_DesktopValidationAndTags() throws` for `LocalAILoopTests`.
Exact APIs on `DesktopApp`:
- `DesktopApp.isValidConversationID(_ id: String) -> Bool`
- `DesktopApp.normalizeTags(_ raw: [String]) -> [String]`
- `DesktopApp.mcpEndpoints(from raw: String) -> (mcpURL: URL, baseURL: URL)?`

Test:
1) `isValidConversationID` rejects `""`, `"../evil"`, `"has space"`, and `String(repeating: "a", count: 65)`, while accepting `"chat-123-ABC"`.
2) `normalizeTags([" #Swift ", "swift", "Zigvee#"])` returns `["Swift", "Zigvee"]`.
3) `mcpEndpoints(from: "http://127.0.0.1:8090/")?.mcpURL.absoluteString == "http://127.0.0.1:8090/mcp"`, and `mcpEndpoints(from: "ftp://evil")` is `nil`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_mcp_task_tracker_restart",
        "mode": "append_test",
        "title": "Regression test: MCPTaskTracker SQLite persistence & crash recovery",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_MCPTaskTrackerPersistenceAndRecovery() throws` for `LocalAILoopTests`.
Exact APIs on `MCPTaskTracker`:
- `let tracker = MCPTaskTracker(database: db)`
- `tracker.enqueue(kind: String, label: String, prompt: String) -> String`
- `tracker.markRunning(id: String, stage: String)`
- `tracker.finish(id: String, summary: String)`
- `tracker.snapshot() -> [String: Any]` (keys: `"active_count"`, `"recent"`)

Test:
1) Create temp `ZigveeDatabase`, enqueue `id1` and `id2`. Finish `id1` (`"Done"`), mark `id2` running (`"Synthesizing"`).
2) Create a new `MCPTaskTracker(database: db)` simulating restart.
3) Assert `snapshot()["active_count"] as? Int == 0`, `(snapshot()["recent"] as? [[String: Any]])?.count == 2`, and `id2` has `"status" as? String == "failed"`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_gguf_inspector_invalid_files",
        "mode": "append_test",
        "title": "Regression test: GGUFInspector rejects corrupt, empty & bad-magic files",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_GGUFInspectorRejectsCorruptFiles() throws` for `LocalAILoopTests`.
Exact APIs:
- `try GGUFInspector.inspect(url: URL) -> GGUFInspectionReport`
- `GGUFInspector.ggmlTypeName(_ type: UInt32) -> String`
- `GGUFInspector.fileTypeLabel(_ ftype: UInt32) -> String`

Test:
1) Non-existent file throws error.
2) Temp file containing `"NOT_A_GGUF_FILE"` throws error.
3) Temp file containing `Data("GGUF".utf8) + Data([99, 0, 0, 0])` throws error.
4) `ggmlTypeName(0) == "F32"`, `ggmlTypeName(1) == "F16"`, `ggmlTypeName(8) == "Q8_0"`, `fileTypeLabel(15) == "MOSTLY_Q4_K_M"`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_desktop_optimizer_rag_http",
        "mode": "append_test",
        "title": "Regression test: DesktopApp HTTP API routes for Optimizer & FTS5 RAG",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_DesktopOptimizerAndRAGRoutes() async throws` for `LocalAILoopTests`.
Exact APIs:
- `let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"), memoryStore: MemoryStore(directory: tmp.appendingPathComponent("mem")))`
- `let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp))`
- `server.routeHandler = { req, fd, srv in app.handle(request: req, fd: fd, server: srv) }`
- `try server.start(); defer { server.stop() }`
- Every `/desktop-api/*` URLRequest needs `req.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")`.
- Note: `app.memoryStore` and `app.database` share `zigvee.db` ONLY if you pass `databaseURL: app.databaseURL` or save via `try app.database?.upsertMemoryNote(topic: "loop.md", content: "Swift FTS5 endpoint verified")`.

Test starting loopback server, calling `try app.database?.upsertMemoryNote(topic: "loop.md", content: "Swift FTS5 endpoint verified")`, calling `POST /desktop-api/rag/index`, then `GET /desktop-api/rag/search?q=FTS5` and asserting HTTP 200 and JSON `"count" as? Int ?? 0 >= 1`, plus `GET /desktop-api/optimizer/models` returning HTTP 200.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
]


def ts() -> str:
    return datetime.datetime.now().strftime("%H:%M:%S")


def fmt_duration(seconds: float) -> str:
    s = max(0, int(seconds))
    h, rem = divmod(s, 3600)
    m, sec = divmod(rem, 60)
    return f"{h:02d}:{m:02d}:{sec:02d}"


def run_cmd(cmd, cwd=REPO_ROOT, capture=True, timeout=300):
    return subprocess.run(
        cmd,
        cwd=str(cwd),
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.STDOUT if capture else None,
        timeout=timeout,
    )


def git(*args, check=False):
    res = run_cmd(["git", *args])
    if check and res.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed:\n{res.stdout}")
    return res


def ensure_branch(branch_name: str):
    cur = git("rev-parse", "--abbrev-ref", "HEAD", check=True).stdout.strip()
    dirty = git("status", "--porcelain", check=True).stdout.strip()
    if dirty:
        print(f"{RED}Refusing to start: working tree has uncommitted changes. Commit or stash first.{RESET}")
        sys.exit(1)
    if cur == "main" and branch_name == "main":
        print(f"{RED}Safety guard: refusing to run autoloop directly on 'main'. Use a feature branch.{RESET}")
        sys.exit(1)
    exists = git("rev-parse", "--verify", branch_name).returncode == 0
    if cur != branch_name:
        if exists:
            git("checkout", branch_name, check=True)
        else:
            git("checkout", "-b", branch_name, check=True)


def rollback_working_tree():
    git("checkout", "--", ".")
    git("clean", "-fd", "--exclude=logs/")


def stream_local_llm(zigvee_bin: Path, model_path: Path, prompt: str, max_tokens: int, log_fp) -> str:
    cmd = [
        str(zigvee_bin),
        "--model", str(model_path),
        "--no-tools",
        "--no-think",
        "--no-stats",
        "--ctx-size", "4096",
        "--max-tokens", str(max_tokens),
        prompt,
    ]
    proc = subprocess.Popen(
        cmd,
        cwd=str(REPO_ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    chunks = []
    assert proc.stdout is not None
    print(f"{DIM}--- Local AI ({model_path.name}) streaming ---{RESET}", flush=True)
    for line in proc.stdout:
        chunks.append(line)
        sys.stdout.write(f"{DIM}{line}{RESET}")
        sys.stdout.flush()
        log_fp.write(line)
    proc.wait()
    log_fp.flush()
    print(f"{DIM}--- End local AI output ---{RESET}", flush=True)
    return "".join(chunks)


def extract_swift_block(output: str) -> str | None:
    m = re.search(r"```(?:swift)?\s*\n(.*?)```", output, re.S)
    if m:
        return m.group(1).strip()
    idx = output.find("func test")
    if idx != -1:
        end = output.rfind("}")
        if end > idx:
            return output[idx : end + 1].strip()
    return None


def extract_search_replace(output: str) -> tuple[str, str] | None:
    # Works whether bare or wrapped inside a ``` code fence
    m = re.search(r"<<<SEARCH\r?\n(.*?)\r?\n===REPLACE\r?\n(.*?)\r?\n>>>END", output, re.S)
    if not m:
        return None
    return m.group(1), m.group(2)


def indent_swift_method(code: str) -> str:
    lines = code.splitlines()
    cleaned = [ln for ln in lines if not ln.strip().startswith("import ") and not ln.strip().startswith("@testable")]
    non_empty = [ln for ln in cleaned if ln.strip()]
    if not non_empty:
        return ""
    min_indent = min(len(ln) - len(ln.lstrip(" ")) for ln in non_empty)
    out = []
    for ln in cleaned:
        if ln.strip():
            out.append("    " + ln[min_indent:])
        else:
            out.append("")
    return "\n".join(out)


def number_lines(text: str) -> str:
    return "\n".join(f"{i + 1:3d} | {ln}" for i, ln in enumerate(text.splitlines()))


def apply_append_test(swift_code: str) -> tuple[bool, str]:
    if not TESTS_FILE.exists():
        return False, f"Missing {TESTS_FILE}"
    text = TESTS_FILE.read_text(encoding="utf-8")
    if INSERT_MARKER not in text:
        return False, f"Missing {INSERT_MARKER} marker in {TESTS_FILE}"
    m = re.search(r"\bfunc\s+(test[A-Za-z0-9_]+)\s*\(", swift_code)
    if not m:
        return False, "No `func test...()` definition found in model output"
    fn_name = m.group(1)
    if f"func {fn_name}(" in text:
        return False, f"Test `{fn_name}` already exists"
    indented = indent_swift_method(swift_code)
    updated = text.replace(INSERT_MARKER, f"{indented}\n\n{INSERT_MARKER}", 1)
    TESTS_FILE.write_text(updated, encoding="utf-8")
    return True, fn_name


def apply_search_replace(rel_path: str, search: str, replace: str) -> tuple[bool, str]:
    target = REPO_ROOT / rel_path
    if not target.exists():
        return False, f"Target file not found: {rel_path}"
    content = target.read_text(encoding="utf-8")
    if search not in content:
        return False, f"Exact SEARCH block not found in {rel_path}"
    if content.count(search) > 1:
        return False, f"SEARCH block matched multiple places in {rel_path}"
    target.write_text(content.replace(search, replace, 1), encoding="utf-8")
    return True, rel_path


def hygiene_check() -> tuple[bool, str]:
    diff = git("diff", "--cached").stdout + "\n" + git("diff").stdout
    for pat in FORBIDDEN_PATTERNS:
        if pat.search(diff):
            return False, f"Forbidden secret/legacy pattern matched: {pat.pattern}"
    stat = git("diff", "--numstat").stdout.strip().splitlines()
    deleted_total = 0
    for line in stat:
        parts = line.split("\t")
        if len(parts) >= 2 and parts[1].isdigit():
            deleted_total += int(parts[1])
    if deleted_total > 60:
        return False, f"Safety guard: diff deletes {deleted_total} lines (>60)"
    return True, "clean"


def run_swift_regression(filter_arg: str | None = None) -> tuple[bool, str]:
    cmd = ["swift", "test"]
    if filter_arg:
        cmd += ["--filter", filter_arg]
    res = run_cmd(cmd, timeout=300)
    ok = res.returncode == 0
    tail = "\n".join(res.stdout.splitlines()[-45:])
    return ok, tail


def run_xcode_regression() -> tuple[bool, str]:
    cmd = [
        "xcodebuild", "test",
        "-project", "Zigvee.xcodeproj",
        "-scheme", "ZigveeGUI",
        "-destination", "platform=macOS",
        "-quiet",
    ]
    res = run_cmd(cmd, timeout=300)
    ok = res.returncode == 0
    tail = "\n".join(res.stdout.splitlines()[-35:])
    return ok, tail


def task_already_done(task: dict) -> bool:
    if task["mode"] == "append_test" and TESTS_FILE.exists():
        existing = TESTS_FILE.read_text(encoding="utf-8")
        fn_hint = re.search(r"`func\s+(test[A-Za-z0-9_]+)\(\)", task["prompt"])
        if fn_hint and f"func {fn_hint.group(1)}(" in existing:
            return True
    if task["mode"] == "search_replace" and task.get("skip_if_contains"):
        target = REPO_ROOT / task["file"]
        if target.exists() and task["skip_if_contains"] in target.read_text(encoding="utf-8"):
            return True
    return False


def main():
    parser = argparse.ArgumentParser(description="Zigvee Local AI Self-Improvement & Regression Loop")
    parser.add_argument("--hours", type=float, default=3.0, help="Time budget in hours (default: 3.0)")
    parser.add_argument("--max-iterations", type=int, default=30, help="Max iterations (default: 30)")
    parser.add_argument("--branch", type=str, default="autoloop/local-ai-improvements", help="Isolated git branch")
    parser.add_argument("--model", type=Path, default=DEFAULT_MODEL, help="Local GGUF coding model path")
    parser.add_argument("--zigvee-bin", type=Path, default=DEFAULT_ZIGVEE_BIN, help="Path to zigvee CLI binary")
    parser.add_argument("--max-tokens", type=int, default=1400, help="Max generation tokens per attempt")
    parser.add_argument("--attempts", type=int, default=3, help="Attempts per task including self-repair (default: 3)")
    parser.add_argument("--xcode-every", type=int, default=3, help="Run full Xcode macOS tests every N commits (0=off)")
    args = parser.parse_args()

    if not args.model.exists():
        print(f"{RED}Model not found: {args.model}{RESET}")
        sys.exit(1)

    if not args.zigvee_bin.exists():
        print(f"{YELLOW}Building zigvee CLI first...{RESET}", flush=True)
        b = run_cmd(["swift", "build"], timeout=300)
        if b.returncode != 0:
            print(f"{RED}Initial swift build failed:\n{b.stdout}{RESET}")
            sys.exit(1)

    ensure_branch(args.branch)

    logs_dir = REPO_ROOT / "logs"
    logs_dir.mkdir(exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    log_path = logs_dir / f"autoloop-{stamp}.log"
    report_path = logs_dir / f"autoloop-report-{stamp}.md"

    start_time = time.time()
    deadline = start_time + args.hours * 3600.0

    print(f"\n{BOLD}{CYAN}===================================================================={RESET}")
    print(f"{BOLD}{CYAN}  Zigvee Local AI Feature, Polish & Regression Loop (0 Paid Tokens!){RESET}")
    print(f"{BOLD}{CYAN}===================================================================={RESET}")
    print(f"  Branch       : {BOLD}{args.branch}{RESET}")
    print(f"  Local Model  : {args.model.name}")
    print(f"  Task Pack    : {len(TASKS)} tasks (Feature & Polish + Regression Tests)")
    print(f"  Attempts/Task: {args.attempts} (with line-numbered self-repair)")
    print(f"  Time Budget  : {args.hours:.1f}h (max {args.max_iterations} iterations)")
    print(f"  Xcode Audit  : every {args.xcode_every} commits + every ZigveeGUI edit" if args.xcode_every > 0 else "  Xcode Audit  : ZigveeGUI edits only")
    print(f"  Live Log     : {log_path}")
    print(f"  Summary MD   : {report_path}")
    print(f"{DIM}  Press Ctrl+C at any time to stop cleanly (failed edits always auto-revert).{RESET}\n", flush=True)

    print(f"[{ts()}] {CYAN}Running baseline regression test (LinuxCoreTests + LocalAILoopTests)...{RESET}", flush=True)
    base_ok, base_out = run_swift_regression("LinuxCoreTests|LocalAILoopTests")
    if not base_ok:
        print(f"{RED}Baseline tests failed! Fix baseline before starting autoloop:\n{base_out}{RESET}")
        sys.exit(1)
    print(f"[{ts()}] {GREEN}Baseline PASS! Starting loop...{RESET}\n", flush=True)

    accepted = 0
    repaired = 0
    reverted = 0
    completed_task_ids: set[str] = set()
    report_rows: list[str] = []

    with open(log_path, "w", encoding="utf-8") as log_fp:
        try:
            iteration = 0
            # Allow up to 2 passes over the queue so any task that failed pass 1 can retry later if time remains
            for pass_num in (1, 2):
                pending = [t for t in TASKS if t["id"] not in completed_task_ids and not task_already_done(t)]
                if not pending or iteration >= args.max_iterations or time.time() >= deadline:
                    break
                if pass_num == 2:
                    print(f"\n{BOLD}{CYAN}=== Pass 2: Retrying {len(pending)} remaining task(s) ==={RESET}\n", flush=True)

                for task in pending:
                    if iteration >= args.max_iterations or time.time() >= deadline:
                        break
                    if task_already_done(task):
                        continue

                    iteration += 1
                    elapsed_str = fmt_duration(time.time() - start_time)
                    budget_str = fmt_duration(args.hours * 3600.0)
                    print(f"\n{BOLD}{MAGENTA}▶ Iteration {iteration}/{args.max_iterations} [{elapsed_str} / {budget_str}] — {task['title']}{RESET}", flush=True)
                    log_fp.write(f"\n=== ITERATION {iteration}: {task['id']} ({ts()}) ===\n")

                    current_prompt = task["prompt"]
                    succeeded = False
                    used_repair = False
                    detail_msg = ""
                    last_candidate_code = ""

                    for attempt in range(1, args.attempts + 1):
                        label = "Generating" if attempt == 1 else "Self-repairing"
                        print(f"[{ts()}] {CYAN}{label} candidate with {args.model.name} (attempt {attempt}/{args.attempts})...{RESET}", flush=True)
                        raw_out = stream_local_llm(args.zigvee_bin, args.model, current_prompt, args.max_tokens, log_fp)

                        if task["mode"] == "append_test":
                            code = extract_swift_block(raw_out)
                            if not code:
                                detail_msg = "Could not extract ```swift block"
                                print(f"[{ts()}] {YELLOW}Parse failed: {detail_msg}{RESET}", flush=True)
                                rollback_working_tree()
                                current_prompt = task["prompt"] + "\n\nPrevious attempt failed: output ONLY ONE Swift function inside ```swift ... ```."
                                used_repair = True
                                continue
                            last_candidate_code = code
                            ok, info = apply_append_test(code)
                        else:
                            sr = extract_search_replace(raw_out)
                            if not sr:
                                detail_msg = "Could not extract <<<SEARCH/===REPLACE/>>>END block"
                                print(f"[{ts()}] {YELLOW}Parse failed: {detail_msg}{RESET}", flush=True)
                                rollback_working_tree()
                                current_prompt = task["prompt"] + "\n\nPrevious attempt failed: you MUST output <<<SEARCH, ===REPLACE, and >>>END markers exactly."
                                used_repair = True
                                continue
                            last_candidate_code = sr[1]
                            ok, info = apply_search_replace(task["file"], sr[0], sr[1])

                        if not ok:
                            detail_msg = info
                            print(f"[{ts()}] {YELLOW}Apply failed: {info}{RESET}", flush=True)
                            rollback_working_tree()
                            current_prompt = task["prompt"] + f"\n\nPrevious attempt failed to apply ({info}). Copy the SEARCH lines verbatim including exact spaces, then provide the replacement."
                            used_repair = True
                            continue

                        hyg_ok, hyg_msg = hygiene_check()
                        if not hyg_ok:
                            detail_msg = hyg_msg
                            print(f"[{ts()}] {RED}Hygiene check failed: {hyg_msg}{RESET}", flush=True)
                            rollback_working_tree()
                            break

                        print(f"[{ts()}] {CYAN}Running SwiftPM regression tests (LinuxCoreTests + LocalAILoopTests)...{RESET}", flush=True)
                        test_ok, test_tail = run_swift_regression("LinuxCoreTests|LocalAILoopTests")
                        log_fp.write(f"\n--- Regression test (attempt {attempt}): ok={test_ok} ---\n{test_tail}\n")

                        if test_ok:
                            succeeded = True
                            detail_msg = info
                            break
                        else:
                            err_lines = [ln for ln in test_tail.splitlines() if "error:" in ln or "failed" in ln or "XCTAssert" in ln][-14:]
                            err_summary = "\n".join(err_lines) if err_lines else test_tail[-900:]
                            print(f"[{ts()}] {YELLOW}Build/test failed on attempt {attempt}:\n{err_summary}{RESET}", flush=True)
                            rollback_working_tree()
                            if attempt < args.attempts:
                                used_repair = True
                                numbered = number_lines(last_candidate_code)
                                current_prompt = (
                                    task["prompt"]
                                    + f"\n\nYour previous code was:\n```swift\n{numbered}\n```\n"
                                    + f"It failed with these exact errors:\n```\n{err_summary}\n```\n"
                                    + "Fix EVERY error carefully and output ONLY the corrected result in the required format."
                                )
                            else:
                                detail_msg = err_lines[0] if err_lines else "Build/test failed after repair"

                    if succeeded:
                        need_xcode = bool(task.get("require_xcode")) or (args.xcode_every > 0 and ((accepted + 1) % args.xcode_every == 0))
                        if need_xcode:
                            print(f"[{ts()}] {CYAN}Running full Xcode macOS ZigveeGUI regression suite (74+ tests)...{RESET}", flush=True)
                            xc_ok, xc_tail = run_xcode_regression()
                            log_fp.write(f"\n--- Full Xcode regression: ok={xc_ok} ---\n{xc_tail}\n")
                            if not xc_ok:
                                print(f"[{ts()}] {RED}Full Xcode regression FAILED — reverting commit!{RESET}", flush=True)
                                rollback_working_tree()
                                reverted += 1
                                report_rows.append(f"| {iteration} | `{task['id']}` | ↩️ REVERTED (Xcode) | Xcode suite failed |")
                                continue
                            print(f"[{ts()}] {GREEN}Full Xcode macOS regression PASS!{RESET}", flush=True)

                        git("add", "-A", check=True)
                        msg = f"autoloop({task['id']}): {task['title']}"
                        git("commit", "-m", msg, check=True)
                        sha = git("rev-parse", "--short", "HEAD", check=True).stdout.strip()
                        accepted += 1
                        if used_repair:
                            repaired += 1
                        completed_task_ids.add(task["id"])
                        status_tag = "COMMITTED (self-repaired)" if used_repair else "COMMITTED"
                        print(f"[{ts()}] {BOLD}{GREEN}✅ {status_tag} [{sha}] — {task['title']}{RESET}", flush=True)
                        report_rows.append(f"| {iteration} | `{task['id']}` | ✅ {status_tag} (`{sha}`) | {detail_msg} |")
                    else:
                        rollback_working_tree()
                        reverted += 1
                        print(f"[{ts()}] {RED}↩️  REVERTED — {task['title']} ({detail_msg}){RESET}", flush=True)
                        report_rows.append(f"| {iteration} | `{task['id']}` | ↩️ REVERTED | {detail_msg[:120]} |")

                    total_done = accepted + reverted
                    rate = (accepted / total_done * 100.0) if total_done else 0.0
                    print(
                        f"{BOLD}Scoreboard:{RESET} {GREEN}{accepted} committed{RESET} ({repaired} self-repaired) | "
                        f"{RED}{reverted} reverted{RESET} | {rate:.0f}% pass rate | elapsed {fmt_duration(time.time() - start_time)}",
                        flush=True,
                    )

                    report_md = [
                        f"# Zigvee Local AI Feature, Polish & Regression Loop Report ({stamp})",
                        "",
                        f"- **Branch:** `{args.branch}`",
                        f"- **Local Model:** `{args.model.name}` (0 paid tokens)",
                        f"- **Elapsed:** `{fmt_duration(time.time() - start_time)}`",
                        f"- **Scoreboard:** **{accepted} committed** ({repaired} self-repaired), **{reverted} reverted** ({rate:.0f}% pass rate)",
                        "",
                        "| # | Task | Outcome | Details |",
                        "|---:|---|---|---|",
                        *report_rows,
                        "",
                        f"To review all accepted changes against `main`: `git log --stat main..{args.branch}`",
                        "",
                    ]
                    report_path.write_text("\n".join(report_md), encoding="utf-8")

        except KeyboardInterrupt:
            print(f"\n[{ts()}] {YELLOW}Stopped by user (Ctrl+C). Cleaning any uncommitted scratch edits...{RESET}")
            rollback_working_tree()

    print(f"\n{BOLD}{CYAN}=== Loop Complete ==={RESET}")
    print(f"  Accepted commits : {GREEN}{accepted}{RESET} (on branch `{args.branch}`)")
    print(f"  Reverted attempts: {reverted}")
    print(f"  Summary report   : {report_path}")
    print(f"  Review command   : git log --stat main..{args.branch}\n")


if __name__ == "__main__":
    main()
