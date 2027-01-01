import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import zigvee

/// Regression test suite automatically expanded and verified by `zigvee --autoloop`
/// using local Apple Silicon Metal or remote Raspberry Pi MCP coding models.
final class LocalAILoopTests: XCTestCase {
    func testLoopHarnessBaseline() throws {
        XCTAssertFalse(AppMetadata.appName.isEmpty)
        XCTAssertEqual(LocalRAG.extractTerms("Zigvee SQLite FTS5!"), ["zigvee", "sqlite", "fts5"])
    }

    func testLocalAI_RAGChunkAndSanitizeEdgeCases() throws {
        // 1)
        XCTAssertTrue(LocalRAG.chunkText("   \n\n  ").isEmpty)

        // 2)
        let longText = Array(repeating: "Swift SQLite FTS5 local RAG paragraph.", count: 80).joined(separator: "\n\n")
        let chunks = LocalRAG.chunkText(longText, maxChars: 900, overlap: 140)
        XCTAssert(chunks.count >= 3)
        for chunk in chunks {
            XCTAssertTrue(!chunk.isEmpty)
            XCTAssertTrue(chunk.count <= 900)
        }

        // 3)
        let q = LocalRAG.sanitizeFTS5Query("DROP TABLE; (foo*) AND \"bar\" -- baz!")
        XCTAssert(!q.isEmpty)
        XCTAssertTrue(q.contains("\"foo\""))
        XCTAssertTrue(q.contains("\"bar\""))
        XCTAssertTrue(q.contains("\"baz\""))
        XCTAssertFalse(q.contains(";"))
        XCTAssertFalse(q.contains("("))

        // 4)
        XCTAssertEqual(LocalRAG.sanitizeFTS5Query("!!! ??? ..."), "")
    }

