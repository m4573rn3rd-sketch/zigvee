import Foundation
import XCTest

final class MemoryStoreTests: XCTestCase {
    private var tempDir: URL!
    private var store: MemoryStore!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-ai-memory-tests-\(UUID().uuidString)")
        store = MemoryStore(directory: tempDir)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func decodeJSON(_ text: String) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testAppendCreatesMemoryMarkdownAndTopicFiles() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_766_200_000) // deterministic date
        let mainURL = try store.appendEntry(topic: nil, entry: "User name is Brandon.", date: fixedDate)
        XCTAssertEqual(mainURL.lastPathComponent, "MEMORY.md")

        let topicURL = try store.appendEntry(topic: "Mac Setup", entry: "Uses Apple Silicon Mac with Metal.", date: fixedDate)
        XCTAssertEqual(topicURL.lastPathComponent, "mac-setup.md")

        let mainText = try store.read(topic: nil)
        XCTAssertTrue(mainText.hasPrefix("# Zigvee Memory\n\n"))
        XCTAssertTrue(mainText.contains("User name is Brandon."))

        let topicText = try store.read(topic: "mac-setup")
        XCTAssertTrue(topicText.hasPrefix("# Mac Setup\n\n"))
        XCTAssertTrue(topicText.contains("Uses Apple Silicon Mac with Metal."))

        let files = store.listFiles()
        XCTAssertEqual(files.map(\.name), ["MEMORY.md", "mac-setup.md"])
    }

    func testResolveFileURLBlocksPathTraversal() {
        XCTAssertThrowsError(try store.resolveFileURL(topic: "../secret"))
        XCTAssertThrowsError(try store.resolveFileURL(topic: "sub/nested"))
        XCTAssertThrowsError(try store.resolveFileURL(topic: "..\\windows"))
        XCTAssertThrowsError(try store.resolveFileURL(topic: "///"))
    }

    func testForgetRemovesMatchingLinesPreservingHeading() throws {
        _ = try store.appendEntry(topic: nil, entry: "Favorite color is blue.")
        _ = try store.appendEntry(topic: nil, entry: "Uses Xcode for Swift.")

        let removed = try store.forget(topic: nil, matching: "blue")
        XCTAssertEqual(removed, 1)

        let remaining = try store.read(topic: nil)
        XCTAssertTrue(remaining.hasPrefix("# Zigvee Memory"))
        XCTAssertFalse(remaining.contains("blue"))
        XCTAssertTrue(remaining.contains("Uses Xcode for Swift."))
    }

    func testSystemPromptBlockInjectsMemoryAndRespectsMaxChars() throws {
        _ = try store.appendEntry(topic: nil, entry: "Prefers Swift over Python.")
        _ = try store.appendEntry(topic: "projects", entry: "Building zigvee and MOPy Fish.")

        let msg = ConversationStore.buildSystemMessage(base: "Base.", toolsEnabled: true, memoryStore: store)
        let content = try XCTUnwrap(msg["content"] as? String)
        XCTAssertTrue(content.contains("Persistent User Memory"))
        XCTAssertTrue(content.contains("Prefers Swift over Python."))
        XCTAssertTrue(content.contains("projects"))

        // Truncation guard for small context windows
        let longText = String(repeating: "a", count: 4000)
        _ = try store.writeFull(topic: nil, content: "# Zigvee Memory\n\n\(longText)")
        let shortBlock = try XCTUnwrap(store.systemPromptBlock(maxChars: 200))
        XCTAssertTrue(shortBlock.contains("memory truncated"))
    }

    func testLocalToolsMemoryWorkflow() throws {
        let (saveRes, saveSummary) = LocalTools.execute(
            name: "save_memory",
            args: ["entry": "GitHub user is m4573rn3rd-sketch.", "topic": "github"],
            memoryStore: store
        )
        let saveObj = try decodeJSON(saveRes)
        XCTAssertEqual(saveObj["ok"] as? Bool, true)
        XCTAssertEqual(saveObj["file"] as? String, "github.md")
        XCTAssertTrue(saveSummary.contains("github.md"))

        let (listRes, _) = LocalTools.execute(name: "list_memories", args: [:], memoryStore: store)
        let listObj = try decodeJSON(listRes)
        let files = try XCTUnwrap(listObj["files"] as? [[String: Any]])
        XCTAssertEqual(files.count, 1)

        let (readRes, _) = LocalTools.execute(name: "read_memory", args: ["topic": "github"], memoryStore: store)
        let readObj = try decodeJSON(readRes)
        XCTAssertTrue((readObj["content"] as? String)?.contains("m4573rn3rd-sketch") == true)

        let (forgetRes, _) = LocalTools.execute(
            name: "forget_memory",
            args: ["topic": "github", "query": "m4573rn3rd"],
            memoryStore: store
        )
        let forgetObj = try decodeJSON(forgetRes)
        XCTAssertEqual(forgetObj["removed_lines"] as? Int, 1)

        // Placeholder memory entries are rejected and missing memory files return empty content cleanly
        let (phRes, _) = LocalTools.execute(
            name: "save_memory",
            args: ["entry": "Your detailed entry here."],
            memoryStore: store
        )
        let phObj = try decodeJSON(phRes)
        XCTAssertNotNil(phObj["error"])

        let (missingRes, _) = LocalTools.execute(
            name: "read_memory",
            args: ["topic": "nonexistent"],
            memoryStore: store
        )
        let missingObj = try decodeJSON(missingRes)
        XCTAssertEqual(missingObj["content"] as? String, "")
        XCTAssertNil(missingObj["error"])
    }

    func testChatHistorySessionsToolLogAndImportExport() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        let historyStore = ChatHistoryStore(directory: historyDir)

        // 1. Session upsert & delete
        let messages = [
            PersistedChatMessage(role: .user, content: "Hello Local AI"),
            PersistedChatMessage(role: .assistant, content: "Hi! How can I help?", thinking: "Greet warmly."),
            PersistedChatMessage(role: .tool, content: "Saved memory to MEMORY.md", toolName: "save_memory")
        ]
        let session = SavedChatSession(title: "Greeting Chat", modelName: "Qwen3.5-4B-Q4_K_M.gguf", messages: messages)
        let afterUpsert = historyStore.upsertSession(session)
        XCTAssertEqual(afterUpsert.sessions.count, 1)
        XCTAssertEqual(afterUpsert.sessions.first?.title, "Greeting Chat")
        XCTAssertEqual(afterUpsert.sessions.first?.messages.count, 3)

        // 2. Tool execution history append & clear
        let rec = ToolExecutionRecord(
            toolName: "save_memory",
            preview: "entry=\"Likes Swift\"",
            status: "Auto-approved",
            summary: "Saved memory to MEMORY.md"
        )
        let afterTool = historyStore.appendToolRecord(rec)
        XCTAssertEqual(afterTool.toolRecords.count, 1)
        XCTAssertEqual(afterTool.toolRecords.first?.toolName, "save_memory")

        let afterClearTools = historyStore.clearToolRecords()
        XCTAssertTrue(afterClearTools.toolRecords.isEmpty)

        // 3. Delete session
        let afterDelete = historyStore.deleteSession(id: session.id)
        XCTAssertTrue(afterDelete.sessions.isEmpty)

        // 4. JSON export & import round-trip
        let jsonData = try ChatHistoryStore.exportJSON(
            messages: messages,
            modelName: "Qwen3.5-4B-Q4_K_M.gguf",
            title: "Exported JSON Session"
        )
        let jsonURL = tempDir.appendingPathComponent("chat.json")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try jsonData.write(to: jsonURL)
        let importedJSON = try ChatHistoryStore.importMessages(from: jsonURL)
        XCTAssertEqual(importedJSON.title, "Exported JSON Session")
        XCTAssertEqual(importedJSON.messages.count, 3)
        XCTAssertEqual(importedJSON.messages[0].role, .user)
        XCTAssertEqual(importedJSON.messages[1].thinking, "Greet warmly.")
        XCTAssertEqual(importedJSON.messages[2].toolName, "save_memory")

        // 5. Markdown export & import round-trip
        let mdText = ChatHistoryStore.exportMarkdown(messages: messages, modelName: "Qwen3.5-4B-Q4_K_M.gguf")
        XCTAssertTrue(mdText.contains("## User"))
        XCTAssertTrue(mdText.contains("## Assistant"))
        XCTAssertTrue(mdText.contains("## Tool (`save_memory`)"))

        let mdURL = tempDir.appendingPathComponent("chat.md")
        try mdText.write(to: mdURL, atomically: true, encoding: .utf8)
        let importedMD = try ChatHistoryStore.importMessages(from: mdURL)
        XCTAssertEqual(importedMD.title, "chat")
        XCTAssertEqual(importedMD.messages.count, 3)
        XCTAssertEqual(importedMD.messages[0].role, .user)
        XCTAssertEqual(importedMD.messages[0].content, "Hello Local AI")
        XCTAssertEqual(importedMD.messages[1].role, .assistant)
        XCTAssertTrue(importedMD.messages[1].content.contains("Hi! How can I help?"))
        XCTAssertEqual(importedMD.messages[2].role, .tool)
        XCTAssertEqual(importedMD.messages[2].toolName, "save_memory")
    }

    @MainActor
    func testVoiceSpeechSanitizerAndSentenceBuffer() {
        let raw = """
        <think>Internal reasoning here.</think>
        ## Answer
        **Hello** [Brandon](https://example.com)! Check `main.swift` below:
        ```swift
        let x = 42
        ```
        - All set.
        """
        let cleaned = VoiceController.sanitizeForSpeech(raw)
        XCTAssertFalse(cleaned.contains("Internal reasoning"))
        XCTAssertFalse(cleaned.contains("**"))
        XCTAssertFalse(cleaned.contains("https://example.com"))
        XCTAssertFalse(cleaned.contains("let x = 42"))
        XCTAssertTrue(cleaned.contains("Hello Brandon!"))
        XCTAssertTrue(cleaned.contains("code snippet omitted"))
        XCTAssertTrue(cleaned.contains("All set."))

        var buffer = SpeechSentenceBuffer()
        XCTAssertEqual(buffer.append("Hello there, "), [])
        let first = buffer.append("welcome back! Next ")
        XCTAssertEqual(first, ["Hello there, welcome back!"])
        XCTAssertEqual(buffer.append("is ```swift\nlet a = 1"), [])
        XCTAssertEqual(buffer.append("\n``` done."), [])
        let tail = buffer.flush()
        XCTAssertEqual(tail, "Next is (code snippet omitted) done.")
    }

    @MainActor
    func testExternalAPISettingsAndPayloadBuilders() throws {
        let keyURL = tempDir.appendingPathComponent("api_keys.json")
        let apiStore = ExternalAPISettingsStore(storageURL: keyURL)
        apiStore.geminiKey = "AIza-test-key"
        apiStore.openaiKey = "sk-test-key"
        apiStore.claudeKey = "sk-ant-test-key"
        apiStore.geminiModel = "gemini-2.5-pro"
        apiStore.save()

        // Verify persistence & 0600 owner-only permissions on zigvee.db
        let attrs = try FileManager.default.attributesOfItem(atPath: apiStore.databaseURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let reloaded = ExternalAPISettingsStore(storageURL: keyURL)
        XCTAssertEqual(reloaded.apiKey(for: .gemini), "AIza-test-key")
        XCTAssertEqual(reloaded.apiKey(for: .openai), "sk-test-key")
        XCTAssertEqual(reloaded.apiKey(for: .claude), "sk-ant-test-key")
        XCTAssertEqual(reloaded.modelName(for: .gemini), "gemini-2.5-pro")

        reloaded.clearKey(for: .openai)
        XCTAssertFalse(reloaded.hasKey(for: .openai))

        let sampleMessages: [[String: Any]] = [
            ["role": "system", "content": "Be concise."],
            ["role": "user", "content": "List files."],
            [
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [[
                    "id": "call_1",
                    "type": "function",
                    "function": ["name": "list_dir", "arguments": "{\"path\":\".\"}"]
                ]]
            ],
            ["role": "tool", "tool_call_id": "call_1", "content": "{\"entries\":[\"a.txt\"]}"]
        ]

        // OpenAI payload (standard & reasoning model)
        let oai = ExternalAPIClient.buildOpenAIPayload(
            model: "gpt-4o-mini",
            messages: sampleMessages,
            tools: LocalTools.schema,
            temperature: 0.7,
            maxTokens: 1024
        )
        XCTAssertEqual(oai["model"] as? String, "gpt-4o-mini")
        XCTAssertEqual(oai["stream"] as? Bool, true)
        XCTAssertEqual(oai["max_tokens"] as? Int, 1024)
        XCTAssertNotNil(oai["tools"])

        let o4 = ExternalAPIClient.buildOpenAIPayload(
            model: "o4-mini",
            messages: sampleMessages,
            tools: nil,
            temperature: 0.7,
            maxTokens: 1024
        )
        XCTAssertEqual(o4["max_completion_tokens"] as? Int, 1024)
        XCTAssertNil(o4["temperature"])

        // Gemini payload
        let gem = ExternalAPIClient.buildGeminiPayload(
            messages: sampleMessages,
            tools: LocalTools.schema,
            temperature: 0.5,
            maxTokens: 1024
        )
        XCTAssertNotNil(gem["systemInstruction"])
        let gemContents = try XCTUnwrap(gem["contents"] as? [[String: Any]])
        XCTAssertEqual(gemContents.count, 3) // user, model(functionCall), user(functionResponse)
        XCTAssertEqual(gemContents[1]["role"] as? String, "model")
        let gemTools = try XCTUnwrap(gem["tools"] as? [[String: Any]])
        XCTAssertNotNil(gemTools.first?["functionDeclarations"])

        // Anthropic Claude payload
        let claude = ExternalAPIClient.buildAnthropicPayload(
            model: "claude-sonnet-4-20250514",
            messages: sampleMessages,
            tools: LocalTools.schema,
            temperature: 0.5,
            maxTokens: 1024
        )
        XCTAssertEqual(claude["system"] as? String, "Be concise.")
        XCTAssertEqual(claude["stream"] as? Bool, true)
        let claudeMsgs = try XCTUnwrap(claude["messages"] as? [[String: Any]])
        XCTAssertEqual(claudeMsgs.count, 3)
        let claudeTools = try XCTUnwrap(claude["tools"] as? [[String: Any]])
        XCTAssertNotNil(claudeTools.first?["input_schema"])
    }

    func testConversationFoldersSortingPinningAndLegacyDecode() throws {
        let dir = tempDir.appendingPathComponent("folder-history")
        let hStore = ChatHistoryStore(directory: dir)

        // 1. Legacy history.json without `folders`, `folderID`, `isPinned`, `hasCustomTitle` still decodes cleanly
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacyJSON = """
        {
          "sessions": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "title": "Legacy Chat",
              "createdAt": 1000,
              "updatedAt": 1000,
              "modelName": "Qwen3.5-4B-Q4_K_M.gguf",
              "messages": [{ "role": "user", "content": "Old note" }]
            }
          ],
          "toolRecords": []
        }
        """
        try legacyJSON.write(to: dir.appendingPathComponent("history.json"), atomically: true, encoding: .utf8)
        let loadedLegacy = hStore.loadArchive()
        XCTAssertEqual(loadedLegacy.sessions.count, 1)
        XCTAssertTrue(loadedLegacy.folders.isEmpty)
        XCTAssertNil(loadedLegacy.sessions.first?.folderID)
        XCTAssertEqual(loadedLegacy.sessions.first?.isPinned, false)

        // 2. Folder creation, rename, move, custom title preservation, and pinning
        let (workFolder, _) = hStore.createFolder(name: "Work", icon: "briefcase")
        let s1 = SavedChatSession(
            title: "Beta Thread",
            createdAt: Date(timeIntervalSince1970: 2000),
            updatedAt: Date(timeIntervalSince1970: 2000),
            modelName: "Gemini",
            messages: [
                PersistedChatMessage(role: .user, content: "Swift notes"),
                PersistedChatMessage(role: .assistant, content: "Sure!")
            ],
            folderID: workFolder.id
        )
        let s2 = SavedChatSession(
            title: "Alpha Thread",
            createdAt: Date(timeIntervalSince1970: 3000),
            updatedAt: Date(timeIntervalSince1970: 3000),
            modelName: "Claude",
            messages: [PersistedChatMessage(role: .user, content: "Hi")],
            folderID: workFolder.id
        )
        _ = hStore.upsertSession(s1)
        _ = hStore.upsertSession(s2)

        // Rename s1 & verify upsertSession preserves the custom title & folder
        _ = hStore.renameSession(id: s1.id, title: "Zeta Custom")
        var updatedS1 = s1
        updatedS1.title = "Auto-generated overwrite attempt"
        updatedS1.folderID = nil
        let afterUpsert = hStore.upsertSession(updatedS1)
        let persistedS1 = try XCTUnwrap(afterUpsert.sessions.first(where: { $0.id == s1.id }))
        XCTAssertEqual(persistedS1.title, "Zeta Custom")
        XCTAssertEqual(persistedS1.folderID, workFolder.id)

        // Filter to Work folder & test sort orders
        let workNewest = ChatHistoryStore.filteredAndSortedSessions(afterUpsert.sessions, filter: .folder(workFolder.id), searchQuery: "", sortOrder: .newest)
        XCTAssertEqual(workNewest.map(\.title), ["Alpha Thread", "Zeta Custom"])

        let workAZ = ChatHistoryStore.filteredAndSortedSessions(afterUpsert.sessions, filter: .folder(workFolder.id), searchQuery: "", sortOrder: .titleAZ)
        XCTAssertEqual(workAZ.map(\.title), ["Alpha Thread", "Zeta Custom"])

        let workMostMsgs = ChatHistoryStore.filteredAndSortedSessions(afterUpsert.sessions, filter: .folder(workFolder.id), searchQuery: "", sortOrder: .mostMessages)
        XCTAssertEqual(workMostMsgs.map(\.title), ["Zeta Custom", "Alpha Thread"])

        // Pin Zeta Custom -> stays first even under Title A-Z
        let afterPin = hStore.togglePinSession(id: s1.id)
        let pinnedAZ = ChatHistoryStore.filteredAndSortedSessions(afterPin.sessions, filter: .folder(workFolder.id), searchQuery: "", sortOrder: .titleAZ)
        XCTAssertEqual(pinnedAZ.map(\.title), ["Zeta Custom", "Alpha Thread"])

        // Search inside message body
        let searchHit = ChatHistoryStore.filteredAndSortedSessions(afterPin.sessions, filter: .all, searchQuery: "swift", sortOrder: .newest)
        XCTAssertEqual(searchHit.map(\.id), [s1.id])

        // Deleting folder preserves sessions as Unfiled
        let afterDeleteFolder = hStore.deleteFolder(id: workFolder.id)
        XCTAssertTrue(afterDeleteFolder.folders.isEmpty)
        XCTAssertEqual(afterDeleteFolder.sessions.count, 3)
        XCTAssertTrue(afterDeleteFolder.sessions.allSatisfy { $0.folderID == nil })
    }

    func testFileAttachmentsAndMultimodalPayloads() throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // 1. Text / Swift file attachment
        let codeURL = tempDir.appendingPathComponent("sample.swift")
        try "let answer = 42\n".write(to: codeURL, atomically: true, encoding: .utf8)
        let codeAtt = try ChatAttachment.load(from: codeURL)
        XCTAssertFalse(codeAtt.isImage)
        XCTAssertEqual(codeAtt.filename, "sample.swift")

        // 2. Synthetic image attachment
        let imgAtt = ChatAttachment(
            filename: "photo.png",
            fileExtension: "png",
            byteCount: 128,
            originalPath: "/tmp/photo.png",
            kind: .image(mimeType: "image/jpeg", base64: "AAAA", width: 100, height: 80)
        )

        // Local GGUF message embeds text & provides safe note for images
        let localPayload = ChatAttachment.composeUserMessagePayload(
            userText: "Explain this.",
            attachments: [codeAtt, imgAtt],
            isCloud: false
        )
        let localContent = try XCTUnwrap(localPayload["content"] as? String)
        XCTAssertTrue(localContent.contains("[Attached file: sample.swift]"))
        XCTAssertTrue(localContent.contains("let answer = 42"))
        XCTAssertTrue(localContent.contains("local text-only GGUF"))
        XCTAssertNil(localPayload["image_attachments"])

        // Cloud message preserves image_attachments and formats natively for OpenAI, Gemini & Claude
        let cloudPayload = ChatAttachment.composeUserMessagePayload(
            userText: "Describe both.",
            attachments: [codeAtt, imgAtt],
            isCloud: true
        )
        let cloudImages = try XCTUnwrap(cloudPayload["image_attachments"] as? [[String: Any]])
        XCTAssertEqual(cloudImages.count, 1)

        let oai = ExternalAPIClient.buildOpenAIPayload(
            model: "gpt-4o",
            messages: [cloudPayload],
            tools: nil,
            temperature: 0.7,
            maxTokens: 1024
        )
        let oaiMsgs = try XCTUnwrap(oai["messages"] as? [[String: Any]])
        let oaiParts = try XCTUnwrap(oaiMsgs.first?["content"] as? [[String: Any]])
        XCTAssertTrue(oaiParts.contains { ($0["type"] as? String) == "image_url" })

        let gem = ExternalAPIClient.buildGeminiPayload(
            messages: [cloudPayload],
            tools: nil,
            temperature: 0.7,
            maxTokens: 1024
        )
        let gemContents = try XCTUnwrap(gem["contents"] as? [[String: Any]])
        let gemParts = try XCTUnwrap(gemContents.first?["parts"] as? [[String: Any]])
        XCTAssertTrue(gemParts.contains { $0["inlineData"] != nil })

        let claude = ExternalAPIClient.buildAnthropicPayload(
            model: "claude-sonnet-4-20250514",
            messages: [cloudPayload],
            tools: nil,
            temperature: 0.7,
            maxTokens: 1024
        )
        let claudeMsgs = try XCTUnwrap(claude["messages"] as? [[String: Any]])
        let claudeParts = try XCTUnwrap(claudeMsgs.first?["content"] as? [[String: Any]])
        XCTAssertTrue(claudeParts.contains { ($0["type"] as? String) == "image" })
    }

    func testTokenUsageLedgerPersistenceAndFormatting() throws {
        let dir = tempDir.appendingPathComponent("token-usage")
        let hStore = ChatHistoryStore(directory: dir)

        _ = hStore.recordTokenUsage(isCloud: false, providerKey: nil, promptTokens: 400, completionTokens: 120)
        _ = hStore.recordTokenUsage(isCloud: true, providerKey: "gemini", promptTokens: 850, completionTokens: 250)
        _ = hStore.recordTokenUsage(isCloud: true, providerKey: "claude", promptTokens: 300, completionTokens: 100)

        let reloaded = hStore.loadArchive().tokenUsage
        XCTAssertEqual(reloaded.local.promptTokens, 400)
        XCTAssertEqual(reloaded.local.completionTokens, 120)
        XCTAssertEqual(reloaded.local.totalTokens, 520)
        XCTAssertEqual(reloaded.local.requests, 1)

        XCTAssertEqual(reloaded.cloudTotal.promptTokens, 1150)
        XCTAssertEqual(reloaded.cloudTotal.completionTokens, 350)
        XCTAssertEqual(reloaded.cloudTotal.totalTokens, 1500)
        XCTAssertEqual(reloaded.cloudTotal.requests, 2)
        XCTAssertEqual(reloaded.cloudByProvider["gemini"]?.totalTokens, 1100)
        XCTAssertEqual(reloaded.cloudByProvider["claude"]?.totalTokens, 400)
        XCTAssertEqual(reloaded.grandTotalTokens, 2020)

        XCTAssertEqual(TokenUsageLedger.formatCount(520), "520")
        XCTAssertEqual(TokenUsageLedger.formatCount(1500), "1.50K")
        XCTAssertEqual(TokenUsageLedger.formatCount(12_400), "12.4K")
        XCTAssertEqual(TokenUsageLedger.formatCount(1_500_000), "1.50M")

        // Verify OpenAI payload requests streaming usage
        let oai = ExternalAPIClient.buildOpenAIPayload(
            model: "gpt-4o-mini",
            messages: [["role": "user", "content": "hi"]],
            tools: nil,
            temperature: 0.7,
            maxTokens: 256
        )
        let streamOpts = try XCTUnwrap(oai["stream_options"] as? [String: Any])
        XCTAssertEqual(streamOpts["include_usage"] as? Bool, true)

        // Reset clears counters cleanly
        let afterReset = hStore.resetTokenUsage().tokenUsage
        XCTAssertEqual(afterReset.grandTotalTokens, 0)
        XCTAssertTrue(afterReset.cloudByProvider.isEmpty)
    }

    @MainActor
    func testMCPSettingsStoreAndEndpointNormalization() throws {
        let storeURL = tempDir.appendingPathComponent("mcp_servers.json")
        let store = MCPSettingsStore(storageURL: storeURL)
        let added = store.addServer(name: "MCP Server", url: "http://192.168.1.50:8090/mcp", modelName: "qwen2.5:0.5b")

        let attrs = try FileManager.default.attributesOfItem(atPath: store.databaseURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let reloaded = MCPSettingsStore(storageURL: storeURL)
        XCTAssertEqual(reloaded.servers.count, 1)
        XCTAssertEqual(reloaded.server(for: added.id)?.name, "MCP Server")
        XCTAssertEqual(reloaded.server(for: added.id)?.modelName, "qwen2.5:0.5b")

        let ep1 = try XCTUnwrap(MCPClient.normalizeEndpoints(from: "http://192.168.1.50:8090/mcp"))
        XCTAssertEqual(ep1.mcpURL.absoluteString, "http://192.168.1.50:8090/mcp")
        XCTAssertEqual(ep1.baseURL.absoluteString, "http://192.168.1.50:8090")

        let ep2 = try XCTUnwrap(MCPClient.normalizeEndpoints(from: "http://192.168.1.50:8090"))
        XCTAssertEqual(ep2.mcpURL.absoluteString, "http://192.168.1.50:8090/mcp")
        XCTAssertEqual(ep2.baseURL.absoluteString, "http://192.168.1.50:8090")

        let rpc = MCPClient.buildJSONRPCRequest(id: 7, method: "tools/list")
        XCTAssertEqual(rpc["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(rpc["method"] as? String, "tools/list")

        XCTAssertTrue(MCPClient.isLocalNetworkHost("192.168.1.50"))
        XCTAssertTrue(MCPClient.isLocalNetworkHost("mcp.local"))
        XCTAssertFalse(MCPClient.isLocalNetworkHost("api.openai.com"))

        let blocked = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."])
        let friendly = MCPClient.friendlyNetworkError(blocked, url: ep1.mcpURL)
        XCTAssertTrue(friendly.localizedDescription.contains("Local Network"))
        XCTAssertTrue(friendly.localizedDescription.contains("192.168.1.50"))

        reloaded.deleteServer(id: added.id)
        XCTAssertTrue(reloaded.servers.isEmpty)
    }

    func testSwiftGGUFTrainerTrainsExportsAndLoadsInLlamaCpp() async throws {
        var cfg = GGUFTrainingConfig()
        cfg.modelName = "unit-test-swift-llama"
        cfg.preset = .micro
        cfg.contextLength = 128
        cfg.seqLen = 32
        cfg.steps = 4
        cfg.learningRate = 0.01
        cfg.outputDirectory = tempDir

        let dataset = """
        User: Hello!
        Assistant: Hello from my custom Swift trained GGUF model!
        User: Hello!
        Assistant: Hello from my custom Swift trained GGUF model!
        """

        var losses: [Float] = []
        let result = try await GGUFTrainerViewModel.runTraining(
            datasetText: dataset,
            config: cfg,
            samplePrompt: "User: Hello!",
            onProgress: { pt, _ in
                losses.append(pt.loss)
            }
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        XCTAssertGreaterThan(result.fileSizeBytes, 100_000)
        XCTAssertEqual(result.stepsCompleted, 4)
        // Loss should drop noticeably over AdamW steps on a repeating corpus
        XCTAssertLessThan(result.finalLoss, losses.first ?? 99.0)

        // Verify weights can be reloaded for continued training
        let reloadModel = SwiftLlamaModel(preset: .micro, contextLength: 128)
        XCTAssertTrue(reloadModel.loadWeightsIfCompatible(from: result.outputURL))

        // Verify llama.cpp (NativeLlamaActor) can actually load and run our Swift-exported .gguf on Metal!
        let actor = try NativeLlamaActor(modelPath: result.outputURL, ctxSize: 128, gpuLayers: 99, verbose: false)
        defer { actor.releaseResourcesSync() }
        let desc = await actor.modelDescription()
        XCTAssertFalse(desc.isEmpty)
        let gen = try await actor.generate(
            messages: [["role": "user", "content": "Hello"]],
            tools: nil,
            temperature: 0.0,
            maxTokens: 12,
            enableThinking: false,
            callbacks: StreamCallbacks()
        )
        XCTAssertFalse(gen.interrupted)
    }

    func testBuiltInMCPServerAndClientIntegration() async throws {
        let dir = tempDir.appendingPathComponent("mcp-mem")
        let store = MemoryStore(directory: dir)
        _ = try store.appendEntry(topic: nil, entry: "Built-in Swift MCP works")

        let cfg = BuiltInMCPServerConfig(host: "127.0.0.1", port: 0, apiKey: "", serverName: "zigvee-mcp")
        let server = BuiltInMCPServer(config: cfg, memoryStore: store) { nil }
        try server.start()
        defer { server.stop() }

        let url = "http://127.0.0.1:\(server.boundPort)/mcp"
        let clientCfg = MCPServerConfig(name: "Local MCP", url: url)
        let status = await MCPClient.inspectServer(clientCfg)
        XCTAssertTrue(status.isOnline)
        XCTAssertTrue(status.serverInfo.contains("zigvee-mcp"))
        XCTAssertEqual(status.discoveredTools.count, BuiltInMCPServer.builtInToolSpecs.count)
        XCTAssertTrue(status.discoveredTools.contains(where: { $0.name == "generate_image" }))
        XCTAssertTrue(status.discoveredTools.contains(where: { $0.name == "generate_music" }))
        XCTAssertTrue(status.discoveredTools.contains(where: { $0.name == "generate_video" }))
        XCTAssertTrue(status.discoveredTools.contains(where: { $0.name == "memory_write" }))
        XCTAssertEqual(ImageGenerationBackend.fromAgentHint("mcp"), .mcpServer)

        let out = try await MCPClient.callTool(server: clientCfg, name: "memory_read", arguments: [:])
        XCTAssertTrue(out.contains("Built-in Swift MCP works"))

        // Verify /v1/images/generations validates empty prompts cleanly
        var badReq = URLRequest(url: URL(string: "http://127.0.0.1:\(server.boundPort)/v1/images/generations")!)
        badReq.httpMethod = "POST"
        badReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        badReq.httpBody = Data("{\"prompt\":\"   \"}".utf8)
        let (_, badResp) = try await URLSession.shared.data(for: badReq)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 400)
    }

    func testCrossModelContextBuilderPreservesAttachmentsAndToolsWithAlternatingRoles() throws {
        let sys: [String: Any] = ["role": "system", "content": "Be helpful."]
        let history: [PersistedChatMessage] = [
            PersistedChatMessage(
                role: .user,
                content: "Review app.py",
                contextContent: "Review app.py\n\n[Attached file: app.py]\nfrom flask import Flask"
            ),
            PersistedChatMessage(
                role: .tool,
                content: "wrote 156 chars to ~/test_oo1/app.py",
                toolName: "write_file",
                contextContent: "wrote 156 chars | {\"ok\":true}"
            ),
            PersistedChatMessage(
                role: .assistant,
                content: "I created app.py.",
                modelLabel: "Qwen3.5-4B-Q4_K_M.gguf"
            ),
            PersistedChatMessage(role: .error, content: "Temporary network error"),
            PersistedChatMessage(role: .user, content: "Now add a /health route")
        ]

        let rebuilt = CrossModelContextBuilder.buildAPIMessages(systemMessage: sys, messages: history)
        XCTAssertEqual(rebuilt.count, 4)
        XCTAssertEqual(rebuilt[0]["role"] as? String, "system")
        XCTAssertEqual(rebuilt[1]["role"] as? String, "user")
        XCTAssertTrue((rebuilt[1]["content"] as? String)?.contains("from flask import Flask") == true)
        XCTAssertEqual(rebuilt[2]["role"] as? String, "assistant")
        let asstText = try XCTUnwrap(rebuilt[2]["content"] as? String)
        XCTAssertTrue(asstText.contains("[Previous tool call — write_file:"))
        XCTAssertTrue(asstText.contains("I created app.py."))
        XCTAssertEqual(rebuilt[3]["role"] as? String, "user")
        XCTAssertEqual(rebuilt[3]["content"] as? String, "Now add a /health route")
    }

    func testSubConversationContextAndPersistence() throws {
        let dir = tempDir.appendingPathComponent("subchat-history")
        let hStore = ChatHistoryStore(directory: dir)

        let parentResp = PersistedChatMessage(
            role: .assistant,
            content: "Here is a Flask app with / and /health routes.",
            modelLabel: "Qwen3.5-4B-Q4_K_M.gguf",
            subMessages: [
                PersistedChatMessage(role: .user, content: "Explain the /health route in detail"),
                PersistedChatMessage(role: .assistant, content: "The /health route returns HTTP 200 JSON.", modelLabel: "Gemini: gemini-2.5-flash")
            ]
        )
        let session = SavedChatSession(
            title: "Flask App",
            modelName: "Qwen3.5-4B-Q4_K_M.gguf",
            messages: [
                PersistedChatMessage(role: .user, content: "Build a Flask app"),
                parentResp
            ]
        )
        _ = hStore.upsertSession(session)

        // Verify subMessages persist & reload cleanly
        let reloaded = try XCTUnwrap(hStore.loadArchive().sessions.first(where: { $0.id == session.id }))
        XCTAssertEqual(reloaded.messages.count, 2)
        XCTAssertEqual(reloaded.messages[1].subMessages.count, 2)
        XCTAssertEqual(reloaded.messages[1].subMessages[1].modelLabel, "Gemini: gemini-2.5-flash")

        // Verify sub-conversation API payload carries BOTH full main conversation AND anchored focus + sub turns
        let sys: [String: Any] = ["role": "system", "content": "Be concise."]
        let subPayload = CrossModelContextBuilder.buildSubConversationAPIMessages(
            systemMessage: sys,
            mainMessages: reloaded.messages,
            parentResponseText: parentResp.content,
            subMessages: reloaded.messages[1].subMessages + [
                PersistedChatMessage(role: .user, content: "Should it return uptime too?")
            ]
        )
        let sysText = try XCTUnwrap(subPayload.first?["content"] as? String)
        XCTAssertTrue(sysText.contains("Focused Sub-Conversation Thread"))
        XCTAssertTrue(sysText.contains("Here is a Flask app with / and /health routes."))
        // Main turns + sub turns alternate strictly: system, user, assistant, user, assistant, user
        XCTAssertEqual(subPayload.map { $0["role"] as? String }, ["system", "user", "assistant", "user", "assistant", "user"])
        XCTAssertEqual(subPayload.last?["content"] as? String, "Should it return uptime too?")
    }

    func testWorkspaceStateStorePersistenceAndDefaults() throws {
        let dir = tempDir.appendingPathComponent("workspace-state")
        let wsStore = WorkspaceStateStore(directory: dir)
        XCTAssertNil(wsStore.load())

        let sid = UUID()
        let subPID = UUID()
        let fid = UUID()
        let state = WorkspaceSessionState(
            lastSessionID: sid,
            lastSubchatParentID: subPID,
            lastModelKind: "external",
            lastModelIdentifier: "gemini",
            lastFolderFilterKind: "folder",
            lastFolderID: fid,
            showSidebar: false,
            showInspector: true,
            workingDirectoryPath: "/Users/bmcclain/Code/zigvee",
            lastDraftText: "Continue refactoring"
        )
        wsStore.save(state)

        let reloaded = try XCTUnwrap(wsStore.load())
        XCTAssertEqual(reloaded.lastSessionID, sid)
        XCTAssertEqual(reloaded.lastSubchatParentID, subPID)
        XCTAssertEqual(reloaded.lastModelKind, "external")
        XCTAssertEqual(reloaded.lastModelIdentifier, "gemini")
        XCTAssertEqual(reloaded.lastFolderFilterKind, "folder")
        XCTAssertEqual(reloaded.lastFolderID, fid)
        XCTAssertFalse(reloaded.showSidebar)
        XCTAssertTrue(reloaded.showInspector)
        XCTAssertEqual(reloaded.workingDirectoryPath, "/Users/bmcclain/Code/zigvee")
        XCTAssertEqual(reloaded.lastDraftText, "Continue refactoring")
    }

    func testMediaLibraryStoreAndNanoBanana3PayloadAndAgentSchema() throws {
        // 1. Verify generate_image tool is in agent schema
        let hasGenImg = LocalTools.schema.contains {
            (($0["function"] as? [String: Any])?["name"] as? String) == "generate_image"
        }
        XCTAssertTrue(hasGenImg)

        // 2. Verify Nano Banana 3 payload formatting & backend routing hints
        let payload = AIImageGenerator.buildNanoBananaPayload(prompt: "Neon parrot fish", aspectRatio: .landscape)
        let genCfg = try XCTUnwrap(payload["generationConfig"] as? [String: Any])
        XCTAssertEqual(genCfg["responseModalities"] as? [String], ["TEXT", "IMAGE"])
        let imgCfg = try XCTUnwrap(genCfg["imageConfig"] as? [String: Any])
        XCTAssertEqual(imgCfg["aspectRatio"] as? String, "16:9")

        XCTAssertEqual(ImageGenerationBackend.fromAgentHint("nano_banana_3"), .nanoBanana3)
        XCTAssertEqual(ImageGenerationBackend.fromAgentHint("local"), .localMetal)
        XCTAssertEqual(ImageGenerationBackend.fromAgentHint("auto"), nil)
        XCTAssertEqual(ImageGenerationBackend.nanoBanana3.rawValue, "gemini-nano-banana-3")

        // 3. Verify MediaLibraryStore persistence & deletion
        let mediaDir = tempDir.appendingPathComponent("media-lib")
        let mStore = MediaLibraryStore(directory: mediaDir)
        try mStore.ensureDirectory()
        let imgFile = mediaDir.appendingPathComponent("sample.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgFile)

        let item = MediaItem(
            filename: "sample.png",
            prompt: "Neon parrot fish",
            backend: "Nano Banana 3",
            modelName: "gemini-nano-banana-3",
            aspectRatio: "16:9",
            width: 640,
            height: 384
        )
        let added = mStore.addItem(item)
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(mStore.loadItems().first?.prompt, "Neon parrot fish")

        let afterDel = mStore.deleteItem(id: item.id)
        XCTAssertTrue(afterDel.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imgFile.path))

        // 4. Verify PersistedChatMessage preserves generatedImagePaths
        let msg = PersistedChatMessage(
            role: .tool,
            content: "Generated 512×512 image",
            toolName: "generate_image",
            generatedImagePaths: ["/tmp/sample.png"]
        )
        let encoded = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(PersistedChatMessage.self, from: encoded)
        XCTAssertEqual(decoded.generatedImagePaths, ["/tmp/sample.png"])
    }

    @MainActor
    func testTruncatedToolCallStrippingParentFileGuardAndMediaModeToggle() throws {
        // 1. Truncated/unclosed <tool_call> never leaks raw XML into visible chat text
        let rawTruncated = "<tool_call>\n<function=write_file>\n<parameter=content>\n* { margin: 0;"
        let parsed = QwenChatFormatter.extractToolCalls(from: rawTruncated)
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertFalse(parsed.visibleText.contains("<tool_call>"))
        XCTAssertTrue(parsed.visibleText.contains("max token"))

        let withPrefix = "Here is the update.\n<tool_call>\n<function=write_file>\npartial"
        let parsed2 = QwenChatFormatter.extractToolCalls(from: withPrefix)
        XCTAssertEqual(parsed2.visibleText, "Here is the update.")
        XCTAssertTrue(parsed2.toolCalls.isEmpty)

        // 2. write_file reports a clear diagnostic if parent path is an existing regular file
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let blockerFile = tempDir.appendingPathComponent("blocker_file")
        try "not a dir".write(to: blockerFile, atomically: true, encoding: .utf8)
        let childPath = blockerFile.appendingPathComponent("index.html").path
        let (resJSON, summary) = LocalTools.execute(
            name: "write_file",
            args: ["path": childPath, "content": "<h1>hi</h1>"],
            memoryStore: MemoryStore(directory: tempDir.appendingPathComponent("mem"))
        )
        XCTAssertTrue(summary.contains("regular file already exists"))
        XCTAssertTrue(LocalTools.isErrorResult(resJSON, summary: summary))
        XCTAssertFalse(LocalTools.isErrorResult("{\"ok\":true}", summary: "wrote 12 chars"))
        XCTAssertTrue(LocalTools.isErrorResult("{\"exit_code\":1}", summary: "exit 1 — fail"))

        // 3. MediaManagerViewModel backend & MCP server selection for Toolbar Media Mode
        let apiStore = ExternalAPISettingsStore(storageURL: tempDir.appendingPathComponent("keys.json"))
        let mcpStore = MCPSettingsStore(storageURL: tempDir.appendingPathComponent("mcp.json"))
        let srv = mcpStore.addServer(name: "Remote Studio", url: "http://127.0.0.1:8090/mcp")
        let mediaVM = MediaManagerViewModel(
            store: MediaLibraryStore(directory: tempDir.appendingPathComponent("media-mode")),
            imageModelsDir: tempDir.appendingPathComponent("img-models"),
            externalAPIs: apiStore,
            mcpStore: mcpStore
        )
        mediaVM.selectedBackend = .nanoBanana3
        XCTAssertEqual(mediaVM.selectedBackend.shortName, "Nano Banana 3")
        XCTAssertTrue(mediaVM.selectedBackend.isCloud)

        mediaVM.selectedBackend = .mcpServer
        mediaVM.selectedMCPServerID = srv.id
        XCTAssertEqual(mediaVM.selectedMCPServer()?.name, "Remote Studio")
        XCTAssertFalse(mediaVM.selectedBackend.isCloud)
        XCTAssertEqual(mediaVM.availableMCPServers.count, 1)

        // 4. Image generation ETA estimator & long-running MCP URLSession timeout
        let localETA = AIImageGenerator.estimateGenerationSeconds(backend: .localMetal, aspectRatio: .square, steps: 16)
        let cloudETA = AIImageGenerator.estimateGenerationSeconds(backend: .nanoBanana3, aspectRatio: .square, steps: 16)
        let mcpETA = AIImageGenerator.estimateGenerationSeconds(backend: .mcpServer, aspectRatio: .square, steps: 6, mcpBaseResolution: 256)
        XCTAssertGreaterThan(localETA, cloudETA)
        XCTAssertGreaterThanOrEqual(mcpETA, 90.0)
        XCTAssertGreaterThanOrEqual(MCPClient.longRunningSession.configuration.timeoutIntervalForRequest, 900)
        XCTAssertTrue(AIImageGenerator.formatETA(elapsed: 12, estimatedTotal: 47).contains("35s left"))
        XCTAssertTrue(AIImageGenerator.formatETA(elapsed: 50, estimatedTotal: 47).contains("Finishing up"))

        // 5. Multi-window MediaLibraryStore notification keeps separate window MediaManagers synced
        let sharedDir = tempDir.appendingPathComponent("multi-win-media")
        let sharedStore = MediaLibraryStore(directory: sharedDir)
        try sharedStore.ensureDirectory()
        let imgPath = sharedDir.appendingPathComponent("win1.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgPath)

        let win2Media = MediaManagerViewModel(
            store: sharedStore,
            imageModelsDir: tempDir.appendingPathComponent("img-models"),
            externalAPIs: apiStore,
            mcpStore: mcpStore
        )
        XCTAssertTrue(win2Media.items.isEmpty)
        let newItem = MediaItem(filename: "win1.png", prompt: "Cross-window sync", backend: "MCP Server", modelName: "sd15")
        _ = sharedStore.addItem(newItem)
        win2Media.refreshLibrary()
        XCTAssertEqual(win2Media.items.count, 1)
        XCTAssertEqual(win2Media.items.first?.prompt, "Cross-window sync")

        // 6. StorageLocations custom folder persistence & reset
        let suiteName = "zigvee_storage_test_\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        for kind in StorageLocationKind.allCases {
            XCTAssertFalse(StorageLocations.isCustomized(kind, defaults: testDefaults))
            XCTAssertEqual(StorageLocations.directory(for: kind, defaults: testDefaults), kind.defaultDirectory)
        }
        let customMediaDir = tempDir.appendingPathComponent("custom_media_out")
        StorageLocations.setDirectory(customMediaDir, for: .generatedMedia, defaults: testDefaults)
        XCTAssertTrue(StorageLocations.isCustomized(.generatedMedia, defaults: testDefaults))
        XCTAssertEqual(StorageLocations.directory(for: .generatedMedia, defaults: testDefaults), customMediaDir.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: customMediaDir.path))

        StorageLocations.resetAll(defaults: testDefaults)
        XCTAssertFalse(StorageLocations.isCustomized(.generatedMedia, defaults: testDefaults))
        XCTAssertEqual(StorageLocations.directory(for: .generatedMedia, defaults: testDefaults), StorageLocationKind.generatedMedia.defaultDirectory)

        // 7. Folder tab color presets, hex round-trip, rename & color persistence
        let rgb = try XCTUnwrap(FolderTabColorPreset.parseRGB(from: "#2F80ED"))
        XCTAssertEqual(FolderTabColorPreset.hexString(r: rgb.r, g: rgb.g, b: rgb.b), "#2F80ED")
        XCTAssertNil(FolderTabColorPreset.parseRGB(from: "not-hex"))

        let histDir = tempDir.appendingPathComponent("folder-color-hist")
        let histStore = ChatHistoryStore(directory: histDir)
        let (created, _) = histStore.createFolder(name: "Work", icon: "briefcase", colorHex: "#AF52DE")
        XCTAssertEqual(created.colorHex, "#AF52DE")

        let renamedArch = histStore.renameFolder(id: created.id, name: "Engineering", icon: "terminal", colorHex: .some("#30A46C"))
        XCTAssertEqual(renamedArch.folders.first?.name, "Engineering")
        XCTAssertEqual(renamedArch.folders.first?.icon, "terminal")
        XCTAssertEqual(renamedArch.folders.first?.colorHex, "#30A46C")

        let resetArch = histStore.setFolderColor(id: created.id, colorHex: nil)
        XCTAssertNil(resetArch.folders.first?.colorHex)

        // 8. Conversation thread tags normalization, persistence & tag filtering
        let sA = SavedChatSession(title: "Pi MCP Build", modelName: "Qwen", messages: [], tags: [" #Pi ", "swift", "pi"])
        let sB = SavedChatSession(title: "Weekend Notes", modelName: "Qwen", messages: [], tags: ["personal"])
        _ = histStore.upsertSession(sA)
        _ = histStore.upsertSession(sB)
        let afterAdd = histStore.addTag("hardware, swift", to: sA.id)
        let savedA = try XCTUnwrap(afterAdd.sessions.first(where: { $0.id == sA.id }))
        XCTAssertEqual(savedA.tags, ["Pi", "swift", "hardware"])

        let groupedByPi = ChatHistoryStore.filteredAndSortedSessions(
            afterAdd.sessions,
            filter: .all,
            searchQuery: "",
            sortOrder: .newest,
            selectedTag: "pi"
        )
        XCTAssertEqual(groupedByPi.map(\.id), [sA.id])

        let searchByHashTag = ChatHistoryStore.filteredAndSortedSessions(
            afterAdd.sessions,
            filter: .all,
            searchQuery: "#hardware",
            sortOrder: .newest
        )
        XCTAssertEqual(searchByHashTag.map(\.id), [sA.id])

        // 9. Antigravity (agy CLI) model list, NDJSON stream parser & argument builder
        let parsedModels = AgyCLIClient.parseModelsOutput(
            "\r⠋ Fetching available models...\rgemini-4-neon-high            Gemini Neon (High)\nclaude-sonnet-5-5-medium\tClaude Sonnet 5.5 (Medium)\ngemini-pro-orchestrator-neon  Orchestrator (Neon)\n"
        )
        XCTAssertTrue(parsedModels.contains(where: { $0.id == "gemini-4-neon-high" && $0.displayName == "Gemini Neon (High)" }))
        XCTAssertTrue(parsedModels.contains(where: { $0.id == "claude-sonnet-5-5-medium" && $0.displayName == "Claude Sonnet 5.5 (Medium)" }))
        XCTAssertTrue(parsedModels.contains(where: { $0.id == "gemini-pro-orchestrator-neon" && $0.displayName == "Orchestrator (Neon)" }))

        let deltaEv = try XCTUnwrap(AgyCLIClient.parseStreamLine(#"{"event":"step_update","step_update":{"conversation_id":"conv-123","step_type":"agent_response","state":"ACTIVE","text_delta":"Hello!"}}"#))
        XCTAssertEqual(deltaEv.conversationID, "conv-123")
        XCTAssertEqual(deltaEv.textDelta, "Hello!")

        let resultEv = try XCTUnwrap(AgyCLIClient.parseStreamLine(#"{"event":"result","result":{"conversation_id":"conv-123","status":"SUCCESS","response":"Hello!","usage":{"input_tokens":100,"output_tokens":20}}}"#))
        XCTAssertEqual(resultEv.finalResponse, "Hello!")
        XCTAssertEqual(resultEv.inputTokens, 100)
        XCTAssertEqual(resultEv.outputTokens, 20)

        // Effort-pinned models must NOT pass `--effort` (conflicts in agy CLI)
        let cliArgsPinned = AgyCLIClient.buildArguments(
            prompt: "Hi there",
            model: "gemini-4-neon-high",
            effort: .medium,
            mode: .auto,
            conversationID: "conv-123",
            addDirectory: tempDir
        )
        XCTAssertTrue(cliArgsPinned.contains("--output-format"))
        XCTAssertTrue(cliArgsPinned.contains("stream-json"))
        XCTAssertTrue(cliArgsPinned.contains("--model"))
        XCTAssertTrue(cliArgsPinned.contains("gemini-4-neon-high"))
        XCTAssertFalse(cliArgsPinned.contains("--effort"))
        XCTAssertTrue(cliArgsPinned.contains("--conversation"))
        XCTAssertTrue(cliArgsPinned.contains("conv-123"))
        XCTAssertTrue(cliArgsPinned.contains("--print=Hi there"))

        // Default model (empty string) DOES pass `--effort`
        let cliArgsDefault = AgyCLIClient.buildArguments(
            prompt: "Hi default",
            model: "",
            effort: .high,
            mode: .plan,
            conversationID: nil,
            addDirectory: nil
        )
        XCTAssertFalse(cliArgsDefault.contains("--model"))
        XCTAssertTrue(cliArgsDefault.contains("--effort"))
        XCTAssertTrue(cliArgsDefault.contains("high"))
        XCTAssertTrue(cliArgsDefault.contains("--print=Hi default"))
    }

    func testArchivedChatsAreHiddenUntilAskedFor() throws {
        let old = try JSONDecoder().decode(SavedChatSession.self, from: Data(#"{"title":"Old","modelName":"m","messages":[{"role":"user","content":"hi"}]}"#.utf8))
        XCTAssertFalse(old.isArchived)
        XCTAssertTrue(old.messages[0].sources.isEmpty)
        var archived = SavedChatSession(title: "Away", modelName: "m", messages: [PersistedChatMessage(role: .assistant, content: "x", sources: [.init(number: 1, kind: "web", title: "T", link: "https://example.com")])])
        archived.isArchived = true
        archived = try JSONDecoder().decode(SavedChatSession.self, from: JSONEncoder().encode(archived))
        XCTAssertEqual(archived.messages[0].sources.first?.title, "T")
        func titles(_ filter: SidebarFolderFilter) -> [String] {
            ChatHistoryStore.filteredAndSortedSessions([old, archived], filter: filter, searchQuery: "", sortOrder: .newest).map(\.title)
        }
        XCTAssertEqual(titles(.all), ["Old"])
        XCTAssertEqual(titles(.unfiled), ["Old"])
        XCTAssertEqual(titles(.archived), ["Away"])
    }
}
