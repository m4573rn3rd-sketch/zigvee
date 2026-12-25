#!/usr/bin/env python3
"""
Zigvee Local AI Self-Improvement & Regression Testing Loop
==========================================================
Runs 100% locally using Zigvee CLI + a local GGUF coding model (e.g., Qwen2.5-Coder-7B on Metal)
with ZERO paid API tokens. Every candidate improvement is compiled, regression-tested,
hygiene-checked, and either committed on an isolated branch or automatically reverted.

Usage:
    python3 tools/local_ai_loop.py --hours 3
    python3 tools/local_ai_loop.py --max-iterations 10 --branch autoloop/local-ai-improvements
"""

import argparse
import datetime
import os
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

# Focused, bounded tasks tailored for a local 7B coding model so changes actually compile & add real value.
TASKS = [
    {
        "id": "test_quant_nan_inf_zeros",
        "mode": "append_test",
        "title": "Regression test: GGMLQuantMath NaN, Inf, zero & negative edge cases",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_QuantMathEdgeCases() throws` for `LocalAILoopTests` (where `@testable import zigvee` is already imported).
Exact APIs available:
- `GGMLQuantMath.floatToHalf(_ f: Float) -> UInt16`
- `GGMLQuantMath.halfToFloat(_ h: UInt16) -> Float`
- `GGMLQuantMath.quantizeF16(_ input: [Float]) -> Data`
- `GGMLQuantMath.dequantizeF16(_ data: Data, count: Int) -> [Float]`
- `GGMLQuantMath.quantizeQ8_0(_ input: [Float]) -> Data` (34 bytes per 32-float block)
- `GGMLQuantMath.dequantizeQ8_0(_ data: Data, count: Int) -> [Float]`
- `GGMLQuantMath.pruneMagnitude(_ weights: inout [Float], ratio: Float) -> (zeroed: Int, threshold: Float)`

Test:
1) `quantizeQ8_0` with all zeros (32 floats) returns 34 bytes and dequantizes back to all 0.0.
2) `quantizeQ8_0` with NaN and infinity values does not crash and produces finite dequantized floats.
3) `quantizeF16` and `dequantizeF16` round-trip negative numbers like -1.5, -0.25, 0.0, 2.5 within accuracy 0.01.
4) `pruneMagnitude` with ratio 0.0 zeroes 0 weights, and ratio clamped above 0.5 never zeroes more than ~half of non-zero distinct weights.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper, no explanation.""",
    },
    {
        "id": "test_rag_chunking_unicode",
        "mode": "append_test",
        "title": "Regression test: LocalRAG chunkText & sanitizeFTS5Query edge cases",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_RAGChunkAndSanitizeEdgeCases() throws` for `LocalAILoopTests`.
Exact APIs available:
- `LocalRAG.chunkText(_ text: String, maxChars: Int = 900, overlap: Int = 140) -> [String]`
- `LocalRAG.extractTerms(_ raw: String) -> [String]`
- `LocalRAG.sanitizeFTS5Query(_ raw: String) -> String`

Test:
1) `LocalRAG.chunkText("   \\n\\n  ")` returns empty array.
2) Long multi-paragraph text (~2500 chars) splits into >= 3 chunks, each non-empty and <= 900 chars.
3) `LocalRAG.sanitizeFTS5Query("DROP TABLE; (foo*) AND \\"bar\\" -- baz!")` returns non-empty query containing `"foo"*` and `"bar"*` and `"baz"*` with no raw semicolons or parentheses.
4) `LocalRAG.sanitizeFTS5Query("!!! ??? ...")` returns empty string.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_cli_optimizer_rag_flags",
        "mode": "append_test",
        "title": "Regression test: CLIOptions parsing for optimizer & RAG flags",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_CLIOptimizerAndRAGFlags() throws` for `LocalAILoopTests`.
Exact APIs available:
- `CLIOptions.parse(_ args: [String]) throws -> CLIOptions`
Properties on `CLIOptions`:
- `inspectModelPath: URL?`
- `optimizeModelPath: URL?`
- `quantizeFormat: String`
- `pruneRatio: Float`
- `benchmarkModelPath: URL?`
- `showBenchmarkHistory: Bool`
- `ragIndexPath: URL?`
- `ragSearchQuery: String?`

Test:
1) Parsing `["zigvee", "--inspect-model", "/tmp/a.gguf"]` sets `inspectModelPath?.path == "/tmp/a.gguf"`.
2) Parsing `["zigvee", "--optimize-model", "/tmp/a.gguf", "--quantize", "F16", "--prune", "0.25"]` sets `quantizeFormat == "f16"` and `pruneRatio == 0.25`.
3) Parsing `["zigvee", "--prune", "0.9"]` throws an error (out of 0.0...0.5 bounds).
4) Parsing `["zigvee", "--rag-search", "sqlite wal", "--benchmark-history"]` sets `ragSearchQuery == "sqlite wal"` and `showBenchmarkHistory == true`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_db_concurrency_and_crud",
        "mode": "append_test",
        "title": "Regression test: ZigveeDatabase CRUD, update, delete & search isolation",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_ZigveeDatabaseUpdateDeleteSearch() throws` for `LocalAILoopTests`.
