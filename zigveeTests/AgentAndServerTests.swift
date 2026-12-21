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
}