    func testLocalAI_CLIOptimizerAndRAGFlags() throws {
        // Test 1
        let opt1 = try CLIOptions.parse(["zigvee", "--inspect-model", "/tmp/a.gguf", "--json"])
        XCTAssertEqual(opt1.inspectModelPath?.path, "/tmp/a.gguf")
        XCTAssertTrue(opt1.jsonOutput)

        // Test 2
        let opt2 = try CLIOptions.parse(["zigvee", "--optimize-model", "/tmp/a.gguf", "--quantize", "F16", "--prune", "0.25"])
        XCTAssertEqual(opt2.quantizeFormat, "f16")
        XCTAssertEqual(opt2.pruneRatio, Float(0.25), accuracy: 0.0001)

        // Test 3
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "--prune", "0.9"]))

        // Test 4
        let opt4 = try CLIOptions.parse(["zigvee", "--rag-search", "sqlite wal", "--db-stats", "--benchmark-history"])
        XCTAssertEqual(opt4.ragSearchQuery, "sqlite wal")
        XCTAssertTrue(opt4.showDBStats)
        XCTAssertTrue(opt4.showBenchmarkHistory)
    }

    func testLocalAI_QuantMathEdgeCases() throws {
        // Test 1: Quantize and dequantize a block of 32 zeros using quantizeQ8_0
        let zeros = [Float](repeating: 0, count: 32)
        let quantizedZeros = GGMLQuantMath.quantizeQ8_0(zeros)
        XCTAssertEqual(quantizedZeros.count, 34)
        let dequantizedZeros = GGMLQuantMath.dequantizeQ8_0(quantizedZeros, count: 32)
        XCTAssertTrue(dequantizedZeros.allSatisfy { $0.isZero })

        // Test 2: Quantize and dequantize a tricky array with NaN, Inf, -Inf, and 1.0
        let tricky: [Float] = [Float.nan, Float.infinity, -Float.infinity, 1.0]
        let quantizedTricky = GGMLQuantMath.quantizeQ8_0(tricky)
        let dequantizedTricky = GGMLQuantMath.dequantizeQ8_0(quantizedTricky, count: tricky.count)
        XCTAssertTrue(dequantizedTricky.allSatisfy { $0.isFinite })

        // Test 3: Round-trip quantizeF16 and dequantizeF16 with a small set of numbers
        let nums: [Float] = [-1.5, -0.25, 0.0, 2.5]
        let quantizedNums = GGMLQuantMath.quantizeF16(nums)
        let dequantizedNums = GGMLQuantMath.dequantizeF16(quantizedNums, count: nums.count)
        for (a, b) in zip(nums, dequantizedNums) {
            XCTAssertEqual(a, b, accuracy: Float(0.01))
        }

        // Test 4: Prune magnitude with different ratios
        var w: [Float] = [0.1, -0.2, 0.3, -0.4, 0.5, -0.6, 0.7, -0.8]
        let (zeroed0, _) = GGMLQuantMath.pruneMagnitude(&w, ratio: 0.0)
        XCTAssertEqual(zeroed0, 0)
        let (zeroed25, _) = GGMLQuantMath.pruneMagnitude(&w, ratio: 0.25)
        XCTAssertTrue(zeroed25 >= 2)
    }

    func testLocalAI_DesktopValidationAndTags() throws {
        // Test isValidConversationID
        XCTAssertFalse(DesktopApp.isValidConversationID(""))
        XCTAssertFalse(DesktopApp.isValidConversationID("../evil"))
        XCTAssertFalse(DesktopApp.isValidConversationID("has space"))
        XCTAssertFalse(DesktopApp.isValidConversationID(String(repeating: "a", count: 65)))
        XCTAssertTrue(DesktopApp.isValidConversationID("chat-123-ABC"))

        // Test normalizeTags
        let normalizedTags = DesktopApp.normalizeTags([" #Swift ", "swift", "Zigvee#"])
        XCTAssertEqual(normalizedTags, ["Swift", "Zigvee"])

        // Test mcpEndpoints
        if let endpoints = DesktopApp.mcpEndpoints(from: "http://127.0.0.1:8090/") {
            XCTAssertEqual(endpoints.mcpURL.absoluteString, "http://127.0.0.1:8090/mcp")
        } else {
            XCTFail("Expected non-nil MCP endpoints")
        }

        if let _ = DesktopApp.mcpEndpoints(from: "ftp://evil") {
            XCTFail("Expected nil MCP endpoints for invalid URL")
        }
    }

    func testLocalAI_RAGCitationSummaryFormatting() throws {
        // Test with an empty array
        XCTAssertEqual(LocalRAG.formatCitationSummary([]), "")

        // Test with two RAGSearchHit entries
        let hit1 = RAGSearchHit(id: "1", docId: "doc1", sourceType: "source1", sourceId: "source1", title: "Title 1", path: "Path 1", snippet: "Snippet 1", content: "Content 1", score: 0.9, engine: "engine1")
        let hit2 = RAGSearchHit(id: "2", docId: "doc2", sourceType: "source2", sourceId: "source2", title: "Title 2", path: "Path 2", snippet: "Snippet 2", content: "Content 2", score: 0.8, engine: "engine2")
        let formattedString = LocalRAG.formatCitationSummary([hit1, hit2])
        XCTAssertTrue(formattedString.contains("Sources:"))
        XCTAssertTrue(formattedString.contains("[1]"))
        XCTAssertTrue(formattedString.contains("[2]"))
        XCTAssertTrue(formattedString.contains("Title 1"))
        XCTAssertTrue(formattedString.contains("Path 1"))
        XCTAssertTrue(formattedString.contains("Title 2"))
        XCTAssertTrue(formattedString.contains("Path 2"))
    }

    func testLocalAI_MemoryStoreTopicsAndSecurity() throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("zigvee-memory-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = MemoryStore(directory: tmpDir, databaseURL: tmpDir.appendingPathComponent("zigvee.db"))

        // Test 1: Resolve file URL with invalid topic
        XCTAssertThrowsError(try store.resolveFileURL(topic: "../etc/passwd"))
        XCTAssertThrowsError(try store.resolveFileURL(topic: "a/b"))

        // Test 2: Append entry with empty string
        XCTAssertThrowsError(try store.appendEntry(topic: nil, entry: "   "))

        // Test 3: Append 2 entries and verify operations
        let entry1 = "This is a note about Swift."
        let entry2 = "Another note about Swift."
        _ = try store.appendEntry(topic: "Swift Notes", entry: entry1)
        _ = try store.appendEntry(topic: "Swift Notes", entry: entry2)

        let fileURL = try store.resolveFileURL(topic: "Swift Notes")
        XCTAssertEqual(fileURL.lastPathComponent, "swift-notes.md")

        let content = try store.read(topic: "Swift Notes")
        XCTAssertTrue(content.contains(entry1))
        XCTAssertTrue(content.contains(entry2))

        let count = try store.forget(topic: "Swift Notes", matching: "Swift")
        XCTAssertEqual(count, 2)

        try store.deleteFile(topic: "Swift Notes")
        XCTAssertTrue(store.listFiles().isEmpty)
    }

    func testLocalAI_GGUFInspectorRejectsCorruptFiles() throws {
        // A private folder: fixed names in the shared temp folder fail when another user owns them.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Test 1: Inspect a missing file
        XCTAssertThrowsError(try GGUFInspector.inspect(url: tmp.appendingPathComponent("missing.gguf")))

        // Test 2: Inspect a file with invalid content
        let invalidFileURL = tmp.appendingPathComponent("invalid.gguf")
        try! Data("NOT_A_GGUF_FILE".utf8).write(to: invalidFileURL)
        XCTAssertThrowsError(try GGUFInspector.inspect(url: invalidFileURL))

        // Test 3: Inspect a file with incomplete GGUF header
        let corruptFileURL = tmp.appendingPathComponent("corrupt.gguf")
        try! (Data("GGUF".utf8) + Data([99, 0, 0, 0])).write(to: corruptFileURL)
        XCTAssertThrowsError(try GGUFInspector.inspect(url: corruptFileURL))

        // Test 4: Check GGUF type names and file type labels
        XCTAssertEqual(GGUFInspector.ggmlTypeName(0), "F32")
        XCTAssertEqual(GGUFInspector.ggmlTypeName(1), "F16")
        XCTAssertEqual(GGUFInspector.ggmlTypeName(8), "Q8_0")
        XCTAssertEqual(GGUFInspector.fileTypeLabel(15), "MOSTLY_Q4_K_M")
    }

    func testLocalAI_ZigveeDatabaseTableCountsAndCRUD() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ZigveeDBTest-\(UUID().uuidString)")
        try? FileManager.default.removeItem(at: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("test.db")
        let db = try ZigveeDatabase(url: dbURL)

        // Test KV set/get/delete
        try db.setKV(namespace: "test", key: "key1", json: "{\"value\": 1}")
        let value = db.getKV(namespace: "test", key: "key1")
        XCTAssertEqual(value, "{\"value\": 1}")

        try db.deleteKV(namespace: "test", key: "key1")
        let deletedValue = db.getKV(namespace: "test", key: "key1")
        XCTAssertNil(deletedValue)

        // Test API key upsert/get/delete
        try db.upsertAPIKey(provider: "provider1", apiKey: "apiKey1")
        let apiKey = db.getAPIKey(provider: "provider1")
        XCTAssertEqual(apiKey?.apiKey, "apiKey1")

        try db.deleteAPIKey(provider: "provider1")
        let deletedAPIKey = db.getAPIKey(provider: "provider1")
        XCTAssertNil(deletedAPIKey)

        // Test insert 2 conversations
        try db.upsertConversation(id: "c1", title: "Conversation 1", payloadJSON: "{\"content\": \"Hello\"}")
        try db.upsertConversation(id: "c2", title: "Conversation 2", payloadJSON: "{\"content\": \"World\"}")

        let tableCounts = db.tableCounts()
        XCTAssertEqual(tableCounts["conversations"], 2)

        let conversations = db.searchConversations(query: "Conversation", limit: 10)
        XCTAssertEqual(conversations.count, 2)

        // Test delete "c1" and assert table count
        try db.deleteConversation(id: "c1")
        let updatedTableCounts = db.tableCounts()
        XCTAssertEqual(updatedTableCounts["conversations"], 1)

        db.close()
    }

    func testLocalAI_MCPTaskTrackerPersistenceAndRecovery() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-mcp-tracker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dbURL = tmp.appendingPathComponent("test_db.sqlite")
        let db = try ZigveeDatabase(url: dbURL)
        defer { db.close() }
        let tracker = MCPTaskTracker(database: db)

        let id1 = tracker.enqueue(kind: "music", label: "Song", prompt: "pop")
        tracker.finish(id: id1, summary: "Done")

        let id2 = tracker.enqueue(kind: "image", label: "Pic", prompt: "neon")
        tracker.markRunning(id: id2, stage: "Rendering")

        let tracker2 = MCPTaskTracker(database: db)
        let snap = tracker2.snapshot()

        XCTAssertEqual(snap["active_count"] as? Int, 0)
        let recent = snap["recent"] as? [[String: Any]] ?? []
        XCTAssertEqual(recent.count, 2)

        let entry2 = recent.first(where: { ($0["id"] as? String) == id2 })
        XCTAssertEqual(entry2?["status"] as? String, "failed")
    }

    func testLocalAI_LocalTokenSavingsAccounting() throws {
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("test.db")
        defer { try? FileManager.default.removeItem(at: dbURL) }
        let db = try ZigveeDatabase(url: dbURL)

        try db.insertTokenUsage(provider: "local-autoloop", model: "model1", promptTokens: 1_000_000, completionTokens: 100_000)
        try db.insertTokenUsage(provider: "openai", model: "model2", promptTokens: 500_000, completionTokens: 500_000)

        let s = db.localTokenSavingsSummary()

        XCTAssertEqual(s.requests, 1)
        XCTAssertEqual(s.promptTokens, 1_000_000)
        XCTAssertEqual(s.completionTokens, 100_000)
        XCTAssertEqual(s.totalTokens, 1_100_000)
        XCTAssertEqual(s.estimatedUSDSaved, 4.5, accuracy: 0.001)
    }

    func testLocalAI_DatabaseTableCountsCoverage() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("test.db")
        let db = try ZigveeDatabase(url: dbURL)

        try db.setKV(namespace: "ns", key: "k", json: "1")
        try db.upsertMemoryNote(topic: "note.md", content: "hello")
        try db.upsertAutoLoopFeature(id: "f1", title: "Test", category: "feature", status: "proposed")

        let counts = db.tableCounts()

        XCTAssertEqual(counts.count, 25)
        XCTAssertEqual(counts["kv_store"], 1)
        XCTAssertEqual(counts["memory_notes"], 1)
        XCTAssertEqual(counts["autoloop_features"], 1)
        XCTAssertEqual(counts["autoloop_errors"], 0)
        XCTAssertEqual(counts["schema_migrations"], 0)
        XCTAssertEqual(counts["hot_modules"], 0)
        XCTAssertEqual(counts["hot_upgrades"], 0)
        XCTAssertEqual(counts["hot_patches"], 0)
        XCTAssertEqual(counts["jepa_models"], 0)
        XCTAssertEqual(counts["jepa_memories"], 0)
        XCTAssertEqual(counts["jepa_evals"], 0)
        XCTAssertEqual(counts["mcp_users"], 0)
        XCTAssertEqual(counts["mcp_sessions"], 0)
        XCTAssertEqual(counts["conversations"], 0)
    }

    func testLocalAI_ChatTemplateFamilyDetection() throws {
        // Test case 1
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "gemma3", template: nil), .gemma)
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: nil, template: "<start_of_turn>user"), .gemma)

        // Test case 2
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "phi3", template: nil), .phi4)
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: nil, template: "<|system|>hi<|end|>"), .phi4)

        // Test case 3
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "llama", template: "<|start_header_id|>user"), .llama3)

        // Test case 4
        let detectedFamily = ChatTemplateFamily.detect(architecture: "qwen2", template: nil)
        XCTAssertEqual(detectedFamily, .qwenChatML)
        XCTAssertTrue(detectedFamily.usesQwenThinkingPrefill)
        XCTAssertFalse(ChatTemplateFamily.gemma.usesQwenThinkingPrefill)
    }

    func testLocalAI_CLIAutoLoopFlagsParsing() throws {
        // Test case 1
        let args1 = ["zigvee", "--autoloop", "--overnight", "--hours", "4.5", "--max-iterations", "50", "--autoloop-branch", "autoloop/test"]
        let options1 = try CLIOptions.parse(args1)
        XCTAssertEqual(options1.autoloop, true)
        XCTAssertEqual(options1.autoloopOvernight, true)
        XCTAssertEqual(options1.autoloopHours, 4.5)
        XCTAssertEqual(options1.autoloopMaxIterations, 50)
        XCTAssertEqual(options1.autoloopBranch, "autoloop/test")

        // Test case 2
        let args2 = ["zigvee", "--autoloop-report", "--json"]
        let options2 = try CLIOptions.parse(args2)
        XCTAssertEqual(options2.showAutoloopReport, true)
        XCTAssertEqual(options2.jsonOutput, true)
    }

    func testLocalAI_RAGPromptContextBudget() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("test.db")
        let db = try ZigveeDatabase(url: dbURL)

        try db.upsertMemoryNote(topic: "ZigveeMetal", content: "note1.md")
        try db.upsertMemoryNote(topic: "ZigveeMetal", content: "note2.md")

        try LocalRAG.rebuildIndex(database: db, folders: [])

        let promptContext1 = LocalRAG.buildPromptContext(query: "NonExistentTokenXYZ", database: db)
        XCTAssertNil(promptContext1)

        let promptContext2 = LocalRAG.buildPromptContext(query: "ZigveeMetal", database: db, limit: 5, maxChars: 1200)
        XCTAssertNotNil(promptContext2)
        XCTAssertTrue(promptContext2!.contains("Retrieved Local Knowledge"))
        XCTAssertTrue(promptContext2!.contains("ZigveeMetal"))
    }

    func testLocalAI_QwenFormatterEdgeCases() throws {
        // Test case 1
        let plain = QwenChatFormatter.extractToolCalls(from: "Hello Zigvee!")
        XCTAssertEqual(plain.visibleText, "Hello Zigvee!")
        XCTAssertTrue(plain.toolCalls.isEmpty)

        // Test case 2
        let openTag = "<" + "tool_call>"
        let closeTag = "</" + "tool_call>"

        // Test case 3
        let trunc = QwenChatFormatter.extractToolCalls(from: openTag + "<function=read_file>")
        XCTAssertTrue(trunc.toolCalls.isEmpty)
        XCTAssertFalse(trunc.visibleText.contains(openTag))

        // Test case 4
        let valid = QwenChatFormatter.extractToolCalls(from: openTag + "\n<function=list_dir>\n<parameter=path>.</parameter>\n</function>\n" + closeTag)
        XCTAssertEqual(valid.toolCalls.count, 1)
        XCTAssertEqual(valid.toolCalls[0].name, "list_dir")
        XCTAssertTrue(valid.toolCalls[0].arguments.contains("."))
    }

    func testLocalAI_WebServerMimeTypes() throws {
        let htmlURL = URL(fileURLWithPath: "/a/index.html")
        let cssURL = URL(fileURLWithPath: "/a/app.css")
        let jsURL = URL(fileURLWithPath: "/a/app.js")
        let svgURL = URL(fileURLWithPath: "/a/logo.svg")
        let dmgURL = URL(fileURLWithPath: "/a/Zigvee.dmg")
        let jsonURL = URL(fileURLWithPath: "/a/data.json")

        XCTAssertEqual(BuiltInWebServer.mimeType(for: htmlURL).components(separatedBy: ";")[0], "text/html")
        XCTAssertEqual(BuiltInWebServer.mimeType(for: cssURL).components(separatedBy: ";")[0], "text/css")
        XCTAssertEqual(BuiltInWebServer.mimeType(for: jsURL).components(separatedBy: ";")[0], "application/javascript")
        XCTAssertEqual(BuiltInWebServer.mimeType(for: svgURL), "image/svg+xml")
        XCTAssertEqual(BuiltInWebServer.mimeType(for: dmgURL), "application/x-apple-diskimage")
        XCTAssertTrue(BuiltInWebServer.mimeType(for: jsonURL).contains("application/json"))
    }

    func testLocalAI_AutoLoopErrorLoggingDB() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("test.db")
        let db = try ZigveeDatabase(url: dbURL)

        try db.insertAutoLoopError(taskID: "task_a", taskTitle: "Task A", targetFile: "file1.swift", attempt: 1, stage: "swift_test", model: "model1", errorSummary: "Summary1", errorDetail: "Detail1", candidateSnippet: "Snippet1")
        try db.insertAutoLoopError(taskID: "task_a", taskTitle: "Task A", targetFile: "file2.swift", attempt: 2, stage: "swift_test", model: "model2", errorSummary: "Summary2", errorDetail: "Detail2", candidateSnippet: "Snippet2")
        try db.insertAutoLoopError(taskID: "task_b", taskTitle: "Task B", targetFile: "file3.swift", attempt: 1, stage: "apply", model: "model3", errorSummary: "Summary3", errorDetail: "Detail3", candidateSnippet: "Snippet3")

        let errors = db.listAutoLoopErrors(limit: 10, taskID: nil)
        XCTAssertEqual(errors.count, 3)

        let errorsForTaskA = db.listAutoLoopErrors(limit: 10, taskID: "task_a")
        XCTAssertEqual(errorsForTaskA.count, 2)

        let errorCountsByStage = db.autoLoopErrorCountsByStage()
        XCTAssertEqual(errorCountsByStage["swift_test"], 2)
        XCTAssertEqual(errorCountsByStage["apply"], 1)
    }

    func testLocalAI_AutoLoopExtractorsAndANSI() throws {
        // Test AutoLoop.stripANSI
        XCTAssertEqual(AutoLoop.stripANSI("\u{001B}[32mPASS\u{001B}[0m"), "PASS")

        // Test AutoLoop.extractSwiftBlock
        let fence = String(repeating: "`", count: 3)
        let swiftBlock = "Here:\n\(fence)swift\nlet x = 1\n\(fence)"
        XCTAssertEqual(AutoLoop.extractSwiftBlock(swiftBlock), "let x = 1")

        // Test AutoLoop.extractSearchReplace
        if let (search, replace) = AutoLoop.extractSearchReplace("<<<SEARCH\nold\n===REPLACE\nnew\n>>>END") {
            XCTAssertEqual(search, "old")
            XCTAssertEqual(replace, "new")
        } else {
            XCTFail("Expected a non-nil result from extractSearchReplace")
        }

        // Test AutoLoop.numberLines
        let numberLinesOutput = AutoLoop.numberLines("a\nb")
        XCTAssertTrue(numberLinesOutput.contains("1 | a"))
        XCTAssertTrue(numberLinesOutput.contains("2 | b"))
    }

    func testLocalAI_SQLiteStorePasswordHashing() throws {
        // Hash the same password twice
        let h1 = ZigveeCrypto.hashPassword("CorrectHorseBattery1!")
        let h2 = ZigveeCrypto.hashPassword("CorrectHorseBattery1!")

        // Verify that the hashes are different due to random salt
        XCTAssertNotEqual(h1, h2, "Hashes should be different due to random salt")

        // Verify that the password is not stored in plain text
        XCTAssertFalse(h1.contains("CorrectHorseBattery1!"), "Password should not be stored in plain text")

        // Verify that the password verification works correctly
        XCTAssertTrue(ZigveeCrypto.verifyPassword("CorrectHorseBattery1!", storedHash: h1), "Password verification should succeed for correct password")

        // Verify that the password verification fails for incorrect password
        XCTAssertFalse(ZigveeCrypto.verifyPassword("WrongPassword", storedHash: h1), "Password verification should fail for incorrect password")
    }

    func testLocalAI_DesktopOptimizerAndRAGRoutes() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"), memoryStore: MemoryStore(directory: tmp.appendingPathComponent("mem")))
        let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp))
        server.routeHandler = { req, fd, srv in app.handle(request: req, fd: fd, server: srv) }
        try server.start(); defer { server.stop() }

        let base = "http://127.0.0.1:\(server.boundPort)"

        try app.database?.upsertMemoryNote(topic: "loop.md", content: "Swift FTS5 endpoint verified")

        var req = URLRequest(url: URL(string: "\(base)/desktop-api/rag/index")!)
        req.httpMethod = "POST"
        req.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")
        let (_, resp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode ?? 0, 200)

        req = URLRequest(url: URL(string: "\(base)/desktop-api/rag/search?q=FTS5")!)
        req.httpMethod = "GET"
        req.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")
        let (searchData, searchResp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((searchResp as? HTTPURLResponse)?.statusCode ?? 0, 200)
        let searchJSON = try JSONSerialization.jsonObject(with: searchData, options: []) as? [String: Any]
        let count = searchJSON?["count"] as? Int ?? 0
        XCTAssertTrue(count >= 1)

        req = URLRequest(url: URL(string: "\(base)/desktop-api/optimizer/models")!)
        req.httpMethod = "GET"
        req.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")
        let (_, optimizerResp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((optimizerResp as? HTTPURLResponse)?.statusCode ?? 0, 200)
    }

    func testLocalAI_Auto_CLIOptions_C21() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let modelsDir = tmp.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

        let modelFile = modelsDir.appendingPathComponent("model.gguf")
        try "content".write(to: modelFile, atomically: true, encoding: .utf8)

        let messages: [[String: Any]] = [
            ["role": "user", "content": "Hello"],
            ["role": "assistant", "content": "Hi"]
        ]

        // Test listGGUFModels
        let modelURLs = ModelStore.listGGUFModels(in: modelsDir)
        XCTAssertEqual(modelURLs.count, 1)
        XCTAssertEqual(modelURLs[0].resolvingSymlinksInPath(), modelFile.resolvingSymlinksInPath())

        // Test buildSystemMessage
        let systemMessage = ConversationStore.buildSystemMessage(base: "base", toolsEnabled: true)
        XCTAssertEqual(systemMessage["role"] as? String, "system")
        XCTAssertEqual(systemMessage["content"] as? String, "base" + LocalTools.systemAddendum)

        // Test save
        let saveURL = try ConversationStore.save(messages, filename: "test.md", cwd: tmp)
        let savedContent = try String(contentsOf: saveURL, encoding: .utf8)
        XCTAssertTrue(savedContent.contains("## User\n\nHello\n"))
        XCTAssertTrue(savedContent.contains("## Assistant\n\nHi\n"))
    }

    func testLocalAI_Auto_CLIOptions_C12() throws {
        let modelsDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: modelsDir) }

        // Test listGGUFModels with empty directory
        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let emptyModels = ModelStore.listGGUFModels(in: emptyDir)
        XCTAssertEqual(emptyModels, [])

        // Test listGGUFModels with invalid files
        let invalidDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: invalidDir, withIntermediateDirectories: true)
        let invalidFile = invalidDir.appendingPathComponent("test.txt")
        try "test".write(to: invalidFile, atomically: true, encoding: .utf8)
        let invalidModels = ModelStore.listGGUFModels(in: invalidDir)
        XCTAssertEqual(invalidModels, [])

        // Test listGGUFModels with valid GGUF files
        let validDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
        let validFile1 = validDir.appendingPathComponent("model1.gguf")
        try "test".write(to: validFile1, atomically: true, encoding: .utf8)
        let validFile2 = validDir.appendingPathComponent("model2.gguf")
        try "test".write(to: validFile2, atomically: true, encoding: .utf8)
        let validModels = ModelStore.listGGUFModels(in: validDir)
        XCTAssertEqual(validModels.count, 2)
        XCTAssertEqual(validModels[0].lastPathComponent, "model1.gguf")
        XCTAssertEqual(validModels[1].lastPathComponent, "model2.gguf")

        // Test buildSystemMessage with default values
        let systemMessage = ConversationStore.buildSystemMessage(base: "base", toolsEnabled: false)
        XCTAssertEqual(systemMessage["role"] as? String, "system")
        XCTAssertEqual(systemMessage["content"] as? String, "base")

        // Test buildSystemMessage with tools enabled
        let systemMessageWithTools = ConversationStore.buildSystemMessage(base: "base", toolsEnabled: true)
        XCTAssertEqual(systemMessageWithTools["role"] as? String, "system")
        XCTAssertEqual(systemMessageWithTools["content"] as? String, "base" + LocalTools.systemAddendum)

        // Test save with filename
        let messages: [[String: Any]] = [
            ["role": "user", "content": "Hello"],
            ["role": "assistant", "content": "Hi"]
        ]
        let saveURL = try ConversationStore.save(messages, filename: "test.md", cwd: modelsDir)
        let savedContent = try String(contentsOf: saveURL, encoding: .utf8)
        XCTAssertEqual(savedContent, "## User\n\nHello\n\n## Assistant\n\nHi\n")

        // Test save with no filename
        let saveURLNoFilename = try ConversationStore.save(messages, filename: nil, cwd: modelsDir)
        let savedContentNoFilename = try String(contentsOf: saveURLNoFilename, encoding: .utf8)
        XCTAssertNotNil(saveURLNoFilename.lastPathComponent.range(of: #"^chat-\d{8}-\d{6}\.md$"#, options: .regularExpression))
        XCTAssertEqual(savedContentNoFilename, "## User\n\nHello\n\n## Assistant\n\nHi\n")
    }

    func testLocalAI_Auto_SQLiteStore_C13() throws {
        // Test edge cases for ZigveeCrypto.hashPassword
        let emptyPassword = ""
        let invalidPassword = "password\u{00}"
        let boundaryPassword = String(repeating: "a", count: 1_024)
        let unicodePassword = "你好，世界！"

        let emptyHash = ZigveeCrypto.hashPassword(emptyPassword)
        let invalidHash = ZigveeCrypto.hashPassword(invalidPassword)
        let boundaryHash = ZigveeCrypto.hashPassword(boundaryPassword)
        let unicodeHash = ZigveeCrypto.hashPassword(unicodePassword)

        XCTAssertNotEqual(emptyHash, invalidHash, "Empty and invalid passwords should produce different hashes")
        XCTAssertNotEqual(emptyHash, boundaryHash, "Empty and boundary passwords should produce different hashes")
        XCTAssertNotEqual(emptyHash, unicodeHash, "Empty and unicode passwords should produce different hashes")
        XCTAssertNotEqual(invalidHash, boundaryHash, "Invalid and boundary passwords should produce different hashes")
        XCTAssertNotEqual(invalidHash, unicodeHash, "Invalid and unicode passwords should produce different hashes")
        XCTAssertNotEqual(boundaryHash, unicodeHash, "Boundary and unicode passwords should produce different hashes")

        // Test edge cases for ZigveeCrypto.verifyPassword
        let verifiedEmpty = ZigveeCrypto.verifyPassword(emptyPassword, storedHash: emptyHash)
        let verifiedInvalid = ZigveeCrypto.verifyPassword(invalidPassword, storedHash: invalidHash)
        let verifiedBoundary = ZigveeCrypto.verifyPassword(boundaryPassword, storedHash: boundaryHash)
        let verifiedUnicode = ZigveeCrypto.verifyPassword(unicodePassword, storedHash: unicodeHash)

        XCTAssertTrue(verifiedEmpty, "Empty password should verify against its hash")
        XCTAssertTrue(verifiedInvalid, "Invalid password should verify against its hash")
        XCTAssertTrue(verifiedBoundary, "Boundary password should verify against its hash")
        XCTAssertTrue(verifiedUnicode, "Unicode password should verify against its hash")

        // Test edge cases for SQLiteStore.init
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let storeURL = tmpURL.appendingPathComponent("test.db")
        let store = try SQLiteStore(databaseURL: storeURL)
        store.close()
    }

    func testLocalAI_Auto_SQLiteStore_C22() throws {
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dbURL) }
        let store = try SQLiteStore(databaseURL: dbURL)

        // Test upsertUser with empty inputs
        do {
            try store.upsertUser(username: "", password: "")
            XCTFail("Expected error for empty inputs")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "SQLiteStore")
            XCTAssertEqual(error.code, 400)
            XCTAssertEqual(error.userInfo[NSLocalizedDescriptionKey] as? String, "Username and password cannot be empty.")
        }

        // Test upsertUser with boundary values
        try store.upsertUser(username: "a", password: "a", role: "admin")

        // Test upsertUser with Unicode
        try store.upsertUser(username: "user\u{2603}", password: "pass\u{2603}", role: "admin")

        // Test authenticate with boundary values
        let user = "user"
        let password = "pass"
        try store.upsertUser(username: user, password: password)
        XCTAssertEqual(store.authenticate(username: user, password: password), user)

        // Test authenticate with Unicode
        let unicodeUser = "user\u{2603}"
        let unicodePassword = "pass\u{2603}"
        try store.upsertUser(username: unicodeUser, password: unicodePassword)
        XCTAssertEqual(store.authenticate(username: unicodeUser, password: unicodePassword), unicodeUser)
    }

    func testLocalAI_Built_MoreDownloadTypes() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let url = tmp.appendingPathComponent("test.iso")
        try "test".write(to: url, atomically: true, encoding: .utf8)

        let result = (BuiltInWebServer.shouldForceDownload(for: url), BuiltInWebServer.shouldForceDownload(for: URL(fileURLWithPath: "/path/to/test.dmg")), BuiltInWebServer.shouldForceDownload(for: URL(fileURLWithPath: "/path/to/test.unknown")))
        let expected = (true, true, false)

        XCTAssertEqual(result.0, expected.0)
        XCTAssertEqual(result.1, expected.1)
        XCTAssertEqual(result.2, expected.2)
    }

    func testLocalAI_Built_SemicolonAddresses() throws {
        let input1 = "a@b.com; c@d.com"
        let expected1: [String] = ["a@b.com", "c@d.com"]
        let result1 = try XCTUnwrap(WebSuiteAPI.parseAddressList(input1))
        XCTAssertEqual(result1, expected1)

        let input2 = "e@f.com, g@h.com"
        let expected2: [String] = ["e@f.com", "g@h.com"]
        let result2 = try XCTUnwrap(WebSuiteAPI.parseAddressList(input2))
        XCTAssertEqual(result2, expected2)

        let input3 = "i@j.com; k@l.com, m@n.com"
        let expected3: [String] = ["i@j.com", "k@l.com", "m@n.com"]
        let result3 = try XCTUnwrap(WebSuiteAPI.parseAddressList(input3))
        XCTAssertEqual(result3, expected3)
    }

    func testLocalAI_Built_ChannelNameDash() throws {
        let original = "Example Channel Name -"
        let expected = "example-channel-name"
        let result = WebSuiteAPI.slugifyChannel(original)
        XCTAssertEqual(result, expected)

        let normal = "Another Example Channel"
        let expectedNormal = "another-example-channel"
        let resultNormal = WebSuiteAPI.slugifyChannel(normal)
        XCTAssertEqual(resultNormal, expectedNormal)

        let beforeChange = "Before Change -"
        let expectedBeforeChange = "before-change"
        let resultBeforeChange = WebSuiteAPI.slugifyChannel(beforeChange)
        XCTAssertEqual(resultBeforeChange, expectedBeforeChange)
    }

    func testLocalAI_Built_EnsureLimitIsNonNegative() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let db = try ZigveeDatabase(url: tmp.appendingPathComponent("test.db"))

        // Test with a negative limit
        let resultNegative = db.topTablesByRowCount(limit: -10)
        XCTAssertEqual(resultNegative.count, 0, "Result with negative limit should be an empty array")

        // Test with a normal limit
        let resultNormal = db.topTablesByRowCount(limit: 3)
        XCTAssertEqual(resultNormal.count, 3, "Result with normal limit should have 3 elements")

        // Test with a zero limit
        let resultZero = db.topTablesByRowCount(limit: 0)
        XCTAssertEqual(resultZero.count, 0, "Result with zero limit should be an empty array")
    }

    // AUTOLOOP_INSERT_TESTS_HERE

    func testChatMarkdownBlocks() {
        let reply = "## Title\n**Morning Static**\n*(Verse 1)*\n\n- one\n  - two\n3. three\n> quote\n> more\n---\n```swift\nlet a = 1 * 2\n\n# not a heading\n```\nend"
        XCTAssertEqual(ChatMarkdown.blocks(reply), [
            .heading(level: 2, text: "Title"),
            .paragraph("**Morning Static**\n*(Verse 1)*"),
            .item(indent: 0, marker: "•", text: "one"),
            .item(indent: 1, marker: "•", text: "two"),
            .item(indent: 0, marker: "3.", text: "three"),
            .quote("quote\nmore"),
            .rule,
            .code(language: "swift", text: "let a = 1 * 2\n\n# not a heading"),
            .paragraph("end")
        ])
        XCTAssertEqual(ChatMarkdown.blocks("```\nstill streaming"), [.code(language: "", text: "still streaming")])
        XCTAssertEqual(ChatMarkdown.blocks("#hashtag\n-5 degrees"), [.paragraph("#hashtag\n-5 degrees")])
        XCTAssertEqual(ChatMarkdown.blocks(""), [])
        XCTAssertEqual(AutoLoop.stripANSI("\u{1B}[2m  [46 tok]\u{1B}[0m"), "  [46 tok]")
        #if canImport(Darwin)
        XCTAssertEqual(String(ChatMarkdown.inline("**bold** snake_case_name Array<String> 2 * 3\n*(Verse)*").characters), "bold snake_case_name Array<String> 2 * 3\n(Verse)")
        XCTAssertNotNil(ChatMarkdown.inline("[a](https://example.com)").runs.first?.link)
        XCTAssertNil(ChatMarkdown.inline("[a](file:///etc/hosts)").runs.first?.link)
        #endif
    }
}