Exact APIs available on `ZigveeDatabase`:
- `let db = try ZigveeDatabase(url: dbURL)`
- `db.setKV(namespace: String, key: String, json: String) throws`
- `db.getKV(namespace: String, key: String) -> String?`
- `db.deleteKV(namespace: String, key: String) throws`
- `db.listKV(namespace: String) -> [String: String]`
- `db.upsertAPIKey(provider: String, apiKey: String, selectedModel: String = "") throws`
- `db.deleteAPIKey(provider: String) throws`
- `db.getAPIKey(provider: String) -> (apiKey: String, selectedModel: String)?`
- `db.upsertConversation(id: String, title: String, folderId: String = "", provider: String = "", model: String = "", pinned: Bool = false, tagsJSON: String = "[]", payloadJSON: String, createdAt: String? = nil, updatedAt: String? = nil) throws`
- `db.searchConversations(query: String, limit: Int = 50) -> [String]`
- `db.deleteConversation(id: String) throws`
- `db.close()`

Test creating a temp directory in `FileManager.default.temporaryDirectory` (with `defer` cleanup), inserting/updating/deleting KV entries across 2 namespaces, inserting & deleting API keys, upserting 2 conversations and verifying `searchConversations` returns only the matching one, then deleting it and verifying count drops to 0.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_memory_store_topics_forget",
        "mode": "append_test",
        "title": "Regression test: MemoryStore topics, forget, delete & traversal rejection",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_MemoryStoreTopicsAndSecurity() throws` for `LocalAILoopTests`.
Exact APIs available on `MemoryStore`:
- `let store = MemoryStore(directory: tmpDir)`
- `try store.appendEntry(topic: String? = nil, entry: String, date: Date = Date()) -> URL`
- `try store.read(topic: String? = nil) -> String`
- `try store.writeFull(topic: String? = nil, content: String) -> URL`
- `try store.forget(topic: String? = nil, matching: String) -> Int`
- `try store.deleteFile(topic: String?)`
- `store.listFiles() -> [MemoryFileInfo]`
- `try store.resolveFileURL(topic: String?) -> URL`

Test:
1) Path traversal topics `"../etc/passwd"`, `"a/b"`, `"..\\\\x"` all throw errors in `resolveFileURL`.
2) Empty entry `"   "` throws error in `appendEntry`.
3) Appending 2 entries to topic `"Swift Notes"` creates `"swift-notes.md"`, `forget(topic: "Swift Notes", matching: ...)` removes 1 line while keeping `# Swift Notes` heading, and `deleteFile(topic: "Swift Notes")` removes it from `listFiles()`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_qwen_formatter_tool_parsing",
        "mode": "append_test",
        "title": "Regression test: QwenChatFormatter tool calls & think tags",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_QwenFormatterEdgeCases() throws` for `LocalAILoopTests`.
Exact APIs available on `QwenChatFormatter`:
- `QwenChatFormatter.extractToolCalls(from raw: String) -> (visibleText: String, toolCalls: [ToolCallItem])`
- `QwenChatFormatter.formatPrompt(messages: [[String: Any]], tools: [[String: Any]]?, enableThinking: Bool, family: ChatTemplateFamily) -> String`
Where `ChatTemplateFamily` has `.qwenChatML` and `ToolCallItem` has `.name: String` and `.arguments: [String: Any]`.

Test:
1) Plain text with no tool tags returns identical visibleText and empty toolCalls.
2) Truncated `<tool_call><function=read_file>` without closing tag returns empty toolCalls and does not leak `<tool_call>` in visibleText.
3) Valid `<tool_call>\\n<function=list_dir>\\n<parameter=path>.</parameter>\\n</function>\\n</tool_call>` extracts 1 tool call named `"list_dir"` with `path == "."`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_desktop_tags_and_ids",
        "mode": "append_test",
        "title": "Regression test: DesktopApp ID validation, tags & folder sanitization",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_DesktopValidationAndTags() throws` for `LocalAILoopTests`.
