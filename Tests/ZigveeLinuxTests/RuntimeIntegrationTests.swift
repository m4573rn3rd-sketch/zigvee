import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import zigvee

/// JEPA + Hot-Swap working through the shared `ZigveeRuntime` in tools, RAG, chat, the desktop backend and the MCP server.
final class RuntimeIntegrationTests: XCTestCase {
    private var tmp: URL!
    private var db: ZigveeDatabase!
    private var hotDir: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-runtime-\(UUID().uuidString)")
        hotDir = tmp.appendingPathComponent("hot")
        db = try ZigveeDatabase.shared(at: tmp.appendingPathComponent("zigvee.db"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func source(_ body: String) -> String {
        """
        import Foundation
        @_cdecl("zigvee_module_invoke")
        public func zigvee_module_invoke(_ a: UnsafePointer<CChar>?, _ p: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
            let action = a.map { String(cString: $0) } ?? ""
            let payload = p.map { String(cString: $0) } ?? ""
            _ = payload
            \(body)
        }
        """
    }

    private func requireCompiler() throws {
        #if os(Windows)
        throw XCTSkip("Hot modules need dlopen")
        #else
        if HotSwapRuntimeInfo.findSwiftc() == nil { throw XCTSkip("swiftc not available") }
        #endif
    }

    func testHotToolIsUsedRestoredAndUnloadedEverywhere() throws {
        try requireCompiler()
        let runtime = ZigveeRuntime.shared(database: db, storageDir: hotDir)
        let store = MemoryStore(directory: tmp.appendingPathComponent("memory"), databaseURL: db.databaseURL)
        XCTAssertEqual(LocalTools.execute(name: "shout", args: [:], memoryStore: store).summary, "unknown tool: shout")

        _ = try runtime.hotSwap.moduleManager.compileAndLoadModule(name: "tool_shout", version: "1.0", swiftSource: source("""
            if action == "describe" { return strdup("{\\"description\\":\\"Shouts\\"}") }
            return strdup("HEY " + payload)
        """))
        let schema = try XCTUnwrap(runtime.hotToolSchemas().first?["function"] as? [String: Any])
        XCTAssertEqual(schema["name"] as? String, "shout")
        XCTAssertEqual(schema["description"] as? String, "Shouts")
        let outcome = LocalTools.execute(name: "shout", args: ["a": 1], memoryStore: store)
        XCTAssertEqual(outcome.result, #"HEY {"a":1}"#)

        // A second manager on the same database stands in for another Zigvee process.
        let other = HotModuleManager(storageDir: hotDir, database: db)
        other.syncFromDatabase()
        XCTAssertEqual(other.syncIssues(), [])
        XCTAssertEqual(other.currentVersion(name: "tool_shout")?.version, "1.0")
        XCTAssertEqual(try other.invokeModule(name: "tool_shout", action: "x", payload: "y")["output"] as? String, "HEY y")

        // A new version reaches it on the next sync; unloading removes it there and deletes the saved row.
        _ = try runtime.hotSwap.moduleManager.compileAndLoadModule(name: "tool_shout", version: "2.0", swiftSource: source(#"return strdup("two")"#))
        other.syncFromDatabase()
        XCTAssertEqual(other.currentVersion(name: "tool_shout")?.version, "2.0")
        _ = try runtime.hotSwap.moduleManager.unloadModule(name: "tool_shout")
        other.syncFromDatabase()
        XCTAssertNil(other.currentVersion(name: "tool_shout"))
        XCTAssertEqual(db.listHotModules()?.count, 0)
        XCTAssertEqual(LocalTools.execute(name: "shout", args: [:], memoryStore: store).summary, "unknown tool: shout")
    }

    func testRestoreRejectsTamperedAndForeignFiles() throws {
        try requireCompiler()
        var manager: HotModuleManager? = HotModuleManager(storageDir: hotDir, database: db)
        _ = try manager?.compileAndLoadModule(name: "good", version: "1", swiftSource: source(#"return strdup("ok")"#))
        manager = nil // graceful shutdown must keep the saved copy
        let row = try XCTUnwrap(db.listHotModules()?.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: row.path))

        func issue(path: String, sha: String) throws -> String {
            try db.upsertHotModule(name: "good", currentVersion: "1", currentPath: path, currentSHA256: sha, oldVersion: "", oldPath: "", stateJSON: "{}")
            let fresh = HotModuleManager(storageDir: hotDir, database: db)
            fresh.syncFromDatabase()
            XCTAssertNil(fresh.currentVersion(name: "good"))
            return try XCTUnwrap(fresh.syncIssues().first)
        }
        XCTAssertTrue(try issue(path: row.path, sha: String(repeating: "0", count: 64)).contains("SHA-256 mismatch"))
        let outside = tmp.appendingPathComponent("outside.dylib")
        try FileManager.default.copyItem(atPath: row.path, toPath: outside.path)
        XCTAssertTrue(try issue(path: outside.path, sha: row.sha256).contains("Unsafe target path"))
        XCTAssertTrue(try issue(path: hotDir.path + "/modules/../../outside.dylib", sha: row.sha256).contains("Unsafe target path"))
    }

    func testChatAndRAGHooks() throws {
        try requireCompiler()
        let runtime = ZigveeRuntime.shared(database: db, storageDir: hotDir)
        for (topic, text) in [("a", "swift swift swift build notes"), ("b", "swift release checklist"), ("c", "swift")] {
            try db.upsertRAGDocument(docId: topic, sourceType: "file", sourceId: topic, title: topic, path: topic, contentHash: topic, chunks: [text])
        }
        let plain = LocalRAG.search(query: "swift", database: db, limit: 3).map(\.docId)
        XCTAssertEqual(Set(plain), ["a", "b", "c"])
        XCTAssertEqual(LocalRAG.search(query: "swift", database: db, limit: 2).count, 2)

        _ = try runtime.hotSwap.moduleManager.compileAndLoadModule(name: "hook_rag", version: "1", swiftSource: source(#"return strdup("{\"order\":[2,2,99,0]}")"#))
        XCTAssertEqual(LocalRAG.search(query: "swift", database: db, limit: 3).map(\.docId), [plain[2], plain[0], plain[1]])

        _ = try runtime.hotSwap.moduleManager.compileAndLoadModule(name: "hook_chat", version: "1", swiftSource: source(#"return strdup("{\"context\":\"from hook\"}")"#))
        XCTAssertEqual(runtime.prepareTurn(prompt: "hi", isRemote: true), "hi\n\nfrom hook")
    }

    func testToolExperienceIsRecalledLocallyButNeverSentToRemoteModels() throws {
        let runtime = ZigveeRuntime.shared(database: db, storageDir: hotDir)
        let prompt = "show the git status of my project"
        XCTAssertEqual(runtime.prepareTurn(prompt: prompt, isRemote: false), prompt)
        runtime.recordTool(prompt: prompt, name: "run_command", args: ["command": "git status"], summary: "exit 0", isError: false)
        let local = runtime.prepareTurn(prompt: prompt, isRemote: false)
        XCTAssertTrue(local.contains("run_command git status worked: exit 0"), local)
        XCTAssertEqual(runtime.prepareTurn(prompt: prompt, isRemote: true), prompt)
        XCTAssertEqual(runtime.prepareTurn(prompt: "bake sourdough bread", isRemote: false), "bake sourdough bread")
        XCTAssertNotNil(runtime.finishTurn(prompt: prompt, reply: "Your git status is clean."))

        runtime.jepaEnabled = false
        XCTAssertEqual(runtime.prepareTurn(prompt: prompt, isRemote: false), prompt)
        XCTAssertNil(runtime.finishTurn(prompt: prompt, reply: "clean"))

        for (url, remote) in [("http://127.0.0.1:1", false), ("http://10.1.2.3", false), ("http://172.20.0.1", false), ("http://172.40.0.1", true),
                              ("https://api.example.com", true), ("http://10.evil.example.com", true)] {
            XCTAssertEqual(ZigveeRuntime.isRemoteEndpoint(URL(string: url)), remote, url)
        }
    }

    func testLearningKeepsWeightsOnlyWhenHeldOutImproves() throws {
        let engine = JEPAEngine(database: db)
        XCTAssertEqual(try engine.learnFromEpisodes()["accepted"] as? Bool, false)
        // A fixed order: a dictionary would store the episodes in a different order on every run.
        let topics: KeyValuePairs = ["git": "commit pushed", "disk": "volume has space", "music": "song rendered", "photo": "picture saved"]
        for i in 0..<5 {
            for (topic, outcome) in topics {
                _ = try engine.storeMemory(state: "\(topic) request number \(i)", action: "run \(topic)", outcome: outcome, reward: 1, tags: ["auto", "tool"])
            }
        }
        let vectors = { self.db.listJEPAMemories(limit: 1).first?["state_vec_json"] as? String }
        let before = vectors()
        let result = try engine.learnFromEpisodes()
        let accepted = try XCTUnwrap(result["accepted"] as? Bool)
        XCTAssertTrue(accepted, "\(result)")
        XCTAssertGreaterThan(try XCTUnwrap(result["margin_after"] as? Double), try XCTUnwrap(result["margin_before"] as? Double))
        XCTAssertNotEqual(vectors(), before, "stored vectors must follow the new encoder")
        XCTAssertEqual(db.jepaTrainingSteps(), result["total_training_steps"] as? Int)

        // Another process's engine picks the new weights up.
        let stale = JEPAEngine(database: nil)
        XCTAssertEqual(stale.statusSnapshot()["training_steps"] as? Int, 0)
        XCTAssertEqual(JEPAEngine(database: db).statusSnapshot()["training_steps"] as? Int, db.jepaTrainingSteps())
        XCTAssertGreaterThan(try XCTUnwrap(engine.expectedReward(state: "git request number 3", tag: "tool")), 0.9)
        XCTAssertNil(engine.expectedReward(state: "git request number 3", tag: "autoloop"))
    }

    func testPruningKeepsHandSavedMemories() throws {
        let engine = JEPAEngine(database: db)
        for i in 0..<6 { _ = try engine.storeMemory(state: "auto \(i)", tags: ["auto", "tool"]) }
        _ = try engine.storeMemory(state: "mine", tags: ["automobile"])
        db.pruneJEPAHistory(autoTag: "auto", keep: 2)
        let states = db.listJEPAMemories().compactMap { $0["state"] as? String }
        XCTAssertEqual(states.count, 3)
        XCTAssertTrue(states.contains("mine"))
    }

    func testDesktopBackendUsesRuntime() throws {
        let runtime = ZigveeRuntime.shared(database: db, storageDir: hotDir)
        let app = DesktopApp(dataDirectory: tmp, memoryStore: MemoryStore(directory: tmp.appendingPathComponent("memory"), databaseURL: db.databaseURL),
                             databaseURL: db.databaseURL)
        let prompt = "list the files in my folder"
        runtime.recordTool(prompt: prompt, name: "list_dir", args: ["path": "docs"], summary: "3 entries", isError: false)
        func lastMessage(_ provider: String) -> String? {
            let body: [String: Any] = ["provider": provider, "messages": [["role": "user", "content": prompt]]]
            let out = app.bodyWithRuntimeContext(body, settings: ["baseURL": "http://127.0.0.1:11434"])
            return (out["messages"] as? [[String: Any]])?.last?["content"] as? String
        }
        XCTAssertEqual(lastMessage("local")?.contains("list_dir docs worked"), true)
        XCTAssertEqual(lastMessage("openai"), prompt)

        let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n\ndata: [DONE]\n\n"
        XCTAssertEqual(DesktopApp.replyText(fromSSE: Data(sse.utf8)), "Hello")

        var statuses: [Int] = []
        let reply: (Int, String, [String: Any]) -> Void = { code, _, _ in statuses.append(code) }
        XCTAssertTrue(app.handleRuntime(method: "GET", segments: ["runtime"], body: nil, headers: [:], reply: reply))
        XCTAssertTrue(app.handleRuntime(method: "POST", segments: ["runtime", "jepa"], body: ["enabled": false], headers: [:], reply: reply))
        XCTAssertTrue(app.handleRuntime(method: "POST", segments: ["runtime", "jepa"], body: ["enabled": false], headers: ["x-zigvee-key": app.sessionKey], reply: reply))
        XCTAssertEqual(statuses, [200, 403, 200])
        XCTAssertFalse(runtime.jepaEnabled)
    }

    func testMCPServerOnlyRunsCodeForTrustedCallers() async throws {
        func run(key: String, headers: [String: String], path: String, body: [String: Any]) async throws -> (Int, String) {
            let server = BuiltInMCPServer(
                config: BuiltInMCPServerConfig(host: "127.0.0.1", port: 0, apiKey: key, serverName: "test", hotStorageDir: hotDir),
                memoryStore: MemoryStore(directory: tmp.appendingPathComponent("memory"), databaseURL: db.databaseURL)
            ) { nil }
            try server.start()
            defer { server.stop() }
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.boundPort)\(path)")!)
            request.httpMethod = "POST"
            headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
        }
        let unload: [String: Any] = ["module": "missing"]
        let foreign = ["Origin": "https://evil.example.com"]
        let local = try await run(key: "", headers: [:], path: "/api/v1/hot/unload", body: unload)
        XCTAssertEqual(local.0, 404)
        let crossSite = try await run(key: "", headers: foreign, path: "/api/v1/hot/unload", body: unload)
        XCTAssertEqual(crossSite.0, 403)
        let viaTool = try await run(key: "", headers: foreign, path: "/api/v1/tools/hot_load_module", body: ["name": "x"])
        XCTAssertEqual(viaTool.0, 403)
        let rpc: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "hot_unload_module", "arguments": unload]]
        let viaRPC = try await run(key: "", headers: foreign, path: "/mcp", body: rpc)
        XCTAssertTrue(viaRPC.1.contains("-32001"), viaRPC.1)
        let keyed = try await run(key: "k", headers: foreign.merging(["Authorization": "Bearer k"]) { a, _ in a }, path: "/api/v1/hot/unload", body: unload)
        XCTAssertEqual(keyed.0, 404)
        let noKey = try await run(key: "k", headers: [:], path: "/api/v1/hot/unload", body: unload)
        XCTAssertEqual(noKey.0, 401)
    }

    // MARK: AutoLoop faults found in recorded overnight errors

    func testAutoLoopShowsRealSignaturesAndTakenNames() throws {
        let code = """
        enum Kind {
            case one, two
        }
        final class Store {
            let url: URL
            private var secret = 1
            private(set) var count = 0
            struct Row {
                let id: Int
            }
            init(url: URL) {
                let local = 1
                self.url = url
            }
            func insert(
                name: String,
                size: Int = max(1, 2)
            ) throws -> Row {
                let row = Row(id: 1)
                return row
            }
            private func hidden() {}
        }
        private enum Internals {
            static func nope() {}
        }
        extension Store {
            static func late() -> Int { 3 }
        }
        """
        XCTAssertEqual(AutoLoop.memberSignatures(in: code), [
            "// Inside enum Kind", "  case one, two", "// Inside final class Store", "  let url: URL", "  private(set) var count",
            "// Inside struct Row", "  let id: Int", "// Inside final class Store", "  init(url: URL)",
            "  func insert(name: String, size: Int = max(1, 2) ) throws -> Row", "// Inside extension Store", "  static func late() -> Int"
        ])
        XCTAssertEqual(AutoLoop.functionNames(in: code), ["hidden", "insert", "late", "nope"])
    }

    func testAutoLoopErrorSummaryIgnoresWarningsAndQuotedSource() {
        let log = """
        A.swift:9:3: warning: result of XCTAssertEqual unused
        487 |         XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode ?? 0, 200)
        488 |
        A.swift:20:5: error: cannot find 'CLIError' in scope
        20 | throw CLIError.bad
        """
        XCTAssertEqual(AutoLoop.extractCompilerErrors(log), "A.swift:20:5: error: cannot find 'CLIError' in scope\n20 | throw CLIError.bad")
    }

    func testAutoLoopLessonsAndRepliesStayHonest() throws {
        XCTAssertNil(AutoLoop.deriveLessonFromError(taskID: "t", errorSummary: "XCTAssertEqual failed: (\"1\") is not equal to (\"2\")"))
        XCTAssertEqual(AutoLoop.deriveLessonFromError(taskID: "t", errorSummary: "error: cannot find 'CLIError' in scope")?.contains("was not found"), true)
        XCTAssertFalse(AutoLoop.recordLesson("Keep `CLIError` declared in scope when editing snippets; do not drop variables used later.", database: db))
        AutoLoop.ensureSeedLessons(database: db)
        XCTAssertEqual(AutoLoop.loadLessons(database: db), AutoLoop.seedLessons)

        XCTAssertGreaterThan(BuiltInMCPServer.upstreamReplyTimeoutSeconds, AutoLoop.remoteReplyTimeoutSeconds)
        XCTAssertFalse(AutoLoop.isCompleteReply("```swift\nfunc a() {"))
        XCTAssertTrue(AutoLoop.isCompleteReply("```swift\nfunc a() {}\n```"))

        let file = tmp.appendingPathComponent("T.swift")
        try "class T {\n\(AutoLoop.insertMarker)\n}\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertFalse(AutoLoop.applyAppendTest(testsURL: file, swiftCode: "func testA() {\n    for i in 0..<2 {\n}").ok)
        XCTAssertTrue(AutoLoop.applyAppendTest(testsURL: file, swiftCode: "func testA() {\n}").ok)
    }

    func testAutoLoopShowsFunctionBodiesAndRejectsProjectDuplicates() throws {
        let code = """
        enum Maths {
            static func double(_ x: Int) -> Int {
                if x == 0 {
                    return 0
                }
                return x * 2
            }
            private static func secret() -> Int {
                42
            }
            static func one() -> Int { 1 }
        }
        private enum Hidden {
            static func nope() -> Int { 0 }
        }
        """
        let shown = AutoLoop.functionExcerpts(in: code, rotation: 0)
        XCTAssertTrue(shown.hasPrefix("// Inside enum Maths\n    static func double(_ x: Int) -> Int {"))
        XCTAssertTrue(shown.contains("return x * 2\n    }\n    static func one() -> Int { 1 }"))
        XCTAssertFalse(shown.contains("secret"))
        XCTAssertFalse(shown.contains("nope"))
        XCTAssertTrue(AutoLoop.functionExcerpts(in: code, rotation: 1).hasPrefix("// Inside enum Maths\n    static func one()"))
        XCTAssertLessThanOrEqual(AutoLoop.functionExcerpts(in: code, rotation: 0, maxCharacters: 90).count, 90)

        let app = tmp.appendingPathComponent("zigvee")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try code.write(to: app.appendingPathComponent("Maths.swift"), atomically: true, encoding: .utf8)
        let target = app.appendingPathComponent("Other.swift")
        try "enum Other {\n}\n".write(to: target, atomically: true, encoding: .utf8)
        let index = AutoLoop.projectFunctionIndex(repoRoot: tmp)
        XCTAssertEqual(index["double"], ["Maths.swift"])
        let duplicate = AutoLoop.applyAppendExtension(fileURL: target, typeName: "Other", swiftCode: "static func double() -> Int { 2 }", projectFunctions: index)
        XCTAssertFalse(duplicate.ok)
        XCTAssertTrue(duplicate.info.contains("Maths.swift"))
        XCTAssertTrue(AutoLoop.applyAppendExtension(fileURL: target, typeName: "Other", swiftCode: "static func triple() -> Int { 3 }", projectFunctions: index).ok)
    }

    func testMemoryLessonMatchesRealBehavior() throws {
        let store = MemoryStore(directory: tmp.appendingPathComponent("notes"))
        XCTAssertEqual(try store.appendEntry(topic: "", entry: "hello").lastPathComponent, "MEMORY.md")
        XCTAssertEqual(store.listFiles().map(\.topic), ["memory"])
        XCTAssertNoThrow(try store.appendEntry(topic: "a-b", entry: "hello"))
        for bad in ["..", "a/b", "a\\b"] { XCTAssertThrowsError(try store.appendEntry(topic: bad, entry: "hello")) }
        XCTAssertTrue(AutoLoop.seedLessons.contains { $0.contains("reports it as `memory`") })
    }

    // MARK: AutoLoop: warnings, requests and lookups

    private func makeRepo(_ files: [String: String]) throws -> URL {
        let repo = tmp.appendingPathComponent("repo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("zigvee"), withIntermediateDirectories: true)
        for (name, text) in files { try text.write(to: repo.appendingPathComponent("zigvee/\(name)"), atomically: true, encoding: .utf8) }
        return repo
    }

    private let clockSource = """
    enum Clock {
        static func label(_ hour: Int) -> String {
            var text = "x"
            if hour > 12 {
                text = "pm"
            }
            return text
        }

        static func formatHour(_ hour: Int, padded: Bool) -> String { "\\(hour)" }
        private static func secret() {}
    }
    """

    func testMemoryKeepsNewestAndSavesFactsOnce() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = MemoryStore(directory: tmp)
        let now = Date()
        _ = try store.appendEntry(entry: "Old fact", date: now - 9 * 86400)
        _ = try store.appendEntry(topic: "alpha", entry: "a", date: now - 5 * 86400)
        _ = try store.appendEntry(topic: "beta", entry: "Likes blue", date: now - 86400)
        XCTAssertEqual(store.listFiles().map(\.name), ["MEMORY.md", "beta.md", "alpha.md"])

        _ = try store.appendEntry(topic: "beta", entry: "likes BLUE")
        XCTAssertEqual(try store.read(topic: "beta").components(separatedBy: "- [").count, 2, "saved once")
        _ = try store.appendEntry(topic: "beta", entry: "Likes blue cheese")
        _ = try store.appendEntry(topic: "beta", entry: "blue")
        XCTAssertEqual(try store.read(topic: "beta").components(separatedBy: "- [").count, 4, "similar facts are still saved")

        _ = try store.appendEntry(entry: "Newest fact")
        let block = try XCTUnwrap(store.systemPromptBlock(maxChars: 30))
        XCTAssertTrue(block.contains("Newest fact") && !block.contains("Old fact"))
        let notice = try XCTUnwrap(block.range(of: "older memory truncated")), fact = try XCTUnwrap(block.range(of: "Newest fact"))
        XCTAssertTrue(notice.lowerBound < fact.lowerBound)
    }

    func testModelListShowsOnlyUsableChatModels() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        for name in ["a.gguf", "a-mmproj-f16.gguf", "big-00001-of-00002.gguf", "big-00002-of-00002.gguf", "notes.txt"] {
            try Data().write(to: tmp.appendingPathComponent(name))
        }
        XCTAssertEqual(ModelStore.listGGUFModels(in: tmp).map(\.lastPathComponent), ["a.gguf", "big-00001-of-00002.gguf"])
    }

    func testSmallDisplayImprovements() {
        XCTAssertEqual(ChatMarkdown.blocks("- [ ] a\n- [x] b\n- c"), [
            .item(indent: 0, marker: "☐", text: "a"), .item(indent: 0, marker: "☑", text: "b"), .item(indent: 0, marker: "•", text: "c")
        ])
        XCTAssertEqual(ChatMarkdown.blocks("## Title ##\n# C#"), [.heading(level: 2, text: "Title"), .heading(level: 1, text: "C#")])
        XCTAssertEqual(ChatMarkdown.blocks("```python title=x\na\n```"), [.code(language: "python", text: "a")])
        XCTAssertEqual(LocalRAG.extractTerms("What is my cat called in Paris?"), ["cat", "called", "paris"])
        XCTAssertEqual(AIMLXMLHelper.decodeEntities("&amp;lt; it&#39;s"), "&lt; it's")
        XCTAssertEqual(DesktopApp.upstreamErrorMessage("<html><body><h1>502 Bad Gateway</h1></body></html>"), "502 Bad Gateway")
        XCTAssertEqual(StudioCatalog.sanitizeFileName("Don't Stop", fallback: "x"), "Dont Stop")
        XCTAssertEqual(MusicModels.progress(log: "[LM-Phase2] Step 9, 1 active, 165 total codes", seconds: 30)?.detail, "30 of 30 seconds planned")
        XCTAssertEqual(GGUFInspector.ggmlTypeName(39), "MXFP4")
        XCTAssertEqual(BuiltInWebServer.mimeType(for: URL(fileURLWithPath: "/a.mp4")), "video/mp4")
    }

    func testSmallImprovementsFromTheLaptopLoop() {
        XCTAssertEqual(HotSwapRuntimeInfo.compareSemVer("V2.0.0", "1.0.0"), 1)
        XCTAssertEqual(HotSwapRuntimeInfo.compareSemVer("v1.2.0", "1.10.0"), -1)
        let refused = DesktopHTTP.Response(data: Data(), status: 401, error: nil)
        XCTAssertEqual(DesktopHTTP.failureText(refused, service: "Gemini"), "Gemini answered HTTP 401. Check your API key in Settings.")
        XCTAssertEqual(ZigveeModelBuilder.getInt(["--steps", "1,000"], "--steps", default: 5), 1000)
        XCTAssertEqual(AIMLXMLHelper.decodeEntities("Tom&nbsp;Smith"), "Tom Smith")
        XCTAssertEqual(DesktopApp.normalizeTags(["my    tag", "my tag"]), ["my tag"])
    }

    func testAutoLoopSelfCheckFindsRepeatedFailures() throws {
        let db = try ZigveeDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db"))
        defer { db.close(); try? FileManager.default.removeItem(at: db.databaseURL) }
        func fail(_ task: String, _ stage: String, _ text: String) throws { try db.insertAutoLoopError(taskID: task, taskTitle: task, stage: stage, errorSummary: text) }
        for task in ["a", "b", "c"] {
            for _ in 0..<2 { try fail(task, "swift_test", "note\nX.swift:1:2: error: 'fd' is inaccessible due to 'private' protection level") }
        }
        for task in ["d", "e", "f", "g"] { try fail(task, "idea", "Idea dropped: Improve Error Handling") }
        for _ in 0..<5 { try fail("h", "swift_test", "X.swift:1: error: T.t : XCTAssertEqual failed: (1)") }

        let found = AutoLoop.selfFindings(db.listAutoLoopErrors(limit: 100), checked: [:])
        XCTAssertEqual(found.map(\.kind), ["private"], "one task failing five times, or dropped ideas, are not a pattern")
        XCTAssertEqual(found.map(\.count), [3])
        XCTAssertTrue(found[0].example.contains("inaccessible") && !found[0].example.contains("note"))
        let checked = Dictionary(uniqueKeysWithValues: found.map { ($0.kind, $0.newestID) })
        XCTAssertTrue(AutoLoop.selfFindings(db.listAutoLoopErrors(limit: 100), checked: checked).isEmpty, "only new failures count again")

        // Every function it may suggest changing exists, fits a task, and is not one of the safety checks.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let own = AutoLoop.changeableFunctions(in: try String(contentsOf: root.appendingPathComponent("zigvee/AutoLoop.swift"), encoding: .utf8))
        for name in AutoLoop.selfCheckKinds.flatMap(\.functions) {
            let code = try XCTUnwrap(own[name], name)
            let prompt = AutoLoop.selfCheckPrompt(found[0], functions: [(name, code)])
            XCTAssertTrue(prompt.contains(name) && prompt.contains("inaccessible"))
            XCTAssertFalse(["parseIdea", "ideaFunctions", "privateUses", "applyReplaceSnippet", "placeholderOrNoOpReason", "proposeIdea"].contains(name))
        }
    }

    func testAutoLoopRemembersFailedTests() throws {
        let now = Date()
        func row(_ id: String, _ status: String, hoursAgo: Double) -> [String: Any] {
            ["id": id, "status": status, "updatedAt": ISO8601DateFormatter().string(from: now.addingTimeInterval(-hoursAgo * 3600))]
        }
        let none = AutoLoop.testHistory([], now: now)
        XCTAssertEqual(none.nextNumber, 1)
        XCTAssertTrue(none.resting.isEmpty)

        let rows = [row("autotest_tools_c4", "reverted", hoursAgo: 2), row("idea_x", "reverted", hoursAgo: 2),
                    row("autotest_tools_c33", "reverted", hoursAgo: 5), row("autotest_webserver_c9", "reverted", hoursAgo: 6),
                    row("autotest_webserver_c8", "committed", hoursAgo: 7), row("autotest_localrag_c6", "reverted", hoursAgo: 30),
                    row("autotest_localrag_c5", "reverted", hoursAgo: 31)]
        let history = AutoLoop.testHistory(rows, now: now)
        XCTAssertEqual(history.nextNumber, 34, "numbers continue after a restart")
        XCTAssertEqual(history.resting, ["tools"], "two failures in a row rest a file for a day")
        XCTAssertTrue(AutoLoop.testHistory(rows, now: now.addingTimeInterval(23 * 3600)).resting.isEmpty)
    }

    func testAutoLoopFifteenImprovements() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        func notFound() -> String {
            do { return try ModelStore.resolveModelPath(modelArg: "zzz", modelsDir: tmp).path } catch { return error.localizedDescription }
        }
        XCTAssertEqual(notFound(), "Model not found: zzz")
        for name in ["m-10.gguf", "m-2.gguf"] { try Data("x".utf8).write(to: tmp.appendingPathComponent(name)) }
        XCTAssertTrue(notFound().contains(". Available: m-"), notFound())
        let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("app"), memoryStore: MemoryStore(directory: tmp.appendingPathComponent("memory")))
        XCTAssertEqual(app.modelFiles(in: tmp, extensions: ["gguf"]).compactMap { $0["file"] as? String }, ["m-2.gguf", "m-10.gguf"])

        XCTAssertEqual(try ConversationStore.save([], filename: "notes", cwd: tmp).lastPathComponent, "notes.md")
        XCTAssertEqual(try ConversationStore.save([], filename: "notes.txt", cwd: tmp).lastPathComponent, "notes.txt")
        let store = MemoryStore(directory: tmp.appendingPathComponent("notes"))
        try store.writeFull(topic: "t", content: "# T\n## Swift\n- likes Swift\n- cat")
        XCTAssertEqual(try store.forget(topic: "t", matching: "swift"), 1)
        XCTAssertTrue(try store.read(topic: "t").contains("## Swift"))

        XCTAssertEqual(DesktopApp.upstreamURL(base: "localhost:11434", path: "models")?.absoluteString, "http://localhost:11434/v1/models")
        XCTAssertEqual(DesktopApp.upstreamURL(base: "api.example.com", path: "models")?.absoluteString, "https://api.example.com/v1/models")
        let file = tmp.appendingPathComponent("f.txt")
        try "a\nb".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(LocalTools.execute(name: "read_file", args: ["path": file.path, "start_line": 9]).summary.hasPrefix("no lines in that range"))
        XCTAssertEqual(LocalTools.execute(name: "write_file", args: ["path": " ", "content": "x"]).summary, "error: no file path was given")
        var config = ZigveeModelConfig()
        config.heads = 0
        XCTAssertThrowsError(try config.validate()) { XCTAssertTrue($0.localizedDescription.contains("heads is 0"), $0.localizedDescription) }
    }

    func testAutoLoopSetupLinesWork() throws {
        // The same lines as `AutoLoop.testObjects`: if one stops compiling, change both.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let db = try ZigveeDatabase(url: tmp.appendingPathComponent("test.db"))
        let store = MemoryStore(directory: tmp.appendingPathComponent("memory"))
        let runtime = ZigveeRuntime(database: db, storageDir: tmp.appendingPathComponent("hot"))
        let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("app"), memoryStore: store)
        XCTAssertEqual(LocalAI.runJEPACommand("on", runtime: runtime), "JEPA on.")
        XCTAssertTrue(app.listConversations().isEmpty)
        let thisFile = try String(contentsOfFile: #filePath, encoding: .utf8)
        for object in AutoLoop.testObjects { XCTAssertTrue(thisFile.contains("        " + object.line + "\n"), object.type) }

        let functions = AutoLoop.projectFunctions(repoRoot: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
        func call(_ owner: String, _ name: String) throws -> String? {
            AutoLoop.testCall(for: try XCTUnwrap(functions.first { $0.owner == owner && $0.name == name }, name))
        }
        let jepa = try XCTUnwrap(try call("LocalAI", "runJEPACommand"))
        XCTAssertTrue(jepa.contains("let db = try") && jepa.contains("let runtime = ") && !jepa.contains("DesktopApp("))
        XCTAssertTrue(try XCTUnwrap(try call("MemoryStore", "forget")).contains("`store.forget(topic:"))
        XCTAssertFalse(try XCTUnwrap(try call("GGUFInspector", "formatByteCount")).contains("Start with"))
        XCTAssertNil(try call("LocalAI", "printInteractiveHelp"), "nothing to check")
        XCTAssertNil(try call("TerminalIO", "readAllPipedStdin"), "no input to give")

        let hints = AutoLoop.repairHints(errors: "error: missing argument for parameter 'database' in call", candidate: "let r = ZigveeRuntime()", functions: functions)
        XCTAssertTrue(hints.first?.contains("ZigveeRuntime(database: db") == true, "\(hints)")
        XCTAssertTrue(AutoLoop.repairHints(errors: "error: extraneous argument label 'values:' in call", candidate: "", functions: []).contains { $0.contains("without the label `values:`") })
    }

    func testAutoLoopTestsWhatItBuilt() throws {
        let repo = try makeRepo(["Clock.swift": clockSource])
        func row(_ id: String, _ status: String, _ function: String) -> [String: Any] {
            ["id": id, "title": "Idea: \(id)", "status": status, "targetFile": "zigvee/Clock.swift", "description": "CHANGE \(function): Pad hours. Now: 7 After: 07"]
        }
        XCTAssertNil(AutoLoop.discoverBuiltTestTask(repoRoot: repo, rows: [row("idea_a", "reverted", "formatHour"), row("idea_b", "committed", "secret")]), "undone or private")
        let built = row("idea_pad_hours", "committed", "formatHour")
        let task = try XCTUnwrap(AutoLoop.discoverBuiltTestTask(repoRoot: repo, rows: [built]))
        XCTAssertEqual(task.id, "autotest_built_pad_hours")
        XCTAssertTrue(task.prompt.contains("testLocalAI_Built_PadHours") && task.prompt.contains("After: 07") && task.prompt.contains("Clock.formatHour("))
        XCTAssertNil(AutoLoop.discoverBuiltTestTask(repoRoot: repo, rows: [["id": task.id, "status": "reverted"], built]), "one try per change")
        var vague = built; vague["description"] = "CHANGE formatHour: Add error handling"
        XCTAssertNil(AutoLoop.discoverBuiltTestTask(repoRoot: repo, rows: [vague]), "no example to check")

        XCTAssertTrue(AutoLoop.sameIdea("Idea: Improve Memory Note Migration", "Improved Memory Notes Migration"))
        XCTAssertFalse(AutoLoop.sameIdea("Idea: Show checkboxes in chat replies", "Sort songs by length"))
        let prompts = Set((0..<5).map { AutoLoop.ideaPrompt(file: "a", functions: [("f", "code")], round: $0) })
        XCTAssertEqual(prompts.count, 5, "each round asks something else")
    }

    func testAutoLoopRefusesPrivateCodeInTests() throws {
        let source = """
        final class Server {
            private var listenFD = -1
            private(set) var port = 0
            private static func helper() {}
            private func send(_ a: Int) {}
            func send(_ a: String) {}
            func stop() { let running = 1; _ = running }
        }
        """
        XCTAssertEqual(AutoLoop.privateMembers(in: source), ["Server": ["listenFD", "helper"]])
        let repo = try makeRepo(["Server.swift": source])
        let test = """
        func testX() throws {
            let server = try Server()
            XCTAssertEqual(server.listenFD, -1) // server.helper
            XCTAssertEqual(server.port, 0)
            server.send("a")
            Server.helper()
            other.listenFD = 2
        }
        """
        XCTAssertEqual(AutoLoop.privateUses(in: test, repoRoot: repo), ["`server.listenFD`", "`Server.helper`"])

        // The real project: a file at rest is skipped, and the prompt names what is off limits.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let first = try XCTUnwrap(AutoLoop.discoverAutonomousTestTask(repoRoot: root, number: 9000, resting: []))
        XCTAssertTrue(first.id.hasPrefix("autotest_webserver_") && first.prompt.contains("must not use them:"), first.id)
        let second = try XCTUnwrap(AutoLoop.discoverAutonomousTestTask(repoRoot: root, number: 9000, resting: ["webserver"]))
        XCTAssertFalse(second.id.hasPrefix("autotest_webserver_"))
    }

    func testByteCountsUseLargeUnits() {
        XCTAssertEqual(GGUFInspector.formatByteCount(1 << 30), "1.00 GB")
        XCTAssertEqual(GGUFInspector.formatByteCount(3 << 39), "1.50 TB")
        XCTAssertEqual(GGUFInspector.formatByteCount(1 << 51), "2.00 PB")
    }

    func testAutoLoopFindsAndReplacesWarnedCode() throws {
        let repo = try makeRepo(["Clock.swift": clockSource])
        let file = repo.appendingPathComponent("zigvee/Clock.swift")
        let log = """
        \(file.path):3:13: warning: mutation of captured var 'text' in concurrently-executing code [#Sendable]
        \(file.path):3:13: warning: mutation of captured var 'text' in concurrently-executing code [#Sendable]
        \(file.path):5:17: warning: something else
        /elsewhere/zigvee/Other.swift:1:1: warning: not ours
        """
        let warnings = AutoLoop.parseWarnings(log, repoRoot: repo)
        XCTAssertEqual(warnings.map(\.line), [3, 5])
        XCTAssertEqual(warnings[0].message, "mutation of captured var 'text' in concurrently-executing code")

        let tasks = AutoLoop.warningTasks(warnings, repoRoot: repo, retiredIDs: [])
        XCTAssertEqual(tasks.count, 1, "both warnings are in one function")
        let original = try XCTUnwrap(tasks.first?.original)
        XCTAssertTrue(original.hasPrefix("    static func label") && original.hasSuffix("\n    }"))
        XCTAssertTrue(tasks[0].prompt.contains("LockedValue"))
        XCTAssertTrue(AutoLoop.warningTasks(warnings, repoRoot: repo, retiredIDs: [warnings[0].id]).isEmpty)

        // The id must not change when the code moves down.
        try ("// note\n" + clockSource).write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(AutoLoop.parseWarnings("\(file.path):4:13: warning: mutation of captured var 'text' in concurrently-executing code", repoRoot: repo).first?.id, warnings[0].id)

        func apply(_ code: String) -> (ok: Bool, info: String) { AutoLoop.applyReplaceSnippet(fileURL: file, original: original, replacement: code) }
        XCTAssertFalse(apply(original).ok, "unchanged")
        XCTAssertFalse(apply("static func other(_ hour: Int) -> String {\n    let text = \"a long enough reply to pass\"\n    return text + text + text + text\n}").ok)
        XCTAssertFalse(apply("static func label(_ hour: Int) -> String { \"\" }").ok, "code left out")
        XCTAssertFalse(apply("static func label(_ hour: Int) -> String {\n    if hour > 12 {\n        return \"pm pm pm pm pm pm pm pm pm pm pm\"\n    return \"am am am am\"\n}").ok, "unbalanced")
        XCTAssertTrue(apply("static func label(_ hour: Int) -> String {\n    if hour > 12 {\n        return \"pm\"\n    }\n    return \"x\" // padding so the length is close to the original\n}").ok)
        let result = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(result.contains("\n    static func label(_ hour: Int) -> String {\n        if hour > 12 {\n            return \"pm\"\n        }\n"))
        XCTAssertTrue(result.contains("static func formatHour"))
    }

    func testAutoLoopLooksUpRealSignatures() throws {
        let repo = try makeRepo(["Clock.swift": clockSource, "Store.swift": "final class Store {\n    func save(name: String) {}\n}\n"])
        let functions = AutoLoop.projectFunctions(repoRoot: repo)
        XCTAssertEqual(functions.map(\.name), ["label", "formatHour", "save"])
        let real = "Clock.formatHour(_ hour: Int, padded: Bool) -> String"
        XCTAssertEqual(AutoLoop.repairHints(errors: "error: cannot find 'formatHour' in scope", candidate: "", functions: functions), ["`formatHour` exists. Use exactly: `\(real)`"])
        XCTAssertEqual(AutoLoop.repairHints(errors: "error: missing argument for parameter 'padded' in call", candidate: "Clock.formatHour(3)", functions: functions), ["Real signature: `\(real)`"])
        XCTAssertTrue(AutoLoop.repairHints(errors: "error: type 'Clock' has no member 'now'", candidate: "", functions: functions).first?.contains(real) == true)
        XCTAssertTrue(functions[2].usage.contains("call it on a `Store` value"))
        XCTAssertEqual(AutoLoop.reusableFunctions(for: "Format the time", functions: functions), [real])
    }

    func testAutoLoopSplitsRequestsAndContinuesAfterFailure() throws {
        let repo = try makeRepo(["Clock.swift": clockSource])
        XCTAssertEqual(Set(AutoLoop.changeableFunctions(in: clockSource).keys), ["label", "formatHour", "secret"])
        let known: Set<String> = ["label", "formatHour"]
        let plan = try XCTUnwrap(AutoLoop.parsePlan("Here you go:\n1. NEW: isNight(hour:) returns true at night\n- `CHANGE label`: use isNight\n", changeable: known))
        XCTAssertEqual(plan, [.init(function: nil, work: "isNight(hour:) returns true at night"), .init(function: "label", work: "use isNight")])
        XCTAssertEqual(AutoLoop.parsePlan("CHANGE label: do it\nNEW: unused() does nothing", changeable: known)?.count, 1, "a new function nothing uses is dropped")
        XCTAssertNil(AutoLoop.parsePlan("CHANGE missing: do it", changeable: known))
        XCTAssertNil(AutoLoop.parsePlan("I cannot help", changeable: known))
        XCTAssertEqual(AutoLoop.fallbackPlan(title: "Fix label for noon", description: "", changeable: known)[0].function, "label")
        XCTAssertEqual(AutoLoop.PlanStep(stored: plan[1].stored), plan[1])

        try db.upsertAutoLoopFeature(id: "req-1", title: "Night", category: "feature", status: "requested", targetFile: "zigvee/Clock.swift")
        try AutoLoop.storePlan(plan, requestID: "req-1", title: "Night", category: "feature", file: "zigvee/Clock.swift", database: db)
        func queued() -> [AutoLoopTask] { AutoLoop.discoverUserRequestedFeatureTasks(repoRoot: repo, database: db, retiredIDs: []) }
        func status(_ id: String) -> String? { db.listAutoLoopFeatures(limit: 50).first { ($0["id"] as? String) == id }?["status"] as? String }
        XCTAssertEqual(queued().map(\.id), ["req-1-s1"], "one step at a time")
        XCTAssertEqual(queued()[0].mode, .appendExtension)

        AutoLoop.finishStep(id: "req-1-s1", committed: true, commitSHA: "abc", detail: "ok", database: db)
        XCTAssertEqual(queued().map(\.id), ["req-1-s2"])
        XCTAssertEqual(queued()[0].mode, .replaceSnippet)
        AutoLoop.finishStep(id: "req-1-s2", committed: false, detail: "broke", database: db)
        XCTAssertEqual(status("req-1"), "reverted")
        XCTAssertTrue(queued().isEmpty)

        XCTAssertTrue(AutoLoop.resumeRequest("req-1", database: db))
        XCTAssertEqual(queued().map(\.id), ["req-1-s2"], "the committed step is not repeated")
        AutoLoop.finishStep(id: "req-1-s2", committed: true, commitSHA: "def", detail: "ok", database: db)
        XCTAssertEqual(status("req-1"), "committed")
        XCTAssertFalse(AutoLoop.resumeRequest("req-2", database: db))
    }

    func testLockedValueSurvivesParallelWrites() {
        let box = LockedValue([Int: Int]())
        DispatchQueue.concurrentPerform(iterations: 200) { i in box.value = [i: i] }
        XCTAssertEqual(box.value.count, 1)
    }

    func testAutoLoopTurnsItsOwnIdeasIntoWork() throws {
        let long = String(repeating: "        print(\"row\")\n", count: 8)
        let source = "enum List {\n    static func show() {\n\(long)    }\n    static func wipe() {\n\(long)        db.delete()\n    }\n    static func tiny() {\n    }\n}\n"
        XCTAssertEqual(AutoLoop.ideaFunctions(in: source, used: [], rotation: 0).map(\.name), ["show"], "risky and trivial functions are skipped")
        XCTAssertTrue(AutoLoop.ideaFunctions(in: source, used: ["show"], rotation: 0).isEmpty)

        let show = [(name: "show", code: "static func show() {\n    print(\"head\")\n    print(\"row\")\n    print(\"row\")\n}")]
        let reply = "**TITLE:** Show row numbers\nFUNCTION: `List.show()`\nFIND: `print(\"head\")`\nREPLACE: `print(\"1. head\")`\nCHANGE: Print the number before each row, for example \"1. row\".\nNOW: row\nAFTER: 1. row\nWHY: Easier to read."
        let idea = try XCTUnwrap(AutoLoop.parseIdea(reply, functions: show, tried: []))
        XCTAssertEqual(idea.title, "Show row numbers")
        XCTAssertEqual(idea.function, "show")
        XCTAssertEqual(idea.why, "Easier to read.")
        XCTAssertNil(AutoLoop.parseIdea(reply, functions: [("other", show[0].code)], tried: []))
        XCTAssertNil(AutoLoop.parseIdea(reply, functions: show, tried: ["Idea: show row numbers"]))
        XCTAssertNil(AutoLoop.parseIdea("TITLE: Tidy up\nFUNCTION: show\nCHANGE: Refactor the loop into a helper function", functions: show, tried: []))
        XCTAssertNil(AutoLoop.parseIdea("TITLE: Real-time Collaboration", functions: show, tried: []))

        XCTAssertTrue(idea.change.hasSuffix("Now: row After: 1. row"), "the user sees the difference before approving")
        XCTAssertNil(AutoLoop.parseIdea(reply.replacingOccurrences(of: "AFTER: 1. row", with: "AFTER: Row"), functions: show, tried: []), "nothing visible changes")
        XCTAssertNil(AutoLoop.parseIdea(reply.replacingOccurrences(of: "NOW: row\n", with: ""), functions: show, tried: []))
        for vague in ["Improved Error Handling for Non-Finite Values", "Handle Empty Results Gracefully", "Add a default case for lines", "Improve Readability of Context"] {
            XCTAssertNil(AutoLoop.parseIdea(reply.replacingOccurrences(of: "Show row numbers", with: vague), functions: show, tried: []), vague)
        }

        for (line, new) in [("print(\"tail\")", "x"), ("print(\"row\")", "x"), ("print(\"head\")", "// gone"), ("print(\"head\")", "print( \"head\" )"), ("print(\"head\")", "if a { print(\"head\")")] {
            XCTAssertFalse(AutoLoop.isExactChange(find: line, replacement: new, code: show[0].code), "\(line) -> \(new)")
        }
        XCTAssertTrue(idea.change.hasPrefix("Replace the line `print(\"head\")` with `print(\"1. head\")`."))
        XCTAssertNil(AutoLoop.parseIdea(reply.replacingOccurrences(of: "FIND:", with: "LINE:"), functions: show, tried: []), "an idea must name the line it changes")

        // Nothing runs before approval.
        let repo = try makeRepo(["List.swift": source])
        try AutoLoop.proposeIdea(idea, id: "idea_x", file: "zigvee/List.swift", database: db)
        XCTAssertEqual(AutoLoop.ideasAwaitingApproval(database: db), 1)
        XCTAssertTrue(AutoLoop.discoverUserRequestedFeatureTasks(repoRoot: repo, database: db, retiredIDs: []).isEmpty)
        try db.updateAutoLoopFeatureStatus(id: "idea_x", status: "requested")
        let row = try XCTUnwrap(db.listAutoLoopFeatures(limit: 5, status: "requested").first)
        let step = AutoLoop.PlanStep(stored: (row["description"] as? String) ?? "")
        XCTAssertEqual(step.function, "show")
        try AutoLoop.storePlan([step], requestID: "idea_x", title: "Idea: Show row numbers", category: "feature", file: "zigvee/List.swift", database: db)
        XCTAssertEqual(AutoLoop.discoverUserRequestedFeatureTasks(repoRoot: repo, database: db, retiredIDs: []).map(\.mode), [.replaceSnippet])

        // Every listed file must exist and offer something to study.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in AutoLoop.ideaFiles {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(AutoLoop.ideaFunctions(in: text, used: [], rotation: 1).isEmpty, file)
        }
    }

    func testAutoLoopRejectsStubsNoOpsBreakingThrowsAndBuildsNewRepairHints() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-guardrails-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let target = tmp.appendingPathComponent("Sample.swift")
        let originalFn = """
            static func compute(_ x: Int) -> Int {
                return x + 1
            }
        """
        try "enum Sample {\n\(originalFn)\n}\n".write(to: target, atomically: true, encoding: .utf8)

        // 1. Placeholder stub in appendExtension is rejected
        let stubRes = AutoLoop.applyAppendExtension(
            fileURL: target,
            typeName: "Sample",
            swiftCode: "static func fake() -> Int {\n    // Placeholder for future work\n    return 0\n}"
        )
        XCTAssertFalse(stubRes.ok)

        // 2. Whitespace-only snippet replacement is rejected
        let wsRes = AutoLoop.applyReplaceSnippet(
            fileURL: target,
            original: originalFn,
            replacement: "    static func compute(_ x: Int) -> Int {\n        return x + 1\n    }"
        )
        XCTAssertFalse(wsRes.ok)

        // 3. No-op `+= ""` replacement is rejected
        let noopRes = AutoLoop.applyReplaceSnippet(
            fileURL: target,
            original: originalFn,
            replacement: "    static func compute(_ x: Int) -> Int {\n        var s = \"\"; s += \"\"\n        return x + 1\n    }"
        )
        XCTAssertFalse(noopRes.ok)

        // 4. Adding `throws` to a non-throwing signature is rejected
        let throwsRes = AutoLoop.applyReplaceSnippet(
            fileURL: target,
            original: originalFn,
            replacement: "    static func compute(_ x: Int) throws -> Int {\n        return x + 2\n    }"
        )
        XCTAssertFalse(throwsRes.ok)

        // 5. New repairHints cover Equatable, private access, and non-Optional binding
        let hints = AutoLoop.repairHints(
            errors: "error: type 'Any' cannot conform to 'Equatable'\nerror: 'canonicalRootURL' is inaccessible due to 'private'\nerror: initializer for conditional binding must have Optional type",
            candidate: "",
            functions: []
        ).joined(separator: "\n")
        XCTAssertTrue(hints.contains("Equatable") || hints.contains("Cast values first"))
        XCTAssertTrue(hints.contains("private"))
        XCTAssertTrue(hints.contains("non-Optional"))

        // 6. Accurate GGUF fileTypeLabel values for modern IQ & BF16 types
        XCTAssertEqual(GGUFInspector.fileTypeLabel(23), "MOSTLY_IQ4_NL")
        XCTAssertEqual(GGUFInspector.fileTypeLabel(28), "MOSTLY_IQ4_XS")
        XCTAssertEqual(GGUFInspector.fileTypeLabel(30), "MOSTLY_BF16")
    }

    func testAutoLoopKeepsOnlyChangesThatDoSomethingAndRunsEveryTestGroup() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Clock.swift")
        let original = "    func link() -> String {\n        // old note\n        return \"http://a\"\n    }"
        try "struct Clock {\n\(original)\n}\n".write(to: file, atomically: true, encoding: .utf8)
        func apply(_ old: String, _ new: String) -> (ok: Bool, info: String) {
            AutoLoop.applyReplaceSnippet(fileURL: file, original: original, replacement: original.replacingOccurrences(of: old, with: new))
        }
        XCTAssertTrue(apply("old note", "new note, same code").info.contains("Only comments"))
        XCTAssertTrue(apply("\"http://a\"", "AutoLoop.timestamp()").info.contains("Do not call `AutoLoop`"))
        XCTAssertTrue(apply("http://a", "http://b").ok, "a // inside a string is code")

        // The hint names the function with the parameter the compiler asked for, not the first one called.
        let functions = [
            AutoLoop.ProjectFunction(name: "writeFull", owner: "MemoryStore", usage: "writeFull(topic: String? = nil, content: String) throws -> URL"),
            AutoLoop.ProjectFunction(name: "forget", owner: "MemoryStore", usage: "forget(topic: String? = nil, matching query: String) throws -> Int")
        ]
        let hints = AutoLoop.repairHints(
            errors: "error: extra argument 'query' in call\nerror: missing argument for parameter 'matching' in call",
            candidate: "try store.writeFull(content: \"a\")\ntry store.forget(query: \"a\")", functions: functions)
        XCTAssertTrue(hints.first?.contains("forget(") ?? false, "\(hints)")

        // A new test file must also be added to the loop's checks.
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let groups = try FileManager.default.contentsOfDirectory(atPath: tests.path).filter { $0.hasSuffix("Tests.swift") }.map { String($0.dropLast(6)) }
        XCTAssertEqual(Set(groups), Set(AutoLoop.testGroups))
    }

    func testAutoLoopStatusIgnoresAStoppedLoop() throws {
        XCTAssertEqual(AutoLoop.loopStatus(database: db).summary, "Not running")
        let now = Date()
        func save(minutesAgo: Double, running: Bool = true) throws {
            let time = ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
            try db.setKV(namespace: "autoloop", key: "live_state", json: "{\"running\":\(running),\"taskTitle\":\"Fix it\",\"updatedAt\":\"\(time)\"}")
        }
        try save(minutesAgo: 5)
        XCTAssertEqual(AutoLoop.loopStatus(database: db, now: now).summary, "Running")
        XCTAssertEqual(AutoLoop.loopStatus(database: db, now: now).task, "Fix it")
        try save(minutesAgo: 600)
        XCTAssertEqual(AutoLoop.loopStatus(database: db, now: now).summary, "Not running", "a killed loop is not running")
        try save(minutesAgo: 0, running: false)
        try db.setKV(namespace: "autoloop", key: "paused", json: "true")
        try db.upsertAutoLoopFeature(id: "a", title: "A", category: "feature", status: "proposed", targetFile: "", description: "", rationale: "")
        let paused = AutoLoop.loopStatus(database: db, now: now)
        XCTAssertEqual(paused.summary, "Paused")
        XCTAssertEqual(paused.waiting, 1)
    }
}
