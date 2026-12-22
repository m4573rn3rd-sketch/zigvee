import Foundation
import XCTest

final class AgentAndServerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-ai-agent-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        MockSSEURLProtocol.lock.lock()
        MockSSEURLProtocol.handler = nil
        MockSSEURLProtocol.lock.unlock()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - ModelStore

    func testListGGUFModelsIgnoresMmprojAndNonGGUF() throws {
        try Data().write(to: tempDir.appendingPathComponent("Qwen3.5-4B-Q4_K_M.gguf"))
        try Data().write(to: tempDir.appendingPathComponent("alpha.gguf"))
        try Data().write(to: tempDir.appendingPathComponent("mmproj-F16.gguf"))
        try Data().write(to: tempDir.appendingPathComponent("notes.txt"))

        let models = ModelStore.listGGUFModels(in: tempDir)
        XCTAssertEqual(models.map(\.lastPathComponent), ["alpha.gguf", "Qwen3.5-4B-Q4_K_M.gguf"])
    }

    func testResolveModelPathExactPartialAndAmbiguous() throws {
        let qwen = tempDir.appendingPathComponent("Qwen3.5-4B-Q4_K_M.gguf")
        let phi = tempDir.appendingPathComponent("Phi-4-mini-Q4_K_M.gguf")
        try Data().write(to: qwen)
        try Data().write(to: phi)

        // Default picks Qwen3.5-4B-Q4_K_M.gguf when present
        XCTAssertEqual(
            try ModelStore.resolveModelPath(modelArg: nil, modelsDir: tempDir).path,
            qwen.resolvingSymlinksInPath().path
        )

        // Partial case-insensitive match
        XCTAssertEqual(
            try ModelStore.resolveModelPath(modelArg: "phi-4", modelsDir: tempDir).path,
            phi.resolvingSymlinksInPath().path
        )

        // Direct path
        XCTAssertEqual(
            try ModelStore.resolveModelPath(modelArg: phi.path, modelsDir: tempDir).path,
            phi.resolvingSymlinksInPath().path
        )

        // Ambiguous match throws
        XCTAssertThrowsError(try ModelStore.resolveModelPath(modelArg: "Q4_K_M", modelsDir: tempDir)) { err in
            XCTAssertTrue(err.localizedDescription.contains("Ambiguous"))
        }

        // Missing throws
        XCTAssertThrowsError(try ModelStore.resolveModelPath(modelArg: "nonexistent", modelsDir: tempDir))
    }

    // MARK: - ConversationStore & Stats

    func testBuildSystemMessageAddsToolsAddendumOnlyWhenEnabled() {
        let withTools = ConversationStore.buildSystemMessage(base: "Base.", toolsEnabled: true)["content"] as? String ?? ""
        let noTools = ConversationStore.buildSystemMessage(base: "Base.", toolsEnabled: false)["content"] as? String ?? ""
        XCTAssertTrue(withTools.contains("run_command"))
        XCTAssertEqual(noTools, "Base.")
    }

    func testSaveConversationWritesMarkdownWithToolCalls() throws {
        let outFile = tempDir.appendingPathComponent("transcript.md")
        let messages: [[String: Any]] = [
            ["role": "user", "content": "List files"],
            [
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [
                    ["id": "c1", "type": "function", "function": ["name": "list_dir", "arguments": "{\"path\":\".\"}"]]
                ]
            ],
            ["role": "assistant", "content": "Done!"]
        ]

        let saved = try ConversationStore.save(messages, filename: outFile.path)
        let md = try String(contentsOf: saved, encoding: .utf8)
        XCTAssertTrue(md.contains("## User"))
        XCTAssertTrue(md.contains("List files"))
        XCTAssertTrue(md.contains("**Tool calls:**"))
        XCTAssertTrue(md.contains("list_dir"))
        XCTAssertTrue(md.contains("Done!"))
    }

    func testFormatStats() {
        let s = formatStats(timings: [
            "predicted_n": 25,
            "predicted_per_second": 16.4,
            "prompt_n": 100,
            "prompt_per_second": 120.2
        ])
        XCTAssertTrue(s.contains("25 tok @ 16.4 tok/s"))
        XCTAssertTrue(s.contains("prompt 100 tok @ 120 tok/s"))
        XCTAssertEqual(formatStats(timings: nil), "")
    }

    // MARK: - TurnRunner Tool Loop

    func testTurnRunnerExecutesApprovedToolAndFeedsResultBack() async throws {
        var callCount = 0
        MockSSEURLProtocol.handler = { _ in
            callCount += 1
            if callCount == 1 {
                let sse = """
                data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc_1","type":"function","function":{"name":"list_dir","arguments":"{\\"path\\":\\"/tmp\\"}"}}]}}]}

                data: [DONE]

                """
                return (200, Data(sse.utf8))
            } else {
                let sse = """
                data: {"choices":[{"delta":{"content":"Found 2 files."}}]}

                data: [DONE]

                """
                return (200, Data(sse.utf8))
            }
        }

        let client = ChatClient(
            baseURL: URL(string: "http://127.0.0.1:9999")!,
            showThinking: false,
            enableThinking: false,
            enableTools: true,
            session: MockSSEURLProtocol.makeSession()
        )
        var messages: [[String: Any]] = [["role": "user", "content": "List /tmp"]]
        var approved = Set<String>()
        var executedTools: [String] = []

        let (_, interrupted) = try await TurnRunner.runTurnWithTools(
            client: client,
            messages: &messages,
            printPrefix: false,
            autoApproveAll: false,
            approvedTools: &approved,
            confirmHandler: { _, _, _, _ in .allow },
            executeHandler: { name, _ in
                executedTools.append(name)
                return ("{\"entries\":[\"a\",\"b\"]}", "2 entries")
            }
        )

        XCTAssertFalse(interrupted)
        XCTAssertEqual(executedTools, ["list_dir"])
        XCTAssertEqual(callCount, 2)
        // Messages: user -> assistant(tool_call) -> tool(result) -> assistant(final)
        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(messages[2]["role"] as? String, "tool")
        XCTAssertEqual(messages[3]["content"] as? String, "Found 2 files.")
    }

    func testTurnRunnerDoesNotExecuteDeniedToolAndInstructsNoRetry() async throws {
        var callCount = 0
        MockSSEURLProtocol.handler = { _ in
            callCount += 1
            if callCount == 1 {
                let sse = """
                data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc_deny","type":"function","function":{"name":"run_command","arguments":"{\\"command\\":\\"rm -rf /\\"}"}}]}}]}

                data: [DONE]

                """
                return (200, Data(sse.utf8))
            } else {
                let sse = """
                data: {"choices":[{"delta":{"content":"Understood, skipped."}}]}

                data: [DONE]

                """
                return (200, Data(sse.utf8))
            }
        }

        let client = ChatClient(
            baseURL: URL(string: "http://127.0.0.1:9999")!,
            showThinking: false,
            enableThinking: false,
            enableTools: true,
            session: MockSSEURLProtocol.makeSession()
        )
        var messages: [[String: Any]] = [["role": "user", "content": "Do something risky"]]
        var approved = Set<String>()
        var executed = false

        let (_, interrupted) = try await TurnRunner.runTurnWithTools(
            client: client,
            messages: &messages,
            printPrefix: false,
            autoApproveAll: false,
            approvedTools: &approved,
            confirmHandler: { _, _, _, _ in .deny },
            executeHandler: { _, _ in
                executed = true
                return ("{}", "should not run")
            }
        )

        XCTAssertFalse(interrupted)
        XCTAssertFalse(executed)
        let toolContent = messages[2]["content"] as? String ?? ""
        XCTAssertTrue(toolContent.contains("Do not retry"))
        XCTAssertEqual(messages[3]["content"] as? String, "Understood, skipped.")
    }

    // MARK: - Server Reuse Check

    func testFindReusableServerMatchesModelAndHealth() async throws {
        let stateFile = tempDir.appendingPathComponent("server.json")
        let modelA = tempDir.appendingPathComponent("ModelA.gguf")
        let modelB = tempDir.appendingPathComponent("ModelB.gguf")

        let info: [String: Any] = ["pid": 12345, "port": 54321, "model": modelA.path]
        let data = try JSONSerialization.data(withJSONObject: info)
        try data.write(to: stateFile)

        MockSSEURLProtocol.handler = { req in
            if req.url?.path == "/health" {
                return (200, Data("{\"status\":\"ok\"}".utf8))
            }
            return (404, Data())
        }
        let session = MockSSEURLProtocol.makeSession()

        // Same model + healthy -> reuses server
        let reused = await ManagedLlamaServer.findReusableServer(
            for: modelA,
            stateFileURL: stateFile,
            session: session
        )
        XCTAssertEqual(reused?.absoluteString, "http://127.0.0.1:54321")

        // Different model -> does not reuse
        let mismatch = await ManagedLlamaServer.findReusableServer(
            for: modelB,
            stateFileURL: stateFile,
            session: session
        )
        XCTAssertNil(mismatch)

        // Unhealthy -> does not reuse
        MockSSEURLProtocol.handler = { _ in (503, Data()) }
        let unhealthy = await ManagedLlamaServer.findReusableServer(
            for: modelA,
            stateFileURL: stateFile,
            session: session
        )
        XCTAssertNil(unhealthy)
    }

    func testWebServerSQLiteAPIAuthAndCRUD() async throws {
        let dbURL = tempDir.appendingPathComponent("zigvee_test.db")
        let cfg = BuiltInWebServerConfig(
            host: "127.0.0.1",
            port: 0,
            rootDirectory: tempDir,
            databasePath: dbURL,
            apiSeedUser: "testadmin",
            apiSeedPassword: "TestPassword123!"
        )
        let server = BuiltInWebServer(config: cfg)
        try server.start()
        defer { server.stop() }
        let port = server.boundPort

        // 1. /_health reports sqlite: true
        let (hData, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/_health")!)
        let hJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: hData) as? [String: Any])
        XCTAssertEqual(hJSON["sqlite"] as? Bool, true)

        // 2. Unauthenticated POST returns 401
        var unauthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/data/notes")!)
        unauthReq.httpMethod = "POST"
        unauthReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        unauthReq.httpBody = Data(#"{"text":"blocked"}"#.utf8)
        let (_, unauthResp) = try await URLSession.shared.data(for: unauthReq)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. Basic Auth POST succeeds with 201 Created
        let basicToken = Data("testadmin:TestPassword123!".utf8).base64EncodedString()
        var postReq = unauthReq
        postReq.setValue("Basic \(basicToken)", forHTTPHeaderField: "Authorization")
        postReq.httpBody = Data(#"{"text":"stored in sqlite","count":7}"#.utf8)
        let (pData, pResp) = try await URLSession.shared.data(for: postReq)
        XCTAssertEqual((pResp as? HTTPURLResponse)?.statusCode, 201)
        let created = try XCTUnwrap(JSONSerialization.jsonObject(with: pData) as? [String: Any])
        let recID = try XCTUnwrap((created["id"] as? NSNumber)?.int64Value)
        XCTAssertEqual(created["collection"] as? String, "notes")
        XCTAssertEqual(created["created_by"] as? String, "testadmin")

        // 4. Login -> Bearer token -> GET / PUT / Collections / DELETE
        var loginReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/auth/login")!)
        loginReq.httpMethod = "POST"
        loginReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        loginReq.httpBody = Data(#"{"username":"testadmin","password":"TestPassword123!"}"#.utf8)
        let (lData, lResp) = try await URLSession.shared.data(for: loginReq)
        XCTAssertEqual((lResp as? HTTPURLResponse)?.statusCode, 200)
        let bearer = try XCTUnwrap((try JSONSerialization.jsonObject(with: lData) as? [String: Any])?["token"] as? String)

        var colReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/collections")!)
        colReq.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let (cData, cResp) = try await URLSession.shared.data(for: colReq)
        XCTAssertEqual((cResp as? HTTPURLResponse)?.statusCode, 200)
        let cols = try XCTUnwrap((try JSONSerialization.jsonObject(with: cData) as? [String: Any])?["collections"] as? [[String: Any]])
        XCTAssertEqual(cols.first?["name"] as? String, "notes")
        XCTAssertEqual(cols.first?["count"] as? Int, 1)

        var putReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/data/notes/\(recID)")!)
        putReq.httpMethod = "PUT"
        putReq.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        putReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        putReq.httpBody = Data(#"{"text":"updated","count":8}"#.utf8)
        let (uData, uResp) = try await URLSession.shared.data(for: putReq)
        XCTAssertEqual((uResp as? HTTPURLResponse)?.statusCode, 200)
        let uJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: uData) as? [String: Any])
        XCTAssertEqual((uJSON["data"] as? [String: Any])?["count"] as? Int, 8)

        var delReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/data/notes/\(recID)")!)
        delReq.httpMethod = "DELETE"
        delReq.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let (_, dResp) = try await URLSession.shared.data(for: delReq)
        XCTAssertEqual((dResp as? HTTPURLResponse)?.statusCode, 200)

        // Password-protected /api-docs.html requires auth
        try "<!doctype html><html><body><h1>Protected API Docs</h1></body></html>"
            .write(to: tempDir.appendingPathComponent("api-docs.html"), atomically: true, encoding: .utf8)
        let (_, docsUnauthResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/api-docs")!)
        XCTAssertEqual((docsUnauthResp as? HTTPURLResponse)?.statusCode, 401)
        var docsAuthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api-docs.html")!)
        docsAuthReq.setValue("Basic \(basicToken)", forHTTPHeaderField: "Authorization")
        let (docsData, docsAuthResp) = try await URLSession.shared.data(for: docsAuthReq)
        XCTAssertEqual((docsAuthResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(data: docsData, encoding: .utf8)?.contains("Protected API Docs") == true)

        // Stop server (flushes WAL) and verify password is hashed (PBKDF2) and not plaintext in SQLite file
        server.stop()
        let dbText = String(decoding: try Data(contentsOf: dbURL), as: UTF8.self)
        XCTAssertFalse(dbText.contains("TestPassword123!"))
        XCTAssertTrue(dbText.contains("pbkdf2_sha256$"))
    }
}