Exact APIs available on `DesktopApp`:
- `DesktopApp.isValidConversationID(_ id: String) -> Bool`
- `DesktopApp.normalizeTags(_ raw: [String]) -> [String]`
- `DesktopApp.mcpEndpoints(from raw: String) -> (mcpURL: URL, baseURL: URL)?`

Test:
1) `isValidConversationID` rejects empty string, `../evil`, strings with spaces, and strings > 64 chars, while accepting `"chat-123-ABC"`.
2) `normalizeTags` strips `#`, trims whitespace, deduplicates case-insensitively, caps at 16 tags, and truncates overly long tags to 32 chars.
3) `mcpEndpoints` normalizes `"http://127.0.0.1:8090/"` to `mcpURL == "http://127.0.0.1:8090/mcp"` and rejects `"javascript:alert(1)"` and `"file:///etc/passwd"`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_rag_prompt_context_and_delete",
        "mode": "append_test",
        "title": "Regression test: LocalRAG buildPromptContext truncation & document delete",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_RAGPromptContextAndDeletion() throws` for `LocalAILoopTests`.
Exact APIs available:
- `let db = try ZigveeDatabase(url: dbURL)`
- `try db.upsertRAGDocument(docId: String, sourceType: String, sourceId: String, title: String, path: String, contentHash: String, chunks: [String])`
- `try db.deleteRAGDocument(docId: String)`
- `LocalRAG.search(query: String, database: ZigveeDatabase, sourceType: String? = nil, limit: Int = 8, autoSyncIfEmpty: Bool = true) -> [RAGSearchHit]`
- `LocalRAG.buildPromptContext(query: String, database: ZigveeDatabase, limit: Int = 5, maxChars: Int = 3200) -> String?`

Test:
1) Insert 3 RAG documents mentioning `"quantum_zigvee_token"` with long 500-char chunks.
2) Verify `buildPromptContext(query: "quantum_zigvee_token", database: db, limit: 5, maxChars: 900)` returns a non-nil string containing `"Retrieved Local Knowledge"` and respects bounded size (< 1400 chars).
3) Delete one document via `deleteRAGDocument`, verify searching for its unique keyword returns empty hits, and close db.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_mcp_task_tracker_restart",
        "mode": "append_test",
        "title": "Regression test: MCPTaskTracker SQLite persistence & crash recovery",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_MCPTaskTrackerPersistenceAndRecovery() throws` for `LocalAILoopTests`.
Exact APIs available on `MCPTaskTracker`:
- `let tracker = MCPTaskTracker(database: db)`
- `tracker.enqueue(kind: String, label: String, prompt: String) -> String`
- `tracker.markRunning(id: String, stage: String)`
- `tracker.updateStage(id: String, stage: String)`
- `tracker.finish(id: String, summary: String)`
- `tracker.fail(id: String, error: String)`
- `tracker.snapshot() -> [String: Any]` (keys: `"active_count"`, `"queued_count"`, `"active"`, `"queued"`, `"recent"`)

Test:
1) Create a temp `ZigveeDatabase`, enqueue 2 tasks: finish task 1 (`"Done"`), mark task 2 running (`"Synthesizing"`).
2) Create a SECOND `MCPTaskTracker(database: db)` simulating a server restart.
3) Verify `snapshot()` on the new tracker has `active_count == 0`, `recent` count == 2, task 1 has status `"completed"`, and task 2 was recovered with status `"failed"` (interrupted by restart).

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_studio_catalog_helpers",
        "mode": "append_test",
        "title": "Regression test: StudioCatalog filename sanitization, MIME & WAV header",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_StudioCatalogHelpers() throws` for `LocalAILoopTests`.
Exact APIs available on `StudioCatalog`:
- `StudioCatalog.sanitizeFileName(_ raw: String, fallback: String) -> String`
- `StudioCatalog.mimeType(forExtension ext: String) -> String`
- `StudioCatalog.effectiveCaption(caption: String, instrumental: Bool, vocalGender: String) -> String`
- `StudioCatalog.audioFile(data: Data, mimeType: String) -> (data: Data, ext: String)`

Test:
1) `sanitizeFileName` strips slashes, colons, question marks, and falls back when input is empty or only punctuation.
2) `mimeType(forExtension:)` returns `"audio/mpeg"` for `"mp3"`, `"image/png"` for `"png"`, `"video/mp4"` for `"mp4"`.
3) `effectiveCaption` with `vocalGender: "female"` overrides `"male vocals"` and with `instrumental: true` strips vocal directives.
4) `audioFile` wraps raw PCM `audio/L16;codec=pcm;rate=24000` with a 44-byte RIFF/WAVE header.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "test_gguf_inspector_invalid_files",
        "mode": "append_test",
        "title": "Regression test: GGUFInspector rejects corrupt, empty & bad-magic files",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_GGUFInspectorRejectsCorruptFiles() throws` for `LocalAILoopTests`.
Exact APIs available:
- `try GGUFInspector.inspect(url: URL) -> GGUFInspectionReport`
- `GGUFInspector.ggmlTypeName(_ type: UInt32) -> String`
- `GGUFInspector.fileTypeLabel(_ ftype: UInt32) -> String`

Test:
1) Non-existent URL throws error.
2) File containing `"NOT_A_GGUF_FILE"` throws error.
3) File containing `"GGUF"` followed by unsupported version `UInt32(99)` throws error.
4) `ggmlTypeName(0) == "F32"`, `ggmlTypeName(1) == "F16"`, `ggmlTypeName(8) == "Q8_0"`, and `fileTypeLabel(15) == "MOSTLY_Q4_K_M"`.

Output ONLY the single Swift function inside one ```swift code block. No imports, no class wrapper.""",
    },
    {
        "id": "doc_cli_usage_optimizer_rag",
        "mode": "search_replace",
        "file": "zigvee/CLIOptions.swift",
        "title": "CLI Help Docs: Document --inspect-model, --optimize-model, --benchmark-model & --rag-* in usageText()",
        "prompt": """Add documentation lines for the new Model Optimizer & Local RAG CLI flags inside `CLIOptions.usageText()` in `zigvee/CLIOptions.swift`.
Here is the exact existing tail of `usageText()` to match:
```swift
          --gui-no-open          Start the desktop server without launching a browser window
          --list-models          List .gguf models in --models-dir
```
Replace that exact snippet so it also documents:
`--inspect-model <path>`, `--optimize-model <path>`, `--quantize <f16|q8_0|q4_k_m>`, `--prune <0.0-0.5>`, `--benchmark-model <path>`, `--benchmark-history`, `--rag-index <path>`, and `--rag-search <query>`.

Output ONLY this exact format:
<<<SEARCH
<exact existing lines>
===REPLACE
<updated lines>
>>>END""",
    },
    {
        "id": "test_desktop_optimizer_rag_http",
        "mode": "append_test",
        "title": "Regression test: DesktopApp HTTP API routes for Optimizer & FTS5 RAG",
        "prompt": """Write ONE Swift XCTest method named `func testLocalAI_DesktopOptimizerAndRAGRoutes() async throws` for `LocalAILoopTests`.
Exact APIs available:
- `let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"), memoryStore: MemoryStore(directory: tmp.appendingPathComponent("mem")))`
- `let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp))`
- `server.routeHandler = { req, fd, srv in app.handle(request: req, fd: fd, server: srv) }`
- `try server.start(); defer { server.stop() }`
- All `/desktop-api/*` requests require header `X-Zigvee-Desktop: 1`.
- Endpoints:
  - `GET /desktop-api/optimizer/models` -> 200 JSON with `"formats"` array
  - `GET /desktop-api/rag/stats` -> 200 JSON with `"documents"` and `"chunks"`
  - `POST /desktop-api/rag/index` -> 200 JSON with `"summary"`
  - `GET /desktop-api/rag/search?q=swift` -> 200 JSON with `"hits"`

Test starting a loopback server, saving a memory note via `app.memoryStore.appendEntry(topic: "loop", entry: "Swift FTS5 endpoint verified")`, calling `POST /desktop-api/rag/index`, then `GET /desktop-api/rag/search?q=FTS5` and asserting HTTP 200 and count >= 1, plus `GET /desktop-api/optimizer/models` returning HTTP 200.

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
        # Live terminal preview (dimmed so status banners pop)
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
    # Fallback: grab from first `func test` to last `}`
    idx = output.find("func test")
    if idx != -1:
        end = output.rfind("}")
        if end > idx:
            return output[idx : end + 1].strip()
    return None


def extract_search_replace(output: str) -> tuple[str, str] | None:
    m = re.search(r"<<<SEARCH\s*\n(.*?)\n===REPLACE\s*\n(.*?)\n>>>END", output, re.S)
    if not m:
        return None
    return m.group(1), m.group(2)


def indent_swift_method(code: str) -> str:
    lines = code.splitlines()
    # Strip accidental imports or class wrappers if the 7B model included them
    cleaned = [ln for ln in lines if not ln.strip().startswith("import ") and not ln.strip().startswith("@testable")]
    # Normalize indentation to 4 spaces inside class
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
    # Guard against accidental huge deletions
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
    tail = "\n".join(res.stdout.splitlines()[-40:])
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
    tail = "\n".join(res.stdout.splitlines()[-30:])
    return ok, tail


def main():
    parser = argparse.ArgumentParser(description="Zigvee Local AI Self-Improvement & Regression Loop")
    parser.add_argument("--hours", type=float, default=3.0, help="Time budget in hours (default: 3.0)")
    parser.add_argument("--max-iterations", type=int, default=20, help="Max iterations (default: 20)")
    parser.add_argument("--branch", type=str, default="autoloop/local-ai-improvements", help="Isolated git branch")
    parser.add_argument("--model", type=Path, default=DEFAULT_MODEL, help="Local GGUF coding model path")
    parser.add_argument("--zigvee-bin", type=Path, default=DEFAULT_ZIGVEE_BIN, help="Path to zigvee CLI binary")
    parser.add_argument("--max-tokens", type=int, default=1200, help="Max generation tokens per attempt")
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
    print(f"{BOLD}{CYAN}  Zigvee Local AI Improvement & Regression Loop (0 Paid Tokens!){RESET}")
    print(f"{BOLD}{CYAN}===================================================================={RESET}")
    print(f"  Branch       : {BOLD}{args.branch}{RESET}")
    print(f"  Local Model  : {args.model.name}")
    print(f"  Time Budget  : {args.hours:.1f}h (max {args.max_iterations} iterations)")
    print(f"  Xcode Audit  : every {args.xcode_every} accepted commits" if args.xcode_every > 0 else "  Xcode Audit  : off")
    print(f"  Live Log     : {log_path}")
    print(f"  Summary MD   : {report_path}")
    print(f"{DIM}  Press Ctrl+C at any time to stop cleanly (failed edits always auto-revert).{RESET}\n", flush=True)

    # Verify baseline passes before starting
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
            for task in TASKS:
                if iteration >= args.max_iterations or time.time() >= deadline:
                    break
                if task["id"] in completed_task_ids:
                    continue

                # Skip append_test tasks whose function already exists in LocalAILoopTests.swift
                if task["mode"] == "append_test" and TESTS_FILE.exists():
                    existing = TESTS_FILE.read_text(encoding="utf-8")
                    fn_hint = re.search(r"`func\s+(test[A-Za-z0-9_]+)\(\)", task["prompt"])
                    if fn_hint and f"func {fn_hint.group(1)}(" in existing:
                        print(f"[{ts()}] {DIM}Skipping {task['id']} (already present in LocalAILoopTests.swift){RESET}")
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

                for attempt in (1, 2):
                    label = "Generating" if attempt == 1 else "Self-repairing"
                    print(f"[{ts()}] {CYAN}{label} candidate with {args.model.name} (attempt {attempt}/2)...{RESET}", flush=True)
                    raw_out = stream_local_llm(args.zigvee_bin, args.model, current_prompt, args.max_tokens, log_fp)

                    if task["mode"] == "append_test":
                        code = extract_swift_block(raw_out)
                        if not code:
                            detail_msg = "Could not extract ```swift block"
                            print(f"[{ts()}] {YELLOW}Parse failed: {detail_msg}{RESET}", flush=True)
                            rollback_working_tree()
                            current_prompt = task["prompt"] + "\n\nPrevious attempt failed because you did not output a ```swift code block with `func testLocalAI_...()`. Try again with ONLY the single Swift function inside ```swift ... ```."
                            used_repair = True
                            continue
                        ok, info = apply_append_test(code)
                    else:
                        sr = extract_search_replace(raw_out)
                        if not sr:
                            detail_msg = "Could not extract <<<SEARCH/===REPLACE/>>>END block"
                            print(f"[{ts()}] {YELLOW}Parse failed: {detail_msg}{RESET}", flush=True)
                            rollback_working_tree()
                            current_prompt = task["prompt"] + "\n\nPrevious attempt failed: follow <<<SEARCH / ===REPLACE / >>>END exactly."
                            used_repair = True
                            continue
                        ok, info = apply_search_replace(task["file"], sr[0], sr[1])

                    if not ok:
                        detail_msg = info
                        print(f"[{ts()}] {YELLOW}Apply failed: {info}{RESET}", flush=True)
                        rollback_working_tree()
                        current_prompt = task["prompt"] + f"\n\nPrevious attempt could not be applied ({info}). Please fix and try again."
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
                        # Extract just compiler/assertion error lines for focused self-repair
                        err_lines = [ln for ln in test_tail.splitlines() if "error:" in ln or "failed" in ln or "XCTAssert" in ln][-12:]
                        err_summary = "\n".join(err_lines) if err_lines else test_tail[-800:]
                        print(f"[{ts()}] {YELLOW}Build/test failed on attempt {attempt}:\n{err_summary}{RESET}", flush=True)
                        rollback_working_tree()
                        if attempt == 1:
                            used_repair = True
                            current_prompt = (
                                task["prompt"]
                                + f"\n\nYour previous attempt failed to compile/pass with these exact errors:\n```\n{err_summary}\n```\nFix every error above and output ONLY the corrected code."
                            )
                        else:
                            detail_msg = err_lines[0] if err_lines else "Build/test failed after repair"

                if succeeded:
                    # Periodic full macOS Xcode audit every N commits
                    if args.xcode_every > 0 and ((accepted + 1) % args.xcode_every == 0):
                        print(f"[{ts()}] {CYAN}Running full Xcode macOS ZigveeGUI regression suite (74+ tests)...{RESET}", flush=True)
                        xc_ok, xc_tail = run_xcode_regression()
                        log_fp.write(f"\n--- Full Xcode regression: ok={xc_ok} ---\n{xc_tail}\n")
                        if not xc_ok:
                            print(f"[{ts()}] {RED}Full Xcode regression FAILED — reverting commit!{RESET}", flush=True)
                            rollback_working_tree()
                            reverted += 1
                            report_rows.append(f"| {iteration} | `{task['id']}` | REVERTED (Xcode) | Xcode suite failed |")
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
                    status_tag = "COMMITTED (after self-repair)" if used_repair else "COMMITTED"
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

                # Write live markdown report after every iteration so progress is always saved
                report_md = [
                    f"# Zigvee Local AI Improvement Loop Report ({stamp})",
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
