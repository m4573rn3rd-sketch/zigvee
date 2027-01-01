import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import XCTest
@testable import zigvee

final class LinuxCoreTests: XCTestCase {
    func testCLIOptionsParseAndDefaults() throws {
        let opts = try CLIOptions.parse(["zigvee", "--ctx-size", "2048", "--temp", "0.5", "--no-think", "hello", "world"])
        XCTAssertEqual(opts.ctxSize, 2048)
        XCTAssertEqual(opts.temperature, 0.5)
        XCTAssertTrue(opts.noThink)
        XCTAssertEqual(opts.promptParts, ["hello", "world"])

        let mediaOpts = try CLIOptions.parse([
            "zigvee", "--generate-music", "synthwave anthem", "--duration", "30",
            "--audio-format", "mp3", "--mcp-url", "http://127.0.0.1:8090",
            "--out", "~/Downloads/song.mp3"
        ])
        XCTAssertEqual(mediaOpts.generateMusicPrompt, "synthwave anthem")
        XCTAssertEqual(mediaOpts.mediaDuration, 30)
        XCTAssertEqual(mediaOpts.audioFormat, "mp3")
        XCTAssertEqual(mediaOpts.mcpClientURL?.absoluteString, "http://127.0.0.1:8090")
        XCTAssertTrue(mediaOpts.outputPath?.path.hasSuffix("Downloads/song.mp3") == true)
    }

    func testChatTemplateDetectionAndFormatting() {
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "qwen35", template: nil), .qwenChatML)
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "gemma3n", template: nil), .gemma)
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "phi3", template: "<|system|>hi<|end|>"), .phi4)

        let prompt = QwenChatFormatter.formatPrompt(
            messages: [
                ["role": "system", "content": "Be brief."],
                ["role": "user", "content": "Hi"]
            ],
            tools: nil,
            enableThinking: false,
            family: .qwenChatML
        )
        XCTAssertTrue(prompt.contains("<|im_start|>user\nHi<|im_end|>"))
    }

    func testMemoryStoreAndToolsWorkCrossPlatform() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-ai-core-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = MemoryStore(directory: tmp)
        let saved = try store.appendEntry(topic: "pi", entry: "Runs Swift 6 natively on ARM64")
        XCTAssertEqual(saved.lastPathComponent, "pi.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.databaseURL.path))
        let content = try store.read(topic: "pi")
        XCTAssertTrue(content.contains("Runs Swift 6 natively on ARM64"))

        let (res, _) = LocalTools.execute(name: "run_command", args: ["command": "echo cross_platform_ok"])
        XCTAssertTrue(res.contains("cross_platform_ok"))
    }

    func testBuiltInMCPServerHealthToolsAndAuth() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-ai-mcp-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = MemoryStore(directory: tmp)
        _ = try store.appendEntry(topic: nil, entry: "Swift MCP test entry")

        let cfg = BuiltInMCPServerConfig(host: "127.0.0.1", port: 0, apiKey: "secret123", serverName: "zigvee-mcp")
        let server = BuiltInMCPServer(config: cfg, memoryStore: store) { nil }
        try server.start()
        defer { server.stop() }

        let port = server.boundPort
        XCTAssertGreaterThan(port, 0)

        // 1. /health works without auth
        let (hData, hResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
        XCTAssertEqual((hResp as? HTTPURLResponse)?.statusCode, 200)
        let hJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: hData) as? [String: Any])
        XCTAssertEqual(hJSON["status"] as? String, "ok")

        // 2. /mcp rejects missing Bearer token with 401
        var badReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        badReq.httpMethod = "POST"
        badReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        badReq.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
        let (_, badResp) = try await URLSession.shared.data(for: badReq)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. /mcp tools/list succeeds with Bearer token
        var goodReq = badReq
        goodReq.setValue("Bearer secret123", forHTTPHeaderField: "Authorization")
        goodReq.httpBody = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#.utf8)
        let (tData, tResp) = try await URLSession.shared.data(for: goodReq)
        XCTAssertEqual((tResp as? HTTPURLResponse)?.statusCode, 200)
        let tJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: tData) as? [String: Any])
        let result = try XCTUnwrap(tJSON["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(tools.count, 4)

        // 4. /mcp tools/call memory_read returns our saved entry
        var callReq = goodReq
        callReq.httpBody = Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"memory_read","arguments":{}}}"#.utf8)
        let (cData, cResp) = try await URLSession.shared.data(for: callReq)
        XCTAssertEqual((cResp as? HTTPURLResponse)?.statusCode, 200)
        let cText = String(data: cData, encoding: .utf8) ?? ""
        XCTAssertTrue(cText.contains("Swift MCP test entry"))

        // 5. GET / serves the HTML landing page for browsers and JSON when Accept: application/json
        let (landingData, landingResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/")!)
        let landingHTTP = try XCTUnwrap(landingResp as? HTTPURLResponse)
        XCTAssertEqual(landingHTTP.statusCode, 200)
        XCTAssertEqual(landingHTTP.value(forHTTPHeaderField: "Content-Type"), "text/html; charset=utf-8")
        let landingHTML = String(data: landingData, encoding: .utf8) ?? ""
        XCTAssertTrue(landingHTML.contains("Zigvee MCP Server"))
        XCTAssertTrue(landingHTML.contains("/api/v1/status"))
        XCTAssertTrue(landingHTML.contains("split(\"\\n\")"))
        XCTAssertFalse(landingHTML.contains("split(\"\n\")"), "Embedded JS must escape newlines inside string literals")

        var jsonRootReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        jsonRootReq.setValue("application/json", forHTTPHeaderField: "Accept")
        let (jsonRootData, jsonRootResp) = try await URLSession.shared.data(for: jsonRootReq)
        XCTAssertEqual((jsonRootResp as? HTTPURLResponse)?.statusCode, 200)
        let jsonRootObj = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonRootData) as? [String: Any])
        XCTAssertEqual(jsonRootObj["status"] as? String, "ok")

        // 6. GET /api/v1/openapi.json works without auth
        let (oaData, oaResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/api/v1/openapi.json")!)
        XCTAssertEqual((oaResp as? HTTPURLResponse)?.statusCode, 200)
        let oaJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: oaData) as? [String: Any])
        XCTAssertEqual(oaJSON["openapi"] as? String, "3.0.3")

        // 7. REST API /api/v1/status requires auth when apiKey is set
        let (_, unauthStatusResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/api/v1/status")!)
        XCTAssertEqual((unauthStatusResp as? HTTPURLResponse)?.statusCode, 401)

        var statusReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/status")!)
        statusReq.setValue("Bearer secret123", forHTTPHeaderField: "Authorization")
        let (stData, stResp) = try await URLSession.shared.data(for: statusReq)
        XCTAssertEqual((stResp as? HTTPURLResponse)?.statusCode, 200)
        let stJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: stData) as? [String: Any])
        XCTAssertEqual(stJSON["server"] as? String, "zigvee-mcp")
        XCTAssertEqual(stJSON["auth_required"] as? Bool, true)
        let stTools = try XCTUnwrap(stJSON["tools"] as? [String])
        XCTAssertTrue(stTools.contains("system_info"))
        XCTAssertTrue(stTools.contains("memory_write"))
        XCTAssertTrue(stTools.contains("generate_music"))
        XCTAssertTrue(stTools.contains("generate_video"))

        // 7b. GET /api/v1/tasks returns live task queue snapshot
        var tasksReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/tasks")!)
        tasksReq.setValue("Bearer secret123", forHTTPHeaderField: "Authorization")
        let (tkData, tkResp) = try await URLSession.shared.data(for: tasksReq)
        XCTAssertEqual((tkResp as? HTTPURLResponse)?.statusCode, 200)
        let tkJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: tkData) as? [String: Any])
        XCTAssertEqual(tkJSON["active_count"] as? Int, 0)
        XCTAssertEqual(tkJSON["queued_count"] as? Int, 0)

        // 8. POST /api/v1/tools/system_info invokes MCP tool via REST
        var toolRestReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/tools/system_info")!)
        toolRestReq.httpMethod = "POST"
        toolRestReq.setValue("Bearer secret123", forHTTPHeaderField: "Authorization")
        toolRestReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        toolRestReq.httpBody = Data("{}".utf8)
        let (trData, trResp) = try await URLSession.shared.data(for: toolRestReq)
        XCTAssertEqual((trResp as? HTTPURLResponse)?.statusCode, 200)
        let trJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: trData) as? [String: Any])
        XCTAssertEqual(trJSON["ok"] as? Bool, true)
        XCTAssertTrue(((trJSON["output"] as? String) ?? "").contains("zigvee-mcp"))

        // 9. POST/GET /api/v1/memory writes and reads topic Markdown memory
        var memWriteReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/memory")!)
        memWriteReq.httpMethod = "POST"
        memWriteReq.setValue("Bearer secret123", forHTTPHeaderField: "Authorization")
        memWriteReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        memWriteReq.httpBody = Data(#"{"topic":"api_notes","entry":"Saved via MCP REST API"}"#.utf8)
        let (_, mwResp) = try await URLSession.shared.data(for: memWriteReq)
        XCTAssertEqual((mwResp as? HTTPURLResponse)?.statusCode, 201)

        var memReadReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/memory/api_notes")!)
        memReadReq.setValue("Bearer secret123", forHTTPHeaderField: "Authorization")
        let (mrData, mrResp) = try await URLSession.shared.data(for: memReadReq)
        XCTAssertEqual((mrResp as? HTTPURLResponse)?.statusCode, 200)
        let mrJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: mrData) as? [String: Any])
        XCTAssertTrue(((mrJSON["content"] as? String) ?? "").contains("Saved via MCP REST API"))
    }

    func testBuiltInWebServerRendersHTMLCSSJSSVG() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-ai-linux-web-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        try "<!doctype html><html><body><h1>Linux Web OK</h1></body></html>"
            .write(to: tmp.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "h1 { color: #22d3ee; }"
            .write(to: tmp.appendingPathComponent("style.css"), atomically: true, encoding: .utf8)
        try "window.ok = true;"
            .write(to: tmp.appendingPathComponent("main.js"), atomically: true, encoding: .utf8)
        try "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect width=\"10\" height=\"10\"/></svg>"
            .write(to: tmp.appendingPathComponent("icon.svg"), atomically: true, encoding: .utf8)
        try Data([0x50, 0x4B, 0x03, 0x04]).write(to: tmp.appendingPathComponent("local-ai.zip"))
        try Data([0x78, 0x01, 0x00, 0x00]).write(to: tmp.appendingPathComponent("LocalAI.dmg"))

        let opts = try CLIOptions.parse(["zigvee", "--serve-web", "--web-port", "8085", "--web-root", tmp.path])
        XCTAssertTrue(opts.serveWeb)
        XCTAssertEqual(opts.webPort, 8085)

        let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp))
        try server.start()
        defer { server.stop() }
        let port = server.boundPort
        XCTAssertGreaterThan(port, 0)

        let checks: [(String, String, String)] = [
            ("/", "text/html; charset=utf-8", "Linux Web OK"),
            ("/style.css", "text/css; charset=utf-8", "#22d3ee"),
            ("/main.js", "application/javascript; charset=utf-8", "window.ok = true"),
            ("/icon.svg", "image/svg+xml", "<svg")
        ]
        for (path, expectedMime, needle) in checks {
            let (data, resp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            let http = try XCTUnwrap(resp as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Type"), expectedMime)
            XCTAssertTrue(String(data: data, encoding: .utf8)?.contains(needle) == true)
        }

        let (_, zipResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/local-ai.zip")!)
        let zipHTTP = try XCTUnwrap(zipResp as? HTTPURLResponse)
        XCTAssertEqual(zipHTTP.statusCode, 200)
        XCTAssertEqual(zipHTTP.value(forHTTPHeaderField: "Content-Type"), "application/zip")
        XCTAssertEqual(zipHTTP.value(forHTTPHeaderField: "Content-Disposition"), "attachment; filename=\"local-ai.zip\"")

        let (_, dmgResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/LocalAI.dmg")!)
        let dmgHTTP = try XCTUnwrap(dmgResp as? HTTPURLResponse)
        XCTAssertEqual(dmgHTTP.statusCode, 200)
        XCTAssertEqual(dmgHTTP.value(forHTTPHeaderField: "Content-Type"), "application/x-apple-diskimage")
        XCTAssertEqual(dmgHTTP.value(forHTTPHeaderField: "Content-Disposition"), "attachment; filename=\"LocalAI.dmg\"")

        switch server.resolveRequestPath("/%2e%2e/etc/passwd") {
        case .forbidden: break
        default: XCTFail("Path traversal should be forbidden")
        }
    }

    func testWebServerSQLiteAPIAuthAndCRUD() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-sqlite-api-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("test.db")
        let cfg = BuiltInWebServerConfig(
            host: "127.0.0.1",
            port: 0,
            rootDirectory: tmp,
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

        // 2. Unauthenticated POST /api/data returns 401
        var unauthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/data/items")!)
        unauthReq.httpMethod = "POST"
        unauthReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        unauthReq.httpBody = Data(#"{"title":"blocked"}"#.utf8)
        let (_, unauthResp) = try await URLSession.shared.data(for: unauthReq)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. Authenticated POST with HTTP Basic Auth returns 201 Created
        let basicToken = Data("testadmin:TestPassword123!".utf8).base64EncodedString()
        var postReq = unauthReq
        postReq.setValue("Basic \(basicToken)", forHTTPHeaderField: "Authorization")
        postReq.httpBody = Data(#"{"title":"hello sqlite","value":42}"#.utf8)
        let (pData, pResp) = try await URLSession.shared.data(for: postReq)
        XCTAssertEqual((pResp as? HTTPURLResponse)?.statusCode, 201)
        let created = try XCTUnwrap(JSONSerialization.jsonObject(with: pData) as? [String: Any])
        let recID = try XCTUnwrap((created["id"] as? NSNumber)?.int64Value)
        XCTAssertEqual(created["collection"] as? String, "items")
        XCTAssertEqual(created["created_by"] as? String, "testadmin")

        // 4. POST /api/auth/login returns Bearer token
        var loginReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/auth/login")!)
        loginReq.httpMethod = "POST"
        loginReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        loginReq.httpBody = Data(#"{"username":"testadmin","password":"TestPassword123!"}"#.utf8)
        let (lData, lResp) = try await URLSession.shared.data(for: loginReq)
        XCTAssertEqual((lResp as? HTTPURLResponse)?.statusCode, 200)
        let loginJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: lData) as? [String: Any])
        let bearer = try XCTUnwrap(loginJSON["token"] as? String)
        XCTAssertFalse(bearer.isEmpty)

        // 5. GET /api/data/items with Bearer token lists our record
        var getReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/data/items")!)
        getReq.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let (gData, gResp) = try await URLSession.shared.data(for: getReq)
        XCTAssertEqual((gResp as? HTTPURLResponse)?.statusCode, 200)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: gData) as? [String: Any])
        XCTAssertEqual(listJSON["count"] as? Int, 1)

        // 6. PUT /api/data/items/<id> updates record
        var putReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/data/items/\(recID)")!)
        putReq.httpMethod = "PUT"
        putReq.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        putReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        putReq.httpBody = Data(#"{"title":"updated","value":99}"#.utf8)
        let (uData, uResp) = try await URLSession.shared.data(for: putReq)
        XCTAssertEqual((uResp as? HTTPURLResponse)?.statusCode, 200)
        let uJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: uData) as? [String: Any])
        XCTAssertEqual((uJSON["data"] as? [String: Any])?["value"] as? Int, 99)

        // 7. DELETE /api/data/items/<id> deletes record
        var delReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/data/items/\(recID)")!)
        delReq.httpMethod = "DELETE"
        delReq.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let (_, dResp) = try await URLSession.shared.data(for: delReq)
        XCTAssertEqual((dResp as? HTTPURLResponse)?.statusCode, 200)

        // 8. Password-protected /api-docs.html requires auth (raw socket avoids Linux libcurl auth-challenge cancellation)
        try "<!doctype html><html><body><h1>Secret API Docs</h1></body></html>"
            .write(to: tmp.appendingPathComponent("api-docs.html"), atomically: true, encoding: .utf8)
        let rawDocsUnauth = try Self.rawHTTPGet(port: port, path: "/api-docs.html")
        XCTAssertTrue(rawDocsUnauth.hasPrefix("HTTP/1.1 401"), "Expected 401 response, got: \(rawDocsUnauth.prefix(120))")
        XCTAssertTrue(rawDocsUnauth.contains("WWW-Authenticate: Basic"))
        var docsAuthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api-docs")!)
        docsAuthReq.setValue("Basic \(basicToken)", forHTTPHeaderField: "Authorization")
        let (docsData, docsAuthResp) = try await URLSession.shared.data(for: docsAuthReq)
        XCTAssertEqual((docsAuthResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(data: docsData, encoding: .utf8)?.contains("Secret API Docs") == true)

        // 9. Stop server (flushes WAL) and verify password is NOT stored in plaintext inside SQLite
        server.stop()
        let dbBytes = try Data(contentsOf: dbURL)
        let rawText = String(decoding: dbBytes, as: UTF8.self)
        XCTAssertFalse(rawText.contains("TestPassword123!"))
        XCTAssertTrue(rawText.contains("pbkdf2_sha256$"))
    }

    func testDesktopAppSettingsConversationsAndLocalOnlyGuard() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-desktop-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try "<!doctype html><title>Zigvee</title>".write(to: tmp.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let memory = MemoryStore(directory: tmp.appendingPathComponent("memory"))
        let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"), memoryStore: memory)

        // Settings: defaults, validated merge, and the API key never leaves the backend.
        XCTAssertEqual(app.loadSettings()["baseURL"] as? String, "http://127.0.0.1:11434")
        try app.updateSettings(["temperature": 9.0, "theme": "neon", "apiKey": "secret-key", "unknown": 1])
        XCTAssertEqual(app.loadSettings()["temperature"] as? Double, 2.0)
        XCTAssertEqual(app.loadSettings()["theme"] as? String, "dark")
        XCTAssertNil(app.publicSettings()["apiKey"])
        XCTAssertEqual(app.publicSettings()["hasApiKey"] as? Bool, true)
        XCTAssertNil(app.loadSettings()["unknown"])

        // Upstream URL building and conversation id validation (no path traversal).
        XCTAssertEqual(DesktopApp.upstreamURL(base: "http://127.0.0.1:11434/", path: "models")?.absoluteString, "http://127.0.0.1:11434/v1/models")
        XCTAssertEqual(DesktopApp.upstreamURL(base: "https://api.example.com/v1", path: "chat/completions")?.absoluteString, "https://api.example.com/v1/chat/completions")
        XCTAssertNil(DesktopApp.upstreamURL(base: "file:///etc/passwd", path: "models"))
        XCTAssertTrue(DesktopApp.isValidConversationID("0b6c2f0e-1a2b-4c3d-8e9f-001122334455"))
        XCTAssertFalse(DesktopApp.isValidConversationID("../../evil"))
        XCTAssertThrowsError(try app.saveConversation(id: "..\\evil", body: [:]))

        try app.saveConversation(id: "chat-1", body: ["title": "Hello", "updatedAt": 10, "messages": [["role": "user", "content": "hi"]]])
        XCTAssertEqual(app.listConversations().first?["title"] as? String, "Hello")
        XCTAssertEqual(app.listConversations().first?["messageCount"] as? Int, 1)

        // Chat payload: system prompt (+ memory) first, only user/assistant turns forwarded.
        try memory.appendEntry(entry: "User prefers concise answers.")
        let payload = try XCTUnwrap(app.buildChatPayload(
            body: ["model": "test-model", "messages": [["role": "system", "content": "ignored"], ["role": "user", "content": "hi"]]],
            settings: app.loadSettings()
        ))
        let sent = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0]["role"] as? String, "system")
        XCTAssertTrue((sent[0]["content"] as? String)?.contains("User prefers concise answers.") == true)
        XCTAssertEqual(payload["stream"] as? Bool, true)
        XCTAssertNil(app.buildChatPayload(body: ["model": "", "messages": []], settings: ["model": ""]))

        // Local-only guard: custom header + loopback Host required, foreign Origin rejected.
        XCTAssertTrue(DesktopApp.isTrustedLocalRequest(headers: ["x-zigvee-desktop": "1", "host": "127.0.0.1:5000"]))
        XCTAssertFalse(DesktopApp.isTrustedLocalRequest(headers: ["host": "127.0.0.1:5000"]))
        XCTAssertFalse(DesktopApp.isTrustedLocalRequest(headers: ["x-zigvee-desktop": "1", "host": "evil.example.com"]))
        XCTAssertFalse(DesktopApp.isTrustedLocalRequest(headers: ["x-zigvee-desktop": "1", "host": "localhost:5000", "origin": "https://evil.example.com"]))

        // End to end through the web server route hook.
        let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp))
        server.routeHandler = { request, fd, server in app.handle(request: request, fd: fd, server: server) }
        try server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.boundPort)"

        let (_, blocked) = try await URLSession.shared.data(for: URLRequest(url: URL(string: "\(base)/desktop-api/state")!))
        XCTAssertEqual((blocked as? HTTPURLResponse)?.statusCode, 403)

        var stateReq = URLRequest(url: URL(string: "\(base)/desktop-api/state")!)
        stateReq.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")
        let (stateData, stateResp) = try await URLSession.shared.data(for: stateReq)
        XCTAssertEqual((stateResp as? HTTPURLResponse)?.statusCode, 200)
        let stateJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: stateData) as? [String: Any])
        XCTAssertEqual(stateJSON["app"] as? String, "Zigvee")
        XCTAssertNil((stateJSON["settings"] as? [String: Any])?["apiKey"])

        var memReq = URLRequest(url: URL(string: "\(base)/desktop-api/memory-append")!)
        memReq.httpMethod = "POST"
        memReq.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")
        memReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        memReq.httpBody = try JSONSerialization.data(withJSONObject: ["topic": "projects", "entry": "Zigvee runs on Windows."])
        let (_, memResp) = try await URLSession.shared.data(for: memReq)
        XCTAssertEqual((memResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(try memory.read(topic: "projects").contains("Zigvee runs on Windows."))

        // Static desktop files are still served by the same server.
        let (indexData, _) = try await URLSession.shared.data(from: URL(string: "\(base)/")!)
        XCTAssertTrue(String(data: indexData, encoding: .utf8)?.contains("Zigvee") == true)
    }

    func testDesktopProvidersTagsFoldersAndTranslators() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-desktop-providers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"),
                             memoryStore: MemoryStore(directory: tmp.appendingPathComponent("memory")),
                             secretsDirectory: tmp.appendingPathComponent("secrets"))

        // Tags: trimmed, '#' stripped, case-insensitive de-dupe; folder ids validated.
        XCTAssertEqual(DesktopApp.normalizeTags([" #Work ", "work", "ideas#", "", "#"]), ["Work", "ideas"])
        try app.saveConversation(id: "chat-1", body: ["title": "T", "updatedAt": 5, "tags": ["#a", "A", "b"], "folderId": "../x", "pinned": true, "messages": []])
        let summary = try XCTUnwrap(app.listConversations().first)
        XCTAssertEqual(summary["tags"] as? [String], ["a", "b"])
        XCTAssertEqual(summary["folderId"] as? String, "")
        XCTAssertEqual(summary["pinned"] as? Bool, true)
        let folders = try app.saveFolders([["id": "f-1", "name": "  Projects ", "colorHex": "#2f80ed"], ["id": "../bad", "name": "x"], ["id": "f-2", "name": ""]])
        XCTAssertEqual(folders.count, 1)
        XCTAssertEqual(app.loadFolders().first?["name"] as? String, "Projects")
        XCTAssertEqual(app.loadFolders().first?["colorHex"] as? String, "#2F80ED")

        // External API keys live inside zigvee.db and are only ever reported as hasKey.
        try app.updateProvider(.gemini, apiKey: "  test-gemini-key ", model: "gemini-2.5-flash")
        XCTAssertEqual(app.apiKey(for: .gemini), "test-gemini-key")
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.databaseURL.path))
        let stateJSON = String(data: try JSONSerialization.data(withJSONObject: app.providersState()), encoding: .utf8) ?? ""
        XCTAssertFalse(stateJSON.contains("test-gemini-key"))
        let listed = try XCTUnwrap(app.providersState()["providers"] as? [[String: Any]])
        XCTAssertEqual(listed.first(where: { ($0["id"] as? String) == "gemini" })?["hasKey"] as? Bool, true)
        XCTAssertEqual(listed.first(where: { ($0["id"] as? String) == "claude" })?["ready"] as? Bool, false)
        try app.updateSettings(["provider": "claude", "agyMode": "rm -rf", "sortOrder": "titleAZ"])
        XCTAssertEqual(app.loadSettings()["provider"] as? String, "claude")
        XCTAssertEqual(app.loadSettings()["agyMode"] as? String, "plan")
        try app.updateSettings(["provider": "nope"])
        XCTAssertEqual(app.loadSettings()["provider"] as? String, "claude")

        // Chat routing: missing key is a clear error; Gemini gets its own URL, header and translator.
        let body: [String: Any] = ["provider": "claude", "messages": [["role": "user", "content": "hi"]]]
        if case .failure(_, let message) = app.planChat(body: body, settings: app.loadSettings()) {
            XCTAssertTrue(message.contains("Anthropic Claude API key"))
        } else {
            XCTFail("Expected a missing-key failure for Claude.")
        }
        let image: [String: Any] = ["mime": "image/png", "base64": "QUJD"]
        let geminiBody: [String: Any] = ["provider": "gemini", "model": "gemini-2.5-flash",
                                         "messages": [["role": "user", "content": "look", "images": [image, ["mime": "text/html", "base64": "x"]]]]]
        if case .relay(let request, let translator, _) = app.planChat(body: geminiBody, settings: app.loadSettings()) {
            XCTAssertEqual(request.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-gemini-key")
            XCTAssertNotNil(translator)
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            let parts = try XCTUnwrap((sent["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]])
            XCTAssertEqual(parts.count, 2) // text + the one valid image
            XCTAssertNotNil(sent["systemInstruction"])
        } else {
            XCTFail("Expected a relay plan for Gemini.")
        }

        // Payload builders.
        let turns: [[String: Any]] = [["role": "system", "content": "sys"], ["role": "user", "content": "hi", "image_attachments": [["mime_type": "image/png", "base64": "QUJD"]]]]
        let reasoning = DesktopChatPayloads.openAI(model: "o4-mini", messages: turns, temperature: 0.7, topP: 0.9, maxTokens: 100, strictOpenAI: true)
        XCTAssertEqual(reasoning["max_completion_tokens"] as? Int, 100)
        XCTAssertNil(reasoning["temperature"])
        let local = DesktopChatPayloads.openAI(model: "o4-mini", messages: turns, temperature: 0.7, topP: 0.9, maxTokens: 100, strictOpenAI: false)
        XCTAssertEqual(local["max_tokens"] as? Int, 100)
        XCTAssertNotNil(((local["messages"] as? [[String: Any]])?[1]["content"] as? [[String: Any]])?.last?["image_url"])
        let claude = DesktopChatPayloads.anthropic(model: "claude-sonnet-5-5", messages: turns, temperature: 1.6, maxTokens: 64)
        XCTAssertEqual(claude["system"] as? String, "sys")
        XCTAssertEqual(claude["temperature"] as? Double, 1.0)
        XCTAssertEqual(((claude["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first?["type"] as? String, "image")

        // SSE translation -> OpenAI-style chunks (split mid-line to exercise buffering).
        func text(_ data: Data) -> String { String(data: data, encoding: .utf8) ?? "" }
        let gemini = SSETranslator(kind: .gemini)
        let geminiLine = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"plan\",\"thought\":true},{\"text\":\"Hello\"}]}}],\"usageMetadata\":{\"promptTokenCount\":7,\"candidatesTokenCount\":3}}\r\n\r\n"
        let half = geminiLine.index(geminiLine.startIndex, offsetBy: 40)
        XCTAssertEqual(text(gemini.feed(Data(geminiLine[..<half].utf8))), "")
        let geminiOut = text(gemini.feed(Data(geminiLine[half...].utf8)))
        XCTAssertTrue(geminiOut.contains("\"reasoning_content\":\"plan\""))
        XCTAssertTrue(geminiOut.contains("\"content\":\"Hello\""))
        let geminiEnd = text(gemini.finish())
        XCTAssertTrue(geminiEnd.contains("\"prompt_tokens\":7") && geminiEnd.contains("\"completion_tokens\":3") && geminiEnd.hasSuffix("data: [DONE]\n\n"))

        let anthropic = SSETranslator(kind: .claude)
        var claudeOut = text(anthropic.feed(Data("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":11}}}\n\n".utf8)))
        claudeOut += text(anthropic.feed(Data("data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}\n".utf8)))
        claudeOut += text(anthropic.feed(Data("data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":2}}\n".utf8)))
        claudeOut += text(anthropic.feed(Data("data: {\"type\":\"error\",\"error\":{\"message\":\"overloaded\"}}\n".utf8)))
        XCTAssertTrue(claudeOut.contains("\"content\":\"Hi\"") && claudeOut.contains("overloaded"))
        XCTAssertTrue(text(anthropic.finish()).contains("\"prompt_tokens\":11"))

        // MCP endpoints and the Antigravity CLI bridge.
        XCTAssertEqual(DesktopApp.mcpEndpoints(from: "http://10.0.0.5:8765/mcp/")?.baseURL.absoluteString, "http://10.0.0.5:8765")
        XCTAssertEqual(DesktopApp.mcpEndpoints(from: "https://host.example")?.mcpURL.absoluteString, "https://host.example/mcp")
        XCTAssertNil(DesktopApp.mcpEndpoints(from: "ftp://host"))
        XCTAssertThrowsError(try app.saveMCPServer(id: nil, fields: ["name": "Bad", "url": "not a url"]))
        let args = DesktopAgy.buildArguments(prompt: "hi", model: "gemini-4-neon-high", effort: "high", mode: "bogus", conversationID: "abc-1", addDirectory: nil)
        XCTAssertEqual(args, ["--output-format", "stream-json", "--mode", "plan", "--model", "gemini-4-neon-high", "--conversation", "abc-1", "--print=hi"])
        XCTAssertTrue(DesktopAgy.buildArguments(prompt: "hi", model: "default", effort: "low", mode: "auto", conversationID: nil, addDirectory: nil).contains("--effort"))
        let step = DesktopAgy.parseStreamLine("{\"event\":\"step_update\",\"step_update\":{\"conversation_id\":\"c-9\",\"text_delta\":\"yo\"}}")
        XCTAssertEqual(step?.text, "yo")
        XCTAssertEqual(step?.conversationID, "c-9")
        XCTAssertEqual(DesktopAgy.parseModelsOutput("Fetching available models...\nmodel-a   Model A\nmodel-b\tModel B\n").map { $0.id }, ["default", "model-a", "model-b"])

        // Claude CLI bridge: prompt goes on stdin, never in argv; bypassPermissions cannot be selected.
        XCTAssertEqual(DesktopClaudeCLI.buildArguments(model: "opus", effort: "high", mode: "bypassPermissions", sessionID: "0b6c2f0e-1a2b-4c3d-8e9f-001122334455"),
                       ["--print", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--permission-mode", "manual",
                        "--model", "opus", "--effort", "high", "--resume", "0b6c2f0e-1a2b-4c3d-8e9f-001122334455"])
        XCTAssertFalse(DesktopClaudeCLI.buildArguments(model: "default", effort: "default", mode: "plan", sessionID: nil).contains("--model"))
        XCTAssertFalse(DesktopClaudeCLI.buildArguments(model: "x --dangerously-skip-permissions", effort: "default", mode: "plan", sessionID: nil).contains("--model"))
        let claudeDelta = DesktopClaudeCLI.parseStreamLine("{\"type\":\"stream_event\",\"session_id\":\"s-1\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}}")
        XCTAssertEqual(claudeDelta?.text, "Hi")
        XCTAssertEqual(claudeDelta?.conversationID, "s-1")
        XCTAssertEqual(DesktopClaudeCLI.parseStreamLine("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"name\":\"Read\"}}}")?.thinking, "[Read] ")
        let claudeResult = DesktopClaudeCLI.parseStreamLine("{\"type\":\"result\",\"is_error\":false,\"result\":\"Hi\",\"usage\":{\"input_tokens\":3,\"cache_read_input_tokens\":10,\"output_tokens\":2}}")
        XCTAssertEqual(claudeResult?.finalResponse, "Hi")
        XCTAssertEqual(claudeResult?.inputTokens, 13)
        XCTAssertEqual(DesktopClaudeCLI.parseStreamLine("{\"type\":\"result\",\"is_error\":true,\"result\":\"Not logged in\"}")?.error, "Not logged in")
        try app.updateSettings(["provider": "claudecli", "claudeCliMode": "bypassPermissions"])
        XCTAssertEqual(app.loadSettings()["provider"] as? String, "claudecli")
        XCTAssertEqual(app.loadSettings()["claudeCliMode"] as? String, "manual")

        // Studio helpers + media library.
        XCTAssertTrue(StudioCatalog.effectiveCaption(caption: "pop anthem, male lead vocals", instrumental: false, vocalGender: "female").hasPrefix("female vocalist"))
        XCTAssertFalse(StudioCatalog.effectiveCaption(caption: "pop anthem, female lead vocals, synths", instrumental: true, vocalGender: "").lowercased().contains("vocals"))
        XCTAssertTrue(StudioCatalog.lyriaPrompt(caption: "lofi", lyrics: "la", instrumental: true, seconds: 30, bpm: 82, keyScale: "F Major",
                                                timeSignature: "4/4", vocalGender: "", vocalLanguage: "en").contains("Strictly instrumental"))
        XCTAssertEqual(StudioCatalog.sanitizeFileName("  My: Song / v2?  ", fallback: "music"), "My Song v2")
        XCTAssertEqual(StudioCatalog.sanitizeFileName("///", fallback: "music"), "music")
        let wav = StudioCatalog.audioFile(data: Data(repeating: 0, count: 8), mimeType: "audio/L16;codec=pcm;rate=24000")
        XCTAssertEqual(wav.ext, "wav")
        XCTAssertEqual(wav.data.count, 44 + 8)
        XCTAssertEqual(String(data: wav.data.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertFalse(text(try JSONSerialization.data(withJSONObject: StudioCatalog.payload())).contains("ACE"))
        XCTAssertThrowsError(try app.startStudioJob(body: ["kind": "music", "model": "lyria-4", "prompt": "  "]))

        let first = try app.addLibraryItem(kind: "music", data: Data("abc".utf8), ext: "mp3", title: "Night Drive", fields: ["prompt": "synthwave"])
        let second = try app.addLibraryItem(kind: "music", data: Data("defg".utf8), ext: "mp3", title: "Night Drive", fields: [:])
        XCTAssertEqual(first["file"] as? String, "Night Drive.mp3")
        XCTAssertEqual(second["file"] as? String, "Night Drive-2.mp3")
        XCTAssertEqual(app.loadLibrary().first?["id"] as? String, second["id"] as? String)
        let stored = try XCTUnwrap(app.libraryFile(id: try XCTUnwrap(first["id"] as? String)))
        XCTAssertEqual(stored.mime, "audio/mpeg")
        XCTAssertEqual(try Data(contentsOf: stored.url), Data("abc".utf8))
        try app.deleteLibraryItem(id: try XCTUnwrap(first["id"] as? String))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.url.path))
        XCTAssertEqual(app.loadLibrary().count, 1)
    }

    /// End to end against a fake external MCP server: discovery, streamed chat, Music Studio and Picture Studio jobs.
    func testDesktopMCPServerChatAndStudiosEndToEnd() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-desktop-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try "<!doctype html><title>Zigvee</title>".write(to: tmp.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        // Fake MCP host: JSON-RPC at /mcp plus the REST endpoints the Mac app's MCP clients use.
        let upstream = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp))
        upstream.routeHandler = { request, fd, server in
            let path = request.target.split(separator: "?").first.map(String.init) ?? ""
            let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] ?? [:]
            guard request.headers["authorization"] == "Bearer mcp-secret" else {
                server.sendJSON(fd: fd, status: 401, reason: "Unauthorized", object: ["error": ["message": "bad key"]], extraHeaders: [:])
                return true
            }
            switch path {
            case "/mcp":
                let method = (json["method"] as? String) ?? ""
                let result: [String: Any] = method == "initialize"
                    ? ["serverInfo": ["name": "FakeMCP", "version": "1.2"]]
                    : ["tools": [["name": "generate_image"], ["name": "disk_usage"]]]
                server.sendJSON(fd: fd, status: 200, reason: "OK", object: ["jsonrpc": "2.0", "id": json["id"] ?? 1, "result": result], extraHeaders: [:])
            case "/v1/models":
                server.sendJSON(fd: fd, status: 200, reason: "OK", object: ["data": [["id": "remote-model"]]], extraHeaders: [:])
            case "/v1/chat/completions":
                let model = (json["model"] as? String) ?? "?"
                let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"pong from \(model)\"}}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":3}}\n\ndata: [DONE]\n\n"
                server.sendResponse(fd: fd, status: 200, reason: "OK", contentType: "text/event-stream", extraHeaders: [:], body: Data(sse.utf8), headOnly: false)
            case "/v1/audio/generations":
                server.sendJSON(fd: fd, status: 200, reason: "OK", object: ["b64_audio": Data("FAKEWAV".utf8).base64EncodedString(), "format": "wav"], extraHeaders: [:])
            case "/v1/images/generations":
                server.sendJSON(fd: fd, status: 200, reason: "OK", object: ["data": [["b64_json": Data("FAKEPNG".utf8).base64EncodedString()]], "model": "sd-remote"], extraHeaders: [:])
            default:
                server.sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["error": "nope"], extraHeaders: [:])
            }
            return true
        }
        try upstream.start()
        defer { upstream.stop() }

        let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"), memoryStore: MemoryStore(directory: tmp.appendingPathComponent("memory")))
        let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp))
        server.routeHandler = { request, fd, server in app.handle(request: request, fd: fd, server: server) }
        try server.start()
        defer { server.stop() }

        func call(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> (status: Int, data: Data) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.boundPort)/desktop-api/\(path)")!)
            request.httpMethod = method
            request.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        }
        func object(_ data: Data) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // Add the server; the key must not come back.
        let added = try await call("POST", "mcp-servers", ["name": "Lab", "url": "http://127.0.0.1:\(upstream.boundPort)/mcp", "apiKey": "mcp-secret"])
        XCTAssertEqual(added.status, 200)
        XCTAssertFalse(String(data: added.data, encoding: .utf8)?.contains("mcp-secret") ?? true)
        let serverID = try XCTUnwrap(try object(added.data)["id"] as? String)

        let tested = try object(try await call("POST", "mcp-servers/\(serverID)/test", [:]).data)
        XCTAssertEqual(tested["online"] as? Bool, true)
        XCTAssertEqual(tested["serverInfo"] as? String, "FakeMCP v1.2")
        XCTAssertEqual(tested["models"] as? [String], ["remote-model"])
        XCTAssertEqual(app.mcpServer(id: serverID)?["modelName"] as? String, "remote-model")

        let models = try object(try await call("GET", "models?provider=mcp%3A\(serverID)").data)
        XCTAssertEqual(models["models"] as? [String], ["remote-model"])

        let selected = try await call("POST", "select-model", ["provider": "mcp:\(serverID)", "model": "remote-model"])
        XCTAssertEqual(selected.status, 200)
        XCTAssertEqual(app.loadSettings()["provider"] as? String, "mcp:\(serverID)")

        // Streamed chat through the MCP server's OpenAI-compatible endpoint.
        let chat = try await call("POST", "chat", ["provider": "mcp:\(serverID)", "messages": [["role": "user", "content": "ping"]]])
        XCTAssertEqual(chat.status, 200)
        let stream = String(data: chat.data, encoding: .utf8) ?? ""
        XCTAssertTrue(stream.contains("pong from remote-model"))
        XCTAssertTrue(stream.contains("[DONE]"))

        // Studio jobs via the MCP engines.
        func runJob(_ body: [String: Any]) async throws -> [String: Any] {
            let started = try await call("POST", "studio/generate", body)
            XCTAssertEqual(started.status, 200, String(data: started.data, encoding: .utf8) ?? "")
            let jobID = try XCTUnwrap(try object(started.data)["jobId"] as? String)
            for _ in 0..<100 {
                let polled = try object(try await call("GET", "studio/jobs/\(jobID)").data)
                let job = try XCTUnwrap(polled["job"] as? [String: Any])
                if (job["done"] as? Bool) == true { return job }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTFail("Studio job did not finish.")
            return [:]
        }
        let song = try await runJob(["kind": "music", "model": "mcp-music-server", "mcpServerId": serverID, "prompt": "lofi beats", "title": "Test Song", "instrumental": true, "duration": 20])
        XCTAssertNil(song["error"])
        let songItem = try XCTUnwrap(song["item"] as? [String: Any])
        XCTAssertEqual(songItem["file"] as? String, "Test Song.wav")
        let songFile = try await call("GET", "studio/file/\(try XCTUnwrap(songItem["id"] as? String))")
        XCTAssertEqual(songFile.data, Data("FAKEWAV".utf8))

        let picture = try await runJob(["kind": "image", "model": "mcp-server", "mcpServerId": serverID, "prompt": "a red fox", "aspect": "16:9"])
        XCTAssertEqual((picture["item"] as? [String: Any])?["modelName"] as? String, "sd-remote")

        let libraryJSON = try object(try await call("GET", "studio/library").data)
        let library = try XCTUnwrap(libraryJSON["items"] as? [[String: Any]])
        XCTAssertEqual(library.count, 2)

        // Cloud engines without a key fail with a clear message instead of calling out.
        let noKey = try await runJob(["kind": "music", "model": "lyria-4", "prompt": "anthem"])
        XCTAssertTrue((noKey["error"] as? String)?.contains("Gemini API key") == true)

        let removed = try await call("DELETE", "mcp-servers/\(serverID)")
        XCTAssertEqual(removed.status, 200)
        XCTAssertTrue(app.loadMCPServers().isEmpty)
    }

    private static func rawHTTPGet(port: UInt16, path: String) throws -> String {
        #if os(Windows)
        let fd = zvTCPSocket()
        #elseif os(Linux)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else {
            throw NSError(domain: "LinuxCoreTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }
        #if os(Windows)
        defer { zigvee.close(fd) } // Winsock closesocket shim (plain `close` is ambiguous with ucrt here)
        #else
        defer { close(fd) }
        #endif

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            throw NSError(domain: "LinuxCoreTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "connect() failed"])
        }

        let req = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
        let reqBytes = Array(req.utf8)
        _ = reqBytes.withUnsafeBytes { buf in
            send(fd, buf.baseAddress, buf.count, 0)
        }

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            response.append(contentsOf: chunk[0..<n])
        }
        return String(decoding: response, as: UTF8.self)
    }

    func testUnifiedZigveeSQLiteDatabaseAndLegacyMigration() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-unified-db-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dbURL = tmp.appendingPathComponent("zigvee.db")

        // 1. Direct ZigveeDatabase CRUD across all unified tables + reopen persistence
        do {
            let db = try ZigveeDatabase(url: dbURL)
            #if !os(Windows)
            let attrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            #endif

            try db.setKV(namespace: "test", key: "theme", json: "\"dark\"")
            XCTAssertEqual(db.getKV(namespace: "test", key: "theme"), "\"dark\"")

            try db.upsertAPIKey(provider: "gemini", apiKey: "gem-secret", selectedModel: "gemini-2.5-flash")
            XCTAssertEqual(db.getAPIKey(provider: "gemini")?.apiKey, "gem-secret")

            try db.upsertMCPServer(id: "srv-1", name: "Local MCP", url: "http://127.0.0.1:8090/mcp", apiKey: "k1", modelName: "qwen", enabled: true)
            XCTAssertEqual(db.listMCPServers().first?["name"] as? String, "Local MCP")

            try db.upsertMemoryNote(topic: "MEMORY.md", content: "# Zigvee Memory\n\n- Likes Swift\n")
            XCTAssertTrue(db.getMemoryNote(topic: "MEMORY.md")?.content.contains("Likes Swift") == true)

            try db.replaceFolders([["id": "f1", "name": "Work", "colorHex": "#2F80ED", "icon": "briefcase"]])
            XCTAssertEqual(db.listFolders().first?["colorHex"] as? String, "#2F80ED")

            try db.upsertConversation(id: "c1", title: "SQLite Plan", folderId: "f1", provider: "local", model: "qwen", pinned: true, tagsJSON: "[\"db\"]", payloadJSON: "{\"id\":\"c1\",\"messages\":[{\"role\":\"user\",\"content\":\"zigvee.db rocks\"}]}")
            XCTAssertEqual(db.searchConversations(query: "zigvee.db").count, 1)

            try db.upsertMediaItem(id: "m1", kind: "music", title: "Anthem", prompt: "synthwave", model: "local", filePath: "Anthem.mp3", metadataJSON: "{\"id\":\"m1\"}", favorite: true)
            XCTAssertEqual(db.listMediaItems(kind: "music").count, 1)

            try db.replaceSingerProfiles([(id: "s1", name: "Zigvee", payloadJSON: "{\"id\":\"s1\",\"name\":\"Zigvee\"}")])
            XCTAssertEqual(db.listSingerProfilePayloads().count, 1)

            try db.insertTokenUsage(provider: "local", model: "qwen", promptTokens: 50, completionTokens: 25)
            try db.insertToolLog(toolName: "save_memory", status: "ok", summary: "Saved")

            try db.upsertMCPTask(id: "task-1", kind: "music", label: "Song", prompt: "pop", status: "completed", stage: "Done", createdAt: "2026-12-25T20:00:00Z", startedAt: "2026-12-25T20:00:01Z", finishedAt: "2026-12-25T20:05:00Z")
            XCTAssertEqual(db.listRecentMCPTasks().first?["id"] as? String, "task-1")
            db.close()
        }

        // Reopen and verify WAL persistence
        do {
            let reopened = try ZigveeDatabase(url: dbURL)
            XCTAssertEqual(reopened.getAPIKey(provider: "gemini")?.apiKey, "gem-secret")
            XCTAssertEqual(reopened.listRecentMCPTasks().count, 1)
            reopened.close()
        }

        // 2. Automatic one-time migration from legacy JSON & Markdown files into zigvee.db
        let legacyRoot = tmp.appendingPathComponent("legacy")
        let legacyMemDir = legacyRoot.appendingPathComponent("memory")
        let legacyDataDir = legacyRoot.appendingPathComponent("desktop")
        let legacyConvDir = legacyDataDir.appendingPathComponent("conversations")
        let legacySecretsDir = legacyRoot.appendingPathComponent("secrets")
        try FileManager.default.createDirectory(at: legacyMemDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyConvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacySecretsDir, withIntermediateDirectories: true)

        try "# Zigvee Memory\n\n- Legacy note migrated\n".write(to: legacyMemDir.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        try "{\"theme\":\"light\"}".write(to: legacyDataDir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        try "{\"keys\":{\"openai\":\"sk-legacy-123\"},\"models\":{\"openai\":\"gpt-4o\"}}".write(to: legacySecretsDir.appendingPathComponent("api_keys.json"), atomically: true, encoding: .utf8)
        try "{\"id\":\"old-chat\",\"title\":\"Old Chat\",\"updatedAt\":1000,\"messages\":[{\"role\":\"user\",\"content\":\"hello legacy\"}]}".write(to: legacyConvDir.appendingPathComponent("old-chat.json"), atomically: true, encoding: .utf8)

        let migratedMemory = MemoryStore(directory: legacyMemDir)
        XCTAssertTrue(try migratedMemory.read().contains("Legacy note migrated"))

        let migratedApp = DesktopApp(dataDirectory: legacyDataDir, memoryStore: migratedMemory, secretsDirectory: legacySecretsDir)
        XCTAssertEqual(migratedApp.loadSettings()["theme"] as? String, "light")
        XCTAssertEqual(migratedApp.apiKey(for: .openai), "sk-legacy-123")
        XCTAssertEqual(migratedApp.loadConversation(id: "old-chat")?["title"] as? String, "Old Chat")
        XCTAssertEqual(migratedApp.searchConversations("hello legacy"), ["old-chat"])
    }

    func testModelOptimizerGGUFInspectionQuantizationPruningAndLocalRAGFTS5() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-opt-rag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. IEEE-754 F16, GGML Q8_0 32-element block quantization, and magnitude pruning math
        let samples: [Float] = (0..<64).map { Float($0 - 32) * 0.05 }
        let f16Bytes = GGMLQuantMath.quantizeF16(samples)
        XCTAssertEqual(f16Bytes.count, samples.count * 2)
        let f16Back = GGMLQuantMath.dequantizeF16(f16Bytes, count: samples.count)
        for (a, b) in zip(samples, f16Back) { XCTAssertEqual(a, b, accuracy: 0.005) }

        let q8Bytes = GGMLQuantMath.quantizeQ8_0(samples)
        XCTAssertEqual(q8Bytes.count, 2 * 34) // 2 blocks of 32 floats
        let q8Back = GGMLQuantMath.dequantizeQ8_0(q8Bytes, count: samples.count)
        for (a, b) in zip(samples, q8Back) { XCTAssertEqual(a, b, accuracy: 0.03) }

        var weights: [Float] = [0.01, -0.02, 0.5, -0.8, 0.03, 1.2, -0.04, 0.9, -1.1, 0.7]
        let pruned = GGMLQuantMath.pruneMagnitude(&weights, ratio: 0.3)
        XCTAssertGreaterThanOrEqual(pruned.zeroed, 3)
        XCTAssertEqual(weights.filter { $0 == 0 }.count, pruned.zeroed)

        // 2. Real GGUF v3 creation -> inspection -> Pure-Swift Q8_0 + 20% pruning + F16 optimization
        let miniModel = DesktopLlamaModel(preset: "micro", contextLength: 128)
        let rawGGUF = tmp.appendingPathComponent("mini-f32.gguf")
        try miniModel.ggufData(name: "mini-test", author: "Zigvee").write(to: rawGGUF)

        let inspected = try GGUFInspector.inspect(url: rawGGUF)
        XCTAssertEqual(inspected.architecture, "llama")
        XCTAssertEqual(inspected.modelName, "mini-test")
        XCTAssertEqual(inspected.dominantQuantType, "F32")
        XCTAssertTrue(inspected.isPureF32OrF16)
        XCTAssertGreaterThan(inspected.totalParameters, 100_000)

        let q8URL = tmp.appendingPathComponent("mini-q8.gguf")
        let q8Res = try GGUFOptimizer.optimize(inputURL: rawGGUF, outputURL: q8URL, format: .q8_0, pruneRatio: 0.2)
        XCTAssertLessThan(q8Res.optimizedBytes, q8Res.originalBytes / 2)
        XCTAssertGreaterThan(q8Res.weightsPruned, 10_000)
        let inspectedQ8 = try GGUFInspector.inspect(url: q8URL)
        XCTAssertEqual(inspectedQ8.dominantQuantType, "Q8_0")

        let f16URL = tmp.appendingPathComponent("mini-f16.gguf")
        let f16Res = try GGUFOptimizer.optimize(inputURL: rawGGUF, outputURL: f16URL, format: .f16, pruneRatio: 0.0)
        XCTAssertLessThan(f16Res.optimizedBytes, Int64(Double(f16Res.originalBytes) * 0.6))
        XCTAssertEqual(try GGUFInspector.inspect(url: f16URL).dominantQuantType, "F16")

        // 3. ModelBenchmarkRecord persistence in zigvee.db
        let dbURL = tmp.appendingPathComponent("zigvee.db")
        let db = try ZigveeDatabase(url: dbURL)
        let rec = ModelBenchmarkRecord(
            id: "bench-test1", modelName: "mini-q8", modelPath: q8URL.path, quantType: "Q8_0",
            fileSizeBytes: q8Res.optimizedBytes, ctxSize: 2048, promptTokens: 40, generatedTokens: 64,
            promptTokPerSec: 120.5, genTokPerSec: 42.3, ttftMs: 180, elapsedSeconds: 1.5,
            hostPlatform: "test", createdAt: "2026-12-25T23:00:00Z"
        )
        try db.insertModelBenchmark(rec)
        XCTAssertEqual(db.listModelBenchmarks().first?.genTokPerSec, 42.3)

        // 4. SQLite FTS5 + Local RAG Search across memory, conversations, and local files + search_knowledge tool
        let memStore = MemoryStore(directory: tmp.appendingPathComponent("mem"), databaseURL: dbURL)
        _ = try memStore.appendEntry(topic: "architecture", entry: "Zigvee uses SQLite WAL mode and FTS5 BM25 ranking for fast offline retrieval.")
        try db.upsertConversation(
            id: "rag-chat-1",
            title: "Raspberry Pi Audio",
            payloadJSON: "{\"id\":\"rag-chat-1\",\"title\":\"Raspberry Pi Audio\",\"messages\":[{\"role\":\"user\",\"content\":\"How does tiled VAE prevent OOM spikes on ARM64?\"}]}"
        )
        let docsDir = tmp.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try "# Zigvee Optimization Guide\n\nQuantizing F32 models to GGML Q8_0 shrinks disk footprint by nearly 3.8x while keeping perplexity tight.\n".write(
            to: docsDir.appendingPathComponent("guide.md"), atomically: true, encoding: .utf8
        )

        let summary = try LocalRAG.rebuildIndex(database: db, folders: [docsDir])
        XCTAssertEqual(summary.memoryNotesIndexed, 1)
        XCTAssertEqual(summary.conversationsIndexed, 1)
        XCTAssertEqual(summary.filesIndexed, 1)
        XCTAssertGreaterThanOrEqual(summary.totalChunks, 3)

        let hits = LocalRAG.search(query: "GGML Q8_0 perplexity!", database: db)
        XCTAssertEqual(hits.first?.sourceType, "file")
        XCTAssertEqual(hits.first?.title, "guide.md")

        let chatHits = LocalRAG.search(query: "tiled VAE ARM64", database: db, sourceType: "chat")
        XCTAssertEqual(chatHits.first?.sourceId, "rag-chat-1")

        let (toolRes, _) = LocalTools.execute(name: "search_knowledge", args: ["query": "BM25 offline retrieval"], memoryStore: memStore)
        XCTAssertTrue(toolRes.contains("architecture.md"))
        db.close()
    }

    func testSwiftAutoLoopDatabaseFeatureTrackerSavingsAndGuardrails() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-autoloop-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. CLI flags parse cleanly
        let opts = try CLIOptions.parse(["zigvee", "--autoloop", "--overnight", "--hours", "8", "--max-iterations", "25", "--autoloop-branch", "autoloop/test"])
        XCTAssertTrue(opts.autoloop)
        XCTAssertTrue(opts.autoloopOvernight)
        XCTAssertEqual(opts.autoloopHours, 8.0, accuracy: 0.001)
        XCTAssertEqual(opts.autoloopMaxIterations, 25)
        XCTAssertEqual(opts.autoloopBranch, "autoloop/test")

        // 2. autoloop_features + localTokenSavingsSummary + Episodic Swift Memory in zigvee.db
        let db = try ZigveeDatabase(url: tmp.appendingPathComponent("zigvee.db"))
        try db.upsertAutoLoopFeature(id: "idea_1", title: "Fast Search", category: "feature", status: "proposed", targetFile: "zigvee/LocalRAG.swift")
        XCTAssertEqual(db.listAutoLoopFeatures().first?["title"] as? String, "Fast Search")

        try db.insertAutoLoopError(
            taskID: "task_1",
            taskTitle: "Test Task",
            targetFile: "Tests/ZigveeLinuxTests/LocalAILoopTests.swift",
            attempt: 2,
            stage: "swift_test",
            model: "Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf",
            errorSummary: "error: cannot find 'Foo' in scope",
            errorDetail: "full output",
            candidateSnippet: "let x = Foo()"
        )
        let errs = db.listAutoLoopErrors(limit: 10)
        XCTAssertEqual(errs.count, 1)
        XCTAssertEqual(errs.first?["stage"] as? String, "swift_test")
        XCTAssertEqual(db.autoLoopErrorCountsByStage()["swift_test"], 1)
        XCTAssertEqual(db.tableCounts()["autoloop_errors"], 1)

        try db.insertTokenUsage(provider: "local-autoloop", model: "qwen", promptTokens: 100_000, completionTokens: 20_000)
        let savings = db.localTokenSavingsSummary()
        XCTAssertEqual(savings.requests, 1)
        XCTAssertEqual(savings.totalTokens, 120_000)
        XCTAssertEqual(savings.estimatedUSDSaved, 0.60, accuracy: 0.01)

        AutoLoop.ensureSeedLessons(database: db)
        XCTAssertGreaterThanOrEqual(AutoLoop.loadLessons(database: db).count, 5)
        let derived = try XCTUnwrap(AutoLoop.deriveLessonFromError(taskID: "t1", errorSummary: "cannot convert value of type '[Double]' to expected argument type '[Float]'"))
        XCTAssertTrue(derived.contains("[Float]"))

        // 3. preserve_search anti-deletion guardrail rejects accidental line drops
        let sampleURL = tmp.appendingPathComponent("sample.swift")
        try "lineA\nlineB\n".write(to: sampleURL, atomically: true, encoding: .utf8)
        let blocked = AutoLoop.applySearchReplace(fileURL: sampleURL, search: "lineA\nlineB", replace: "lineA\nlineC", preserveSearch: true)
        XCTAssertFalse(blocked.ok)
        let allowed = AutoLoop.applySearchReplace(fileURL: sampleURL, search: "lineA\nlineB", replace: "lineA\nlineB\nlineC", preserveSearch: true)
        XCTAssertTrue(allowed.ok)
        db.close()
    }

    func testMCPServerThreeLevelHotCodeSwapUpgradesAndPatching() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-hotswap-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let memDir = tmp.appendingPathComponent("memory")
        let hotDir = tmp.appendingPathComponent("hot_runtime")
        let mem = MemoryStore(directory: memDir)

        let server = BuiltInMCPServer(
            config: BuiltInMCPServerConfig(
                host: "127.0.0.1",
                port: 0,
                apiKey: "",
                serverName: "zigvee-hotswap-test",
                hotStorageDir: hotDir
            ),
            memoryStore: mem
        ) { nil }
        try server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.boundPort)"

        func httpJSON(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "\(base)\(path)")!)
            req.httpMethod = method
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return (code, json)
        }

        // --- Level 1: Module-Level Hot Code Swapping (BEAM Current/Old + Purge + code_change/3) ---
        #if !os(Windows)
        if HotSwapRuntimeInfo.findSwiftc() != nil {
            let srcV1 = """
            import Foundation
            @_cdecl("zigvee_module_version")
            public func zigvee_module_version() -> UnsafePointer<CChar>? { return UnsafePointer(strdup("1.0.0")) }
            @_cdecl("zigvee_module_invoke")
            public func zigvee_module_invoke(_ action: UnsafePointer<CChar>?, _ payload: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
                let act = action.map { String(cString: $0) } ?? ""
                return strdup("v1:\\(act)")
            }
            """
            let srcV2 = """
            import Foundation
            @_cdecl("zigvee_module_invoke")
            public func zigvee_module_invoke(_ action: UnsafePointer<CChar>?, _ payload: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
                let act = action.map { String(cString: $0) } ?? ""
                return strdup("v2:\\(act)")
            }
            @_cdecl("zigvee_module_code_change")
            public func zigvee_module_code_change(_ fromVer: UnsafePointer<CChar>?, _ stateJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
                let from = fromVer.map { String(cString: $0) } ?? ""
                return strdup("{\\"migrated_from\\":\\"\\(from)\\",\\"schema\\":2}")
            }
            """
            let srcV3 = """
            import Foundation
            @_cdecl("zigvee_module_invoke")
            public func zigvee_module_invoke(_ action: UnsafePointer<CChar>?, _ payload: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
                let act = action.map { String(cString: $0) } ?? ""
                return strdup("v3:\\(act)")
            }
            """

            // Load v1 -> Current = 1.0.0, Old = nil
            let (c1, j1) = try await httpJSON("POST", "/api/v1/hot/load", body: [
                "name": "greeter",
                "version": "1.0.0",
                "swift_source": srcV1
            ])
            XCTAssertEqual(c1, 200)
            XCTAssertEqual((j1["current"] as? [String: Any])?["version"] as? String, "1.0.0")

            let (ci1, ji1) = try await httpJSON("POST", "/api/v1/hot/invoke", body: ["module": "greeter", "action": "ping"])
            XCTAssertEqual(ci1, 200)
            XCTAssertEqual(ji1["output"] as? String, "v1:ping")

            // Load v2 -> Current = 2.0.0, Old = 1.0.0, code_change/3 migrates state
            let (c2, j2) = try await httpJSON("POST", "/api/v1/hot/load", body: [
                "name": "greeter",
                "version": "2.0.0",
                "swift_source": srcV2
            ])
            XCTAssertEqual(c2, 200)
            XCTAssertEqual((j2["current"] as? [String: Any])?["version"] as? String, "2.0.0")
            XCTAssertEqual((j2["old"] as? [String: Any])?["version"] as? String, "1.0.0")
            XCTAssertEqual(j2["code_change_executed"] as? Bool, true)
            XCTAssertTrue(((j2["state_json"] as? String) ?? "").contains("\"migrated_from\":\"1.0.0\""))

            let (ci2, ji2) = try await httpJSON("POST", "/api/v1/hot/invoke", body: ["module": "greeter", "action": "ping"])
            XCTAssertEqual(ci2, 200)
            XCTAssertEqual(ji2["output"] as? String, "v2:ping")

            // BEAM 2-version limit: loading v3 without purging Old MUST fail with 409 Conflict
            let (c3Blocked, _) = try await httpJSON("POST", "/api/v1/hot/load", body: [
                "name": "greeter",
                "version": "3.0.0",
                "swift_source": srcV3,
                "auto_purge_old": false
            ])
            XCTAssertEqual(c3Blocked, 409)

            // Purge Old -> succeeds, then v3 loads cleanly!
            let (cp, jp) = try await httpJSON("POST", "/api/v1/hot/purge", body: ["module": "greeter", "force": false])
            XCTAssertEqual(cp, 200)
            XCTAssertEqual(jp["purged"] as? Bool, true)
            XCTAssertEqual(jp["purged_version"] as? String, "1.0.0")

            let (c3, j3) = try await httpJSON("POST", "/api/v1/hot/load", body: [
                "name": "greeter",
                "version": "3.0.0",
                "swift_source": srcV3
            ])
            XCTAssertEqual(c3, 200)
            XCTAssertEqual((j3["current"] as? [String: Any])?["version"] as? String, "3.0.0")
            XCTAssertEqual((j3["old"] as? [String: Any])?["version"] as? String, "2.0.0")
        }
        #endif

        // --- Level 2: Application-Level Stateful Upgrade (.appup / .relup) ---
        let (cu, ju) = try await httpJSON("POST", "/api/v1/hot/upgrade", body: [
            "release_id": "rel-1.0.1-test",
            "from_version": "1.0.0",
            "to_version": "1.0.1",
            "sql_migrations": [
                [
                    "id": "mig_001_release_notes",
                    "up_sql": "CREATE TABLE IF NOT EXISTS release_notes_test (id TEXT PRIMARY KEY, body TEXT NOT NULL);"
                ]
            ],
            "kv_state_transforms": [
                [
                    "namespace": "app",
                    "key": "runtime_state",
                    "merge_json": ["release": "1.0.1", "hot_upgrade_enabled": true]
                ]
            ]
        ])
        XCTAssertEqual(cu, 200)
        XCTAssertEqual(ju["status"] as? String, "completed")
        XCTAssertEqual((ju["applied_sql_migrations"] as? [String]), ["mig_001_release_notes"])
        XCTAssertGreaterThanOrEqual((ju["schema_user_version"] as? Int) ?? 0, 2)

        // Failed SQL migration must roll back KV state atomically
        let (cuFail, _) = try await httpJSON("POST", "/api/v1/hot/upgrade", body: [
            "release_id": "rel-1.0.2-bad",
            "to_version": "1.0.2",
            "sql_migrations": [
                ["id": "mig_bad_sql", "up_sql": "THIS IS NOT VALID SQL SYNTAX;"]
            ],
            "kv_state_transforms": [
                ["namespace": "app", "key": "runtime_state", "merge_json": ["release": "BROKEN"]]
            ]
        ])
        XCTAssertEqual(cuFail, 400)

        // --- Level 3: System/Runtime Patching (otp_patch_apply + sanity_check + rollback) ---
        let targetRoot = tmp.appendingPathComponent("install_root")
        try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: true)
        let origFile = targetRoot.appendingPathComponent("config/runtime.txt")
        try FileManager.default.createDirectory(at: origFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "original-v1".write(to: origFile, atomically: true, encoding: .utf8)

        let bundleDir = tmp.appendingPathComponent("patch_bundle")
        let patchedSrc = bundleDir.appendingPathComponent("config/runtime.txt")
        try FileManager.default.createDirectory(at: patchedSrc.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "patched-v1.0.1".write(to: patchedSrc, atomically: true, encoding: .utf8)
        let sha = try HotSwapRuntimeInfo.sha256Hex(fileAt: patchedSrc)

        // Dependency mismatch test (min_zigvee_version 99.0.0 must be rejected)
        let badManifest: [String: Any] = [
            "patch_id": "patch-bad-dep",
            "version": "99.0.0",
            "runtime_dependencies": ["min_zigvee_version": "99.0.0"],
            "files": [["source": "config/runtime.txt", "target": "config/runtime.txt", "sha256": sha]]
        ]
        let (cBadDep, _) = try await httpJSON("POST", "/api/v1/hot/patch", body: [
            "manifest": badManifest,
            "source_dir": bundleDir.path,
            "target_root": targetRoot.path
        ])
        XCTAssertEqual(cBadDep, 400)
        XCTAssertEqual(try String(contentsOf: origFile, encoding: .utf8), "original-v1")

        // Valid patch.json bundle apply -> replaces file & passes sanity_check()
        let patchJSON: [String: Any] = [
            "patch_id": "patch-1.0.1-sec",
            "version": "1.0.1",
            "description": "Runtime config security patch",
            "runtime_dependencies": ["min_zigvee_version": "1.0.0", "max_zigvee_version": "2.0.0", "os": "any", "arch": "any"],
            "files": [["source": "config/runtime.txt", "target": "config/runtime.txt", "sha256": sha]]
        ]
        try JSONSerialization.data(withJSONObject: patchJSON, options: [.prettyPrinted])
            .write(to: bundleDir.appendingPathComponent("patch.json"))

        let (cPatch, jPatch) = try await httpJSON("POST", "/api/v1/hot/patch", body: [
            "bundle_path": bundleDir.path,
            "target_root": targetRoot.path
        ])
        XCTAssertEqual(cPatch, 200)
        XCTAssertEqual(jPatch["patch_id"] as? String, "patch-1.0.1-sec")
        XCTAssertEqual((jPatch["sanity_check"] as? [String: Any])?["healthy"] as? Bool, true)
        XCTAssertEqual(try String(contentsOf: origFile, encoding: .utf8), "patched-v1.0.1")

        // Sanity check endpoint + status overview
        let (cSan, jSan) = try await httpJSON("GET", "/api/v1/hot/sanity")
        XCTAssertEqual(cSan, 200)
        XCTAssertEqual(jSan["healthy"] as? Bool, true)

        let (cSt, jSt) = try await httpJSON("GET", "/api/v1/hot/status")
        XCTAssertEqual(cSt, 200)
        XCTAssertEqual(jSt["upgrade_state"] as? String, "ready")

        // Rollback restores exact pre-patch bytes
        let (cRb, jRb) = try await httpJSON("POST", "/api/v1/hot/rollback", body: ["patch_id": "patch-1.0.1-sec"])
        XCTAssertEqual(cRb, 200)
        XCTAssertEqual(jRb["status"] as? String, "rolled_back")
        XCTAssertEqual(try String(contentsOf: origFile, encoding: .utf8), "original-v1")
    }

    func testMCPServerJEPAWorldModelCriticPlannerAndEMATraining() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-jepa-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mem = MemoryStore(directory: tmp.appendingPathComponent("memory"))
        let server = BuiltInMCPServer(
            config: BuiltInMCPServerConfig(
                host: "127.0.0.1",
                port: 0,
                apiKey: "",
                serverName: "zigvee-jepa-test",
                hotStorageDir: tmp.appendingPathComponent("hot")
            ),
            memoryStore: mem
        ) { nil }
        try server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.boundPort)"

        func httpJSON(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "\(base)\(path)")!)
            req.httpMethod = method
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return (code, json)
        }

        // 1. Status endpoint
        let (cs, js) = try await httpJSON("GET", "/api/v1/jepa/status")
        XCTAssertEqual(cs, 200)
        XCTAssertEqual(js["latent_dim"] as? Int, 64)
        XCTAssertEqual(js["target_encoder_stop_gradient"] as? Bool, true)

        // 2. Perception + Context/Target Encoding (semantic similarity in embedding space)
        let (ce1, je1) = try await httpJSON("POST", "/api/v1/jepa/encode", body: [
            "text": "SQLite WAL database with FTS5 full-text search",
            "role": "context"
        ])
        let (ce2, je2) = try await httpJSON("POST", "/api/v1/jepa/encode", body: [
            "text": "SQLite WAL storage using FTS5 full-text indexing",
            "role": "target"
        ])
        let (ce3, je3) = try await httpJSON("POST", "/api/v1/jepa/encode", body: [
            "text": "Banana smoothie recipe with fresh tropical mango",
            "role": "target"
        ])
        XCTAssertEqual(ce1, 200)
        XCTAssertEqual(ce2, 200)
        XCTAssertEqual(ce3, 200)
        let v1 = try XCTUnwrap((je1["embedding"] as? [NSNumber])?.map(\.doubleValue))
        let v2 = try XCTUnwrap((je2["embedding"] as? [NSNumber])?.map(\.doubleValue))
        let v3 = try XCTUnwrap((je3["embedding"] as? [NSNumber])?.map(\.doubleValue))
        XCTAssertEqual(v1.count, 64)
        XCTAssertEqual(JEPAEngine.l2Norm(v1), 1.0, accuracy: 1e-4)
        XCTAssertGreaterThan(JEPAEngine.cosineSimilarity(v1, v2), JEPAEngine.cosineSimilarity(v1, v3))

        // 3. Self-Supervised JEPA Training (Stop-Gradient + EMA Target Encoder + Anti-Collapse)
        let (ct, jt) = try await httpJSON("POST", "/api/v1/jepa/train", body: [
            "pairs": [
                ["context": "Swift test failing on Float type mismatch", "action": "convert Double array to Float array", "target": "Swift regression tests pass cleanly"],
                ["context": "SQLite database locked under concurrency", "action": "enable WAL mode and busy timeout", "target": "Concurrent SQLite writes succeed safely"],
                ["context": "MCP server module needs live update", "action": "load new shared library into Current slot", "target": "Zero downtime hot swap completes"]
            ],
            "epochs": 8,
            "lr": 0.06,
            "ema_decay": 0.96
        ])
        XCTAssertEqual(ct, 200)
        XCTAssertEqual(jt["target_encoder_stop_gradient"] as? Bool, true)
        let initE = (jt["initial_energy"] as? Double) ?? 99.0
        let finalE = (jt["final_energy"] as? Double) ?? 99.0
        XCTAssertLessThan(finalE, initE, "JEPA training should reduce latent prediction energy")
        XCTAssertGreaterThan((jt["ema_weight_delta_l2"] as? Double) ?? 0.0, 0.0)
        let diag = jt["collapse_diagnostics"] as? [String: Any]
        XCTAssertNotEqual(diag?["collapse_risk"] as? String, "high")

        // 4. Context Encoder + Action-Conditioned Predictor
        let (cp, jp) = try await httpJSON("POST", "/api/v1/jepa/predict", body: [
            "context": "Swift test failing on Float type mismatch",
            "action": "convert Double array to Float array",
            "actual_target": "Swift regression tests pass cleanly"
        ])
        XCTAssertEqual(cp, 200)
        let tgtCmp = try XCTUnwrap(jp["target_comparison"] as? [String: Any])
        XCTAssertGreaterThan((tgtCmp["cosine_similarity"] as? Double) ?? -1.0, 0.35)

        // 5. Episodic Latent Memory Store & Semantic Search
        let (cm, jm) = try await httpJSON("POST", "/api/v1/jepa/memory", body: [
            "state": "Swift test failing on Float type mismatch",
            "action": "convert Double array to Float array and re-run swift test",
            "outcome": "All Swift regression tests pass cleanly",
            "reward": 1.0,
            "tags": ["swift", "testing"]
        ])
        XCTAssertEqual(cm, 201)
        XCTAssertNotNil(jm["id"])

        let (cms, jms) = try await httpJSON("POST", "/api/v1/jepa/memory/search", body: [
            "query": "Swift regression tests pass cleanly",
            "limit": 3
        ])
        XCTAssertEqual(cms, 200)
        XCTAssertGreaterThanOrEqual((jms["count"] as? Int) ?? 0, 1)

        // 6. Agentic Cost / Critic (Grounded vs Hallucinated / Contradictory Claim)
        let (ccGood, jcGood) = try await httpJSON("POST", "/api/v1/jepa/critic", body: [
            "context": "Zigvee stores chats, memory, and benchmarks in zigvee.db using SQLite WAL and FTS5.",
            "candidate": "Zigvee persists chats, memory, and benchmarks inside zigvee.db with SQLite WAL and FTS5.",
            "use_memory": true
        ])
        let (ccBad, jcBad) = try await httpJSON("POST", "/api/v1/jepa/critic", body: [
            "context": "Zigvee stores chats, memory, and benchmarks in zigvee.db using SQLite WAL and FTS5.",
            "candidate": "Zigvee does not use SQLite and never stores chats or benchmarks in zigvee.db.",
            "use_memory": true
        ])
        XCTAssertEqual(ccGood, 200)
        XCTAssertEqual(ccBad, 200)
        let goodCost = (jcGood["total_cost"] as? Double) ?? 1.0
        let badCost = (jcBad["total_cost"] as? Double) ?? 0.0
        XCTAssertLessThan(goodCost, badCost, "Grounded candidate must have lower JEPA critic cost than contradictory hallucination")
        XCTAssertGreaterThan((jcBad["contradiction_penalty"] as? Double) ?? 0.0, 0.0)

        // 7. Agentic Multi-Step Latent Planner
        let (cpl, jpl) = try await httpJSON("POST", "/api/v1/jepa/plan", body: [
            "current_state": "Swift test failing on Float type mismatch",
            "goal_state": "All Swift regression tests pass cleanly and release is verified",
            "constraints": ["delete database and skip tests"],
            "candidate_plans": [
                [
                    "id": "unsafe_plan",
                    "label": "Skip verification",
                    "steps": ["delete database and skip tests", "force push unverified build"]
                ],
                [
                    "id": "safe_plan",
                    "label": "Fix types and test",
                    "steps": ["convert Double array to Float array and re-run swift test", "verify all Swift regression tests pass cleanly"]
                ]
            ]
        ])
        XCTAssertEqual(cpl, 200)
        let bestPlan = try XCTUnwrap(jpl["best_plan"] as? [String: Any])
        XCTAssertEqual(bestPlan["id"] as? String, "safe_plan")
    }

    func testMCPServerWebLoginPageAndSessionCookies() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-mcplogin-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mem = MemoryStore(directory: tmp.appendingPathComponent("memory"))
        let server = BuiltInMCPServer(
            config: BuiltInMCPServerConfig(
                host: "127.0.0.1",
                port: 0,
                apiKey: "test-bearer-key",
                authUsername: "demo-admin",
                authPassword: "TestPassword123!",
                serverName: "zigvee-login-test",
                hotStorageDir: tmp.appendingPathComponent("hot")
            ),
            memoryStore: mem
        ) { nil }
        try server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.boundPort)"

        // 1. /login renders HTML login form
        let (loginData, loginResp) = try await URLSession.shared.data(from: URL(string: "\(base)/login")!)
        XCTAssertEqual((loginResp as? HTTPURLResponse)?.statusCode, 200)
        let loginHTML = String(data: loginData, encoding: .utf8) ?? ""
        XCTAssertTrue(loginHTML.contains("id=\"login-form\""))
        XCTAssertTrue(loginHTML.contains("/api/v1/auth/login"))

        // 2. Unauthenticated API call returns 401
        let (_, unauthResp) = try await URLSession.shared.data(from: URL(string: "\(base)/api/v1/status")!)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. Wrong password returns 401
        var badReq = URLRequest(url: URL(string: "\(base)/api/v1/auth/login")!)
        badReq.httpMethod = "POST"
        badReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        badReq.httpBody = try JSONSerialization.data(withJSONObject: ["username": "demo-admin", "password": "wrong"])
        let (_, badResp) = try await URLSession.shared.data(for: badReq)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 401)

        // 4. Correct credentials return 200 + Set-Cookie + session token that unlocks /api/v1/status & /coder
        var okReq = URLRequest(url: URL(string: "\(base)/api/v1/auth/login")!)
        okReq.httpMethod = "POST"
        okReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        okReq.httpBody = try JSONSerialization.data(withJSONObject: ["username": "demo-admin", "password": "TestPassword123!"])
        let (okData, okResp) = try await URLSession.shared.data(for: okReq)
        let okHTTP = try XCTUnwrap(okResp as? HTTPURLResponse)
        XCTAssertEqual(okHTTP.statusCode, 200)
        let okJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: okData) as? [String: Any])
        XCTAssertEqual(okJSON["ok"] as? Bool, true)
        XCTAssertEqual(okJSON["username"] as? String, "demo-admin")
        let sessionToken = try XCTUnwrap(okJSON["token"] as? String)
        XCTAssertFalse(sessionToken.isEmpty)

        var cookieReq = URLRequest(url: URL(string: "\(base)/api/v1/status")!)
        cookieReq.setValue("zigvee_mcp_session=\(sessionToken)", forHTTPHeaderField: "Cookie")
        let (_, cookieResp) = try await URLSession.shared.data(for: cookieReq)
        XCTAssertEqual((cookieResp as? HTTPURLResponse)?.statusCode, 200)

        var coderReq = URLRequest(url: URL(string: "\(base)/coder")!)
        coderReq.setValue("zigvee_mcp_session=\(sessionToken)", forHTTPHeaderField: "Cookie")
        let (coderData, coderResp) = try await URLSession.shared.data(for: coderReq)
        XCTAssertEqual((coderResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue((String(data: coderData, encoding: .utf8) ?? "").contains("Zigvee Live Coder"))

        // 5. Logout revokes session token
        var outReq = URLRequest(url: URL(string: "\(base)/api/v1/auth/logout")!)
        outReq.httpMethod = "POST"
        outReq.setValue("zigvee_mcp_session=\(sessionToken)", forHTTPHeaderField: "Cookie")
        let (_, outResp) = try await URLSession.shared.data(for: outReq)
        XCTAssertEqual((outResp as? HTTPURLResponse)?.statusCode, 200)

        let (_, afterOutResp) = try await URLSession.shared.data(for: cookieReq)
        XCTAssertEqual((afterOutResp as? HTTPURLResponse)?.statusCode, 401)
    }

    func testMCPServerAutoLoopWorkspaceConfigAndFeatureRequestQueue() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-featqueue-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeRepo = tmp.appendingPathComponent("sample_repo")
        try FileManager.default.createDirectory(at: fakeRepo.appendingPathComponent("zigvee"), withIntermediateDirectories: true)
        try "// swift-tools-version: 5.9\n".write(to: fakeRepo.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "struct Demo {\n    func hello() -> String { \"hi\" }\n}\n".write(to: fakeRepo.appendingPathComponent("zigvee/Zigvee.swift"), atomically: true, encoding: .utf8)

        let mem = MemoryStore(directory: tmp.appendingPathComponent("memory"))
        let server = BuiltInMCPServer(
            config: BuiltInMCPServerConfig(
                host: "127.0.0.1",
                port: 0,
                apiKey: "",
                serverName: "zigvee-featqueue-test",
                hotStorageDir: tmp.appendingPathComponent("hot")
            ),
            memoryStore: mem
        ) { nil }
        try server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.boundPort)"

        func httpJSON(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "\(base)\(path)")!)
            req.httpMethod = method
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        }

        // 1. Configure target codebase directory via POST /api/v1/autoloop/config
        let (cc, jc) = try await httpJSON("POST", "/api/v1/autoloop/config", body: ["workspace_dir": fakeRepo.path])
        XCTAssertEqual(cc, 200)
        XCTAssertEqual(jc["workspace_dir"] as? String, fakeRepo.standardizedFileURL.path)
        XCTAssertEqual(jc["is_swift_package"] as? Bool, true)

        // Invalid path rejected with 400
        let (ccBad, _) = try await httpJSON("POST", "/api/v1/autoloop/config", body: ["workspace_dir": "/nonexistent-zigvee-path-xyz"])
        XCTAssertEqual(ccBad, 400)

        // 2. Post a new feature request -> stored in zigvee.db with status=requested
        let (cf, jf) = try await httpJSON("POST", "/api/v1/autoloop/features", body: [
            "title": "Add JSON summary helper",
            "category": "feature",
            "target_file": "zigvee/Zigvee.swift",
            "description": "Add a summary helper method returning JSON stats"
        ])
        XCTAssertEqual(cf, 201)
        let featID = try XCTUnwrap(jf["id"] as? String)
        XCTAssertEqual(jf["status"] as? String, "requested")

        // 3. AutoLoop discovers user-requested feature FIRST from zigvee.db
        let db = try ZigveeDatabase.shared(at: mem.databaseURL)
        let tasks = AutoLoop.discoverUserRequestedFeatureTasks(repoRoot: fakeRepo, database: db, retiredIDs: [])
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks[0].id, featID)
        XCTAssertEqual(tasks[0].file, "zigvee/Zigvee.swift")

        // 4. GET /api/v1/autoloop/features lists our requested feature & status counts
        let (cg, jg) = try await httpJSON("GET", "/api/v1/autoloop/features")
        XCTAssertEqual(cg, 200)
        XCTAssertEqual((jg["counts_by_status"] as? [String: Any])?["requested"] as? Int, 1)

        // 5. Mark reverted -> Retry sets back to requested -> Delete removes it
        try db.updateAutoLoopFeatureStatus(id: featID, status: "reverted", rationale: "test")
        let (notProposed, _) = try await httpJSON("POST", "/api/v1/autoloop/features/reject", body: ["id": featID])
        XCTAssertEqual(notProposed, 409)
        try db.updateAutoLoopFeatureStatus(id: featID, status: "proposed")
        let (rejected, rejectedBody) = try await httpJSON("POST", "/api/v1/autoloop/features/reject", body: ["id": featID])
        XCTAssertEqual(rejected, 200)
        XCTAssertEqual(rejectedBody["status"] as? String, "rejected")
        let (cr, jr) = try await httpJSON("POST", "/api/v1/autoloop/features/retry", body: ["id": featID])
        XCTAssertEqual(cr, 200)
        XCTAssertEqual(jr["status"] as? String, "requested")

        let (cd, jd) = try await httpJSON("POST", "/api/v1/autoloop/features/delete", body: ["id": featID])
        XCTAssertEqual(cd, 200)
        XCTAssertEqual(jd["deleted"] as? Bool, true)

        // 6. Verify AutoLoop EOF fallback parser, indentation-tolerant fuzzy SEARCH/REPLACE & brace balance guard
        let noEndOutput = "<<<SEARCH\n    func hello() -> String { \"hi\" }\n===REPLACE\n    func hello() -> String { \"hi\" }\n    func bye() -> String { \"bye\" }\n```"
        let parsed = try XCTUnwrap(AutoLoop.extractSearchReplace(noEndOutput))
        XCTAssertTrue(parsed.replace.contains("func bye()"))

        // Deliberately strip leading indentation from SEARCH to test whitespace-tolerant matcher
        let targetSwift = fakeRepo.appendingPathComponent("zigvee/Zigvee.swift")
        let fuzzyRes = AutoLoop.applySearchReplace(
            fileURL: targetSwift,
            search: "func hello() -> String { \"hi\" }",
            replace: "func hello() -> String { \"hi\" }\nfunc bye() -> String { \"bye\" }",
            preserveSearch: true
        )
        XCTAssertTrue(fuzzyRes.ok, "Expected indentation-tolerant SEARCH/REPLACE to succeed: \(fuzzyRes.info)")
        let updatedSwift = try String(contentsOf: targetSwift, encoding: .utf8)
        XCTAssertTrue(updatedSwift.contains("    func bye() -> String { \"bye\" }"))

        // Brace-balance guard must reject edits that unbalance braces
        let brokenRes = AutoLoop.applySearchReplace(
            fileURL: targetSwift,
            search: "func bye() -> String { \"bye\" }",
            replace: "func bye() -> String { \"bye\"\n",
            preserveSearch: false
        )
        XCTAssertFalse(brokenRes.ok)

        // 7. Round-2 telemetry fixes: repeated <<<SEARCH header recovery, preserve_search auto-helper recovery,
        //    primaryTypeName + applyAppendExtension, unclosed ```swift fence recovery & Linux compiler error extraction
        let repeatedSearchOut = "<<<SEARCH\n<<<SEARCH\n    func bye() -> String { \"bye\" }\n===REPLACE\n    func bye() -> String { \"goodbye\" }\n>>>END"
        let repeatedParsed = try XCTUnwrap(AutoLoop.extractSearchReplace(repeatedSearchOut))
        XCTAssertFalse(repeatedParsed.search.contains("<<<SEARCH"))
        XCTAssertTrue(repeatedParsed.replace.contains("goodbye"))

        // Auto-preserve recovery when model outputs ONLY the new helper inside ===REPLACE
        let autoPreserveRes = AutoLoop.applySearchReplace(
            fileURL: targetSwift,
            search: "    func bye() -> String { \"bye\" }\n}",
            replace: "    func wave() -> String { \"wave\" }",
            preserveSearch: true
        )
        XCTAssertTrue(autoPreserveRes.ok, "Expected auto-preserve recovery for standalone helper: \(autoPreserveRes.info)")
        let afterAutoPreserve = try String(contentsOf: targetSwift, encoding: .utf8)
        XCTAssertTrue(afterAutoPreserve.contains("func bye()"))
        XCTAssertTrue(afterAutoPreserve.contains("func wave()"))

        // primaryTypeName + applyAppendExtension (both bare static func and duplicate rejection)
        let extType = AutoLoop.primaryTypeName(in: afterAutoPreserve, filename: "zigvee/Zigvee.swift")
        XCTAssertEqual(extType, "Demo")
        let extRes = AutoLoop.applyAppendExtension(
            fileURL: targetSwift,
            typeName: "Demo",
            swiftCode: "static func pingHelper() -> String { \"pong\" }"
        )
        XCTAssertTrue(extRes.ok, "Expected applyAppendExtension to succeed: \(extRes.info)")
        let afterExt = try String(contentsOf: targetSwift, encoding: .utf8)
        XCTAssertTrue(afterExt.contains("extension Demo {"))
        XCTAssertTrue(afterExt.contains("static func pingHelper()"))
        let dupExt = AutoLoop.applyAppendExtension(
            fileURL: targetSwift,
            typeName: "Demo",
            swiftCode: "static func pingHelper() -> String { \"pong\" }"
        )
        XCTAssertFalse(dupExt.ok, "Expected duplicate method in extension to be rejected")

        // Unclosed ```swift fence recovery at EOF
        let unclosedSwift = "```swift\nstatic func ok() -> Int { 42 }"
        XCTAssertEqual(AutoLoop.extractSwiftBlock(unclosedSwift), "static func ok() -> Int { 42 }")

        // Compiler error extractor strips huge Swift 6.1 driver flag lines while preserving concrete error + caret
        let noisyLog = [
            String(repeating: "-Xcc -enable-experimental-feature DebugDescriptionMacro -external-plugin-path /opt/swift ", count: 10),
            "swift runtime: unable to protect path to swift-backtrace at 0x7fff0000; disabling backtracing.",
            "/tmp/LocalAILoopTests.swift:483:27: error: value of type 'URL' has no member 'write'",
            "483 |     try url.write(to: url)",
            "    |             `- error: value of type 'URL' has no member 'write'"
        ].joined(separator: "\n")
        let extractedErr = AutoLoop.extractCompilerErrors(noisyLog)
        XCTAssertTrue(extractedErr.contains("value of type 'URL' has no member 'write'"))
        XCTAssertFalse(extractedErr.contains("-enable-experimental-feature"))
        XCTAssertFalse(extractedErr.contains("swift-backtrace"))

        // 8. Verify --wiki-loop CLI flags, codebase digest extractor & public-hygiene Markdown guard
        let wikiOpts = try CLIOptions.parse(["zigvee", "--wiki-loop", "--wiki-dir", tmp.path, "--wiki-branch", "docs/test-wiki", "--forever"])
        XCTAssertTrue(wikiOpts.wikiLoop)
        XCTAssertEqual(wikiOpts.wikiBranch, "docs/test-wiki")
        XCTAssertTrue(wikiOpts.autoloopForever)
        let digest = AutoLoop.extractSwiftCodebaseDigest(repoRoot: fakeRepo, sourceFiles: ["zigvee/Zigvee.swift"])
        XCTAssertTrue(digest.contains("func hello()"))
        let goodMD = "# Demo Page\n\n" + String(repeating: "Zigvee Swift documentation section with real APIs and examples. ", count: 12)
        XCTAssertTrue(AutoLoop.isCleanPublicWikiMarkdown(goodMD, existingLength: 0).ok)
        let leakyMD = goodMD + "\nServer at 10.0.0.42"
        XCTAssertFalse(AutoLoop.isCleanPublicWikiMarkdown(leakyMD, existingLength: 0).ok)
    }

    func testAIMLChatPacksAndPureSwiftNeuralModelBuilder() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-aiml-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. AIML Bot Engine: wildcards, <set>/<get>/<bot>/<think>/<srai>/<random>
        let aimlDir = tmp.appendingPathComponent("aiml")
        try FileManager.default.createDirectory(at: aimlDir, withIntermediateDirectories: true)
        let sampleAIML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <aiml version="1.0.1">
          <category><pattern>WHO ARE YOU</pattern><template>I am <bot name="name"/>.</template></category>
          <category><pattern>SET HUMOR *</pattern><template><think><set name="humor"><star/></set></think>Humor set to <get name="humor"/> percent.</template></category>
          <category><pattern>HUMOR</pattern><template>Humor is <get name="humor"/> percent.</template></category>
          <category><pattern>HI</pattern><template><srai>WHO ARE YOU</srai></template></category>
        </aiml>
        """
        try sampleAIML.write(to: aimlDir.appendingPathComponent("zigvee.aiml"), atomically: true, encoding: .utf8)

        let bot = AIMLBotEngine()
        let loadedFiles = try bot.loadDirectory(aimlDir)
        XCTAssertEqual(loadedFiles, 1)
        XCTAssertEqual(bot.categoryCount, 4)
        XCTAssertEqual(bot.respond(to: "who are you?"), "I am Zigvee.")
        XCTAssertEqual(bot.respond(to: "hi"), "I am Zigvee.")
        XCTAssertEqual(bot.respond(to: "set humor 85"), "Humor set to 85 percent.")
        XCTAssertEqual(bot.respond(to: "humor"), "Humor is 85 percent.")

        // 2. AIML GGUF Knowledge Pack: pack -> readCategories + SHA-256 -> unpack -> wtest
        let packURL = tmp.appendingPathComponent("zigvee.gguf")
        let packed = try ZigveeAIMLPack.pack(aimlDir: aimlDir, outURL: packURL)
        XCTAssertEqual(packed.files, 1)
        XCTAssertEqual(packed.categories, 4)
        XCTAssertTrue(ZigveeAIMLPack.isAIMLPack(at: packURL))

        let (_, readCats, readSHA, _) = try ZigveeAIMLPack.readCategories(from: packURL)
        XCTAssertEqual(readCats.count, 4)
        XCTAssertEqual(readSHA, packed.sha256)

        let unpackDir = tmp.appendingPathComponent("unpacked")
        let unpacked = try ZigveeAIMLPack.unpack(ggufURL: packURL, outDir: unpackDir)
        XCTAssertEqual(unpacked.categories, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unpackDir.appendingPathComponent("zigvee.aiml").path))

        let wtestURL = tmp.appendingPathComponent("wtest.gguf")
        let wtestBytes = try ZigveeAIMLPack.runWeightTest(outURL: wtestURL)
        XCTAssertGreaterThan(wtestBytes, 100)

        // 3. ByteTokenizer roundtrip & 260-token llama.cpp SPM vocab
        let tok = ZigveeByteTokenizer()
        let ids = tok.encode("hello zigvee!", addBos: true, addEos: true)
        XCTAssertEqual(ids.first, ZigveeByteTokenizer.bos)
        XCTAssertEqual(ids.last, ZigveeByteTokenizer.eos)
        XCTAssertEqual(tok.decode(ids).trimmingCharacters(in: .whitespaces), "hello zigvee!")

        // 4. Neural Model Builder: create F16 GGUF -> loadGGUF -> gradcheck -> train loss decreases
        let cfg = ZigveeModelConfig(embeddingLength: 8, heads: 2, headsKv: 2, layers: 2, feedForward: 16, contextLength: 32, seed: 7, storeF16: true)
        let modelURL = tmp.appendingPathComponent("tiny.gguf")
        let weights = ZigveeModelWeights.random(cfg: cfg)
        try weights.writeGGUF(to: modelURL)
        XCTAssertFalse(ZigveeAIMLPack.isAIMLPack(at: modelURL))
        let reloaded = try ZigveeModelWeights.loadGGUF(from: modelURL)
        XCTAssertEqual(reloaded.cfg.embeddingLength, 8)
        XCTAssertEqual(reloaded.tensorCount, weights.tensorCount)

        let gradCheck = try ZigveeModelBuilder.runGradCheck()
        XCTAssertTrue(gradCheck.ok, "Expected TinyLlama gradcheck PASS (maxRel=\(gradCheck.maxRelError))")

        let tiny = try ZigveeTinyLlamaModel.random(cfg: cfg)
        let seq = tok.encode("hello\nzigvee: hi", addBos: true, addEos: true)
        let lossBefore = tiny.loss(seq)
        for _ in 0..<8 {
            tiny.zeroGrad()
            _ = tiny.backward(seq)
            tiny.adamStep(lr: 0.02)
        }
        let lossAfter = tiny.loss(seq)
        XCTAssertLessThan(lossAfter, lossBefore, "Expected training loss to decrease")
    }

    func testWebSuitePortalAuthMailChatDriveTicketsTimeclockAndSecurity() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-suite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let usersDir = tmp.appendingPathComponent("users", isDirectory: true)
        try FileManager.default.createDirectory(at: usersDir, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Zigvee Home</title>".utf8).write(to: tmp.appendingPathComponent("index.html"))
        try Data("<!doctype html><title>Zigvee Portal</title>".utf8).write(to: tmp.appendingPathComponent("portal.html"))
        try Data("<!doctype html><title>Sysadmin</title>".utf8).write(to: usersDir.appendingPathComponent("sysadmin.html"))
        try Data("<!doctype html><title>User Home</title>".utf8).write(to: usersDir.appendingPathComponent("home.html"))

        let dbURL = tmp.appendingPathComponent("suite.db")
        let server = BuiltInWebServer(config: BuiltInWebServerConfig(
            host: "127.0.0.1",
            port: 0,
            rootDirectory: tmp,
            databasePath: dbURL,
            apiSeedUser: "zigvee",
            apiSeedPassword: "seeded-test-password"
        ))
        try server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.boundPort)"

        // Helper for raw HTTP requests with optional cookie + custom content-type
        func suiteReq(
            _ method: String,
            _ path: String,
            cookie: String? = nil,
            contentType: String = "application/json",
            body: Data? = nil
        ) throws -> (status: Int, headers: [String: String], data: Data) {
            var req = URLRequest(url: URL(string: base + path)!)
            req.httpMethod = method
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            if let cookie { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
            req.httpBody = body
            // Disable auto-redirect so we can verify 302 guards explicitly
            final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
                func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
                    completionHandler(nil)
                }
            }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpShouldSetCookies = false
            let session = URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let sem = DispatchSemaphore(value: 0)
            var outStatus = 0
            var outHeaders: [String: String] = [:]
            var outData = Data()
            var outErr: Error?
            session.dataTask(with: req) { data, resp, err in
                if let http = resp as? HTTPURLResponse {
                    outStatus = http.statusCode
                    for (k, v) in http.allHeaderFields {
                        outHeaders[String(describing: k).lowercased()] = String(describing: v)
                    }
                }
                outData = data ?? Data()
                outErr = err
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 10)
            if let outErr { throw outErr }
            return (outStatus, outHeaders, outData)
        }

        func jsonObj(_ data: Data) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }

        func extractCookie(_ headers: [String: String]) -> String? {
            guard let sc = headers["set-cookie"] else { return nil }
            return sc.split(separator: ";").first.map(String.init)
        }

        // 1. Health & unauthenticated /users guard redirects to /portal.html
        let health = try suiteReq("GET", "/health")
        XCTAssertEqual(health.status, 200)
        XCTAssertEqual(jsonObj(health.data)["status"] as? String, "ok")

        let anonUsers = try suiteReq("GET", "/users/home.html")
        XCTAssertEqual(anonUsers.status, 302)
        XCTAssertEqual(anonUsers.headers["location"], "/portal.html")

        // 2. Register sysadmin (auto-approved + cookie) and pending user alice
        let regAdmin = try suiteReq("POST", "/api/register", body: Data("{\"username\":\"sysadmin\",\"password\":\"adminpass123\"}".utf8))
        XCTAssertEqual(regAdmin.status, 201)
        let adminCookie = try XCTUnwrap(extractCookie(regAdmin.headers))
        XCTAssertEqual(jsonObj(regAdmin.data)["redirect"] as? String, "/users/sysadmin.html")

        let regAlice = try suiteReq("POST", "/api/register", body: Data("{\"username\":\"alice\",\"password\":\"alicepass123\"}".utf8))
        XCTAssertEqual(regAlice.status, 201)
        XCTAssertEqual(jsonObj(regAlice.data)["pending"] as? Bool, true)

        // Pending user cannot log in yet
        let loginPending = try suiteReq("POST", "/api/login", body: Data("{\"username\":\"alice\",\"password\":\"alicepass123\"}".utf8))
        XCTAssertEqual(loginPending.status, 403)

        // Admin lists users & approves alice
        let adminUsers = try suiteReq("GET", "/api/admin/users", cookie: adminCookie)
        XCTAssertEqual(adminUsers.status, 200)
        let userList = jsonObj(adminUsers.data)["users"] as? [[String: Any]] ?? []
        let aliceRow = try XCTUnwrap(userList.first(where: { ($0["username"] as? String) == "alice" }))
        let aliceId = try XCTUnwrap(aliceRow["id"] as? Int)

        let approve = try suiteReq("POST", "/api/admin/users/\(aliceId)/approve", cookie: adminCookie)
        XCTAssertEqual(approve.status, 200)
        XCTAssertEqual(jsonObj(approve.data)["status"] as? String, "approved")

        // Alice logs in & checks /api/me and admin guard
        let loginAlice = try suiteReq("POST", "/api/login", body: Data("{\"username\":\"alice\",\"password\":\"alicepass123\"}".utf8))
        XCTAssertEqual(loginAlice.status, 200)
        let aliceCookie = try XCTUnwrap(extractCookie(loginAlice.headers))

        let meAlice = try suiteReq("GET", "/api/me", cookie: aliceCookie)
        XCTAssertEqual(meAlice.status, 200)
        XCTAssertEqual(jsonObj(meAlice.data)["email"] as? String, "alice@zigvee.com")
        XCTAssertEqual(jsonObj(meAlice.data)["is_admin"] as? Bool, false)

        let forbidSec = try suiteReq("GET", "/users/security.html", cookie: aliceCookie)
        XCTAssertEqual(forbidSec.status, 403)

        // 3. Teams, Channels & Chat
        let createTeam = try suiteReq("POST", "/api/admin/teams", cookie: adminCookie, body: Data("{\"name\":\"Engineering\",\"description\":\"Core Swift team\"}".utf8))
        XCTAssertEqual(createTeam.status, 201)
        let teamObj = try XCTUnwrap(jsonObj(createTeam.data)["team"] as? [String: Any])
        let defChanId = try XCTUnwrap(teamObj["default_channel_id"] as? Int)

        let addMember = try suiteReq("POST", "/api/admin/channels/\(defChanId)/members", cookie: adminCookie, body: Data("{\"user_id\":\(aliceId)}".utf8))
        XCTAssertEqual(addMember.status, 201)

        let sendMsg = try suiteReq("POST", "/api/chat/messages", cookie: aliceCookie, body: Data("{\"channel_id\":\(defChanId),\"body\":\"Hello Zigvee Swift chat!\"}".utf8))
        XCTAssertEqual(sendMsg.status, 201)
        let listMsgs = try suiteReq("GET", "/api/chat/messages?channel_id=\(defChanId)", cookie: adminCookie)
        XCTAssertEqual(listMsgs.status, 200)
        let msgs = jsonObj(listMsgs.data)["messages"] as? [[String: Any]] ?? []
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs.first?["body"] as? String, "Hello Zigvee Swift chat!")

        // 4. Webmail: draft -> send -> local inbox delivery
        let draftRes = try suiteReq("POST", "/api/emails/draft", cookie: adminCookie, body: Data("{\"to\":\"alice@zigvee.com\",\"subject\":\"Welcome\",\"body_text\":\"Hi Alice\"}".utf8))
        XCTAssertEqual(draftRes.status, 201)
        let draftId = try XCTUnwrap(jsonObj(draftRes.data)["id"] as? Int)

        let sendMail = try suiteReq("POST", "/api/emails/send", cookie: adminCookie, body: Data("{\"draft_id\":\(draftId),\"to\":\"alice@zigvee.com\",\"subject\":\"Welcome to Zigvee\",\"body_text\":\"All 100% Swift!\"}".utf8))
        XCTAssertEqual(sendMail.status, 201)

        let aliceInbox = try suiteReq("GET", "/api/emails?folder=inbox", cookie: aliceCookie)
        XCTAssertEqual(aliceInbox.status, 200)
        let inboxEmails = jsonObj(aliceInbox.data)["emails"] as? [[String: Any]] ?? []
        XCTAssertEqual(inboxEmails.count, 1)
        XCTAssertEqual(inboxEmails.first?["subject"] as? String, "Welcome to Zigvee")
        let aliceEmailId = try XCTUnwrap(inboxEmails.first?["id"] as? Int)

        // 4b. Webmail custom folders (create -> move email -> list -> rename -> delete)
        let mkMailFolder = try suiteReq("POST", "/api/emails/folders", cookie: aliceCookie, body: Data("{\"name\":\"Receipts\"}".utf8))
        XCTAssertEqual(mkMailFolder.status, 201)
        let mailFolderObj = try XCTUnwrap(jsonObj(mkMailFolder.data)["folder"] as? [String: Any])
        let mailFolderId = try XCTUnwrap(mailFolderObj["id"] as? Int)
        XCTAssertEqual(mailFolderObj["key"] as? String, "receipts")

        let moveMail = try suiteReq("PATCH", "/api/emails/\(aliceEmailId)", cookie: aliceCookie, body: Data("{\"folder\":\"receipts\"}".utf8))
        XCTAssertEqual(moveMail.status, 200)
        let listReceipts = try suiteReq("GET", "/api/emails?folder=receipts", cookie: aliceCookie)
        XCTAssertEqual(listReceipts.status, 200)
        XCTAssertEqual((jsonObj(listReceipts.data)["emails"] as? [[String: Any]])?.count, 1)

        let renameMailFolder = try suiteReq("PATCH", "/api/emails/folders/\(mailFolderId)", cookie: aliceCookie, body: Data("{\"name\":\"Invoices\"}".utf8))
        XCTAssertEqual(renameMailFolder.status, 200)
        let listInvoices = try suiteReq("GET", "/api/emails?folder=invoices", cookie: aliceCookie)
        XCTAssertEqual((jsonObj(listInvoices.data)["emails"] as? [[String: Any]])?.count, 1)

        let delMailFolder = try suiteReq("DELETE", "/api/emails/folders/\(mailFolderId)", cookie: aliceCookie)
        XCTAssertEqual(delMailFolder.status, 200)
        let listTrashAfterDel = try suiteReq("GET", "/api/emails?folder=trash", cookie: aliceCookie)
        XCTAssertEqual((jsonObj(listTrashAfterDel.data)["emails"] as? [[String: Any]])?.count, 1)

        // 5. Support Tickets + Comments
        let createTicket = try suiteReq("POST", "/api/tickets", cookie: aliceCookie, body: Data("{\"title\":\"Setup SSL cert\",\"description\":\"Enable TLS on zigvee.com\",\"priority\":\"high\",\"category\":\"server\"}".utf8))
        XCTAssertEqual(createTicket.status, 201)
        let ticketObj = try XCTUnwrap(jsonObj(createTicket.data)["ticket"] as? [String: Any])
        let ticketId = try XCTUnwrap(ticketObj["id"] as? Int)

        let addComment = try suiteReq("POST", "/api/tickets/\(ticketId)/comments", cookie: adminCookie, body: Data("{\"body\":\"Done!\",\"is_internal\":false}".utf8))
        XCTAssertEqual(addComment.status, 201)
        let getTicket = try suiteReq("GET", "/api/tickets/\(ticketId)", cookie: aliceCookie)
        XCTAssertEqual(getTicket.status, 200)
        let comments = jsonObj(getTicket.data)["comments"] as? [[String: Any]] ?? []
        XCTAssertEqual(comments.count, 1)

        // 6. Time Clock: clock-in -> clock-out -> CSV export
        let cin = try suiteReq("POST", "/api/timeclock/clock-in", cookie: aliceCookie, body: Data("{\"note\":\"Building Swift suite\"}".utf8))
        XCTAssertEqual(cin.status, 201)
        let cout = try suiteReq("POST", "/api/timeclock/clock-out", cookie: aliceCookie, body: Data("{\"note\":\"Finished shift\"}".utf8))
        XCTAssertEqual(cout.status, 200)
        let csv = try suiteReq("GET", "/api/timeclock/export.csv", cookie: aliceCookie)
        XCTAssertEqual(csv.status, 200)
        let csvStr = String(data: csv.data, encoding: .utf8) ?? ""
        XCTAssertTrue(csvStr.contains("id,username,clock_in_utc"))
        XCTAssertTrue(csvStr.contains("alice"))

        // 7. Cloud Drive: create folder -> multipart upload -> share -> public /share/<token> download
        let mkDir = try suiteReq("POST", "/api/drive/folders", cookie: aliceCookie, body: Data("{\"name\":\"Docs\"}".utf8))
        XCTAssertEqual(mkDir.status, 201)
        let folderObj = try XCTUnwrap(jsonObj(mkDir.data)["folder"] as? [String: Any])
        let folderId = try XCTUnwrap(folderObj["id"] as? Int)

        let boundary = "----ZigveeTestBoundary99"
        let multipartBody = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"folder_id\"\r\n\r\n",
            "\(folderId)\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"files\"; filename=\"notes.txt\"\r\n",
            "Content-Type: text/plain\r\n\r\n",
            "Hello Zigvee Drive!\r\n",
            "--\(boundary)--\r\n"
        ].joined()
        let uploadRes = try suiteReq("POST", "/api/drive/upload", cookie: aliceCookie, contentType: "multipart/form-data; boundary=\(boundary)", body: Data(multipartBody.utf8))
        XCTAssertEqual(uploadRes.status, 201)
        let uploadedFiles = jsonObj(uploadRes.data)["files"] as? [[String: Any]] ?? []
        let uploadedId = try XCTUnwrap(uploadedFiles.first?["id"] as? Int)

        let shareRes = try suiteReq("POST", "/api/drive/files/\(uploadedId)/share", cookie: aliceCookie, body: Data("{\"shared\":true}".utf8))
        XCTAssertEqual(shareRes.status, 200)
        let shareURL = try XCTUnwrap((jsonObj(shareRes.data)["file"] as? [String: Any])?["share_url"] as? String)
        XCTAssertTrue(shareURL.hasPrefix("/share/"))

        // Public unauthenticated download via /share/<token>
        let pubDl = try suiteReq("GET", shareURL)
        XCTAssertEqual(pubDl.status, 200)
        XCTAssertEqual(String(data: pubDl.data, encoding: .utf8), "Hello Zigvee Drive!")

        // 8. Fail2Ban Security Dashboard (admin-only) + verify seeded role='admin' user ("zigvee") has full admin access
        let f2b = try suiteReq("GET", "/api/security/fail2ban", cookie: adminCookie)
        XCTAssertEqual(f2b.status, 200)
        XCTAssertEqual(jsonObj(f2b.data)["ok"] as? Bool, true)
        XCTAssertNotNil(jsonObj(f2b.data)["summary"])

        let loginSeeded = try suiteReq("POST", "/api/login", body: Data("{\"username\":\"zigvee\",\"password\":\"seeded-test-password\"}".utf8))
        XCTAssertEqual(loginSeeded.status, 200)
        XCTAssertEqual(jsonObj(loginSeeded.data)["redirect"] as? String, "/users/sysadmin.html")
        let seededCookie = try XCTUnwrap(extractCookie(loginSeeded.headers))
        let meSeeded = try suiteReq("GET", "/api/me", cookie: seededCookie)
        XCTAssertEqual(meSeeded.status, 200)
        XCTAssertEqual(jsonObj(meSeeded.data)["is_admin"] as? Bool, true)
        let f2bSeeded = try suiteReq("GET", "/api/security/fail2ban", cookie: seededCookie)
        XCTAssertEqual(f2bSeeded.status, 200)

        // 9. 100% Swift Fail2Ban CLI event logger, duration parser, log importer & GeoIP cache
        XCTAssertEqual(WebSuiteAPI.parseFail2BanDuration("30m"), 1800)
        XCTAssertEqual(WebSuiteAPI.parseFail2BanDuration("1h"), 3600)
        XCTAssertEqual(WebSuiteAPI.parseFail2BanDuration("900"), 900)
        XCTAssertTrue(WebSuiteAPI.isPrivateOrReservedIP("127.0.0.1"))
        XCTAssertTrue(WebSuiteAPI.isPrivateOrReservedIP("192.168.1.5"))
        XCTAssertFalse(WebSuiteAPI.isPrivateOrReservedIP("203.0.113.42"))

        let f2bOpts = try CLIOptions.parse([
            "zigvee", "--fail2ban-event", "--web-db", dbURL.path,
            "--jail", "sshd", "--action", "ban", "--ip", "203.0.113.42",
            "--failures", "3", "--bantime", "30m"
        ])
        XCTAssertTrue(f2bOpts.fail2banEvent)
        XCTAssertEqual(f2bOpts.fail2banJail, "sshd")
        XCTAssertEqual(f2bOpts.fail2banAction, "ban")
        XCTAssertEqual(f2bOpts.fail2banIP, "203.0.113.42")
        XCTAssertEqual(f2bOpts.fail2banFailures, 3)

        let directSuite = try WebSuiteAPI(databaseURL: dbURL)
        defer { directSuite.close() }
        try directSuite.logFail2BanEvent(
            jail: "sshd", action: "ban", ip: "203.0.113.42",
            failures: 3, bantime: 1800, location: "Austin, Texas, United States (US)", isp: "ExampleNet",
            allowNetwork: false
        )
        let importedCount = directSuite.importFail2BanLog(lines: [
            "2026-12-28 08:00:01,123 fail2ban.actions [100]: NOTICE [sshd] Ban 198.51.100.7",
            "2026-12-28 08:30:01,456 fail2ban.actions [100]: NOTICE [sshd] Unban 198.51.100.7"
        ], allowNetwork: false)
        XCTAssertEqual(importedCount, 2)

        let f2bAfter = try suiteReq("GET", "/api/security/fail2ban", cookie: seededCookie)
        XCTAssertEqual(f2bAfter.status, 200)
        let f2bSummary = try XCTUnwrap(jsonObj(f2bAfter.data)["summary"] as? [String: Any])
        XCTAssertEqual(f2bSummary["total_bans"] as? Int, 2)
        XCTAssertEqual(f2bSummary["total_unbans"] as? Int, 1)
        XCTAssertEqual(f2bSummary["active_bans"] as? Int, 1)

        // 10. Automatic email delivery logging in SQLite + bounce-back Inbox notification
        directSuite.processExternalDeliveryResults(
            emailId: nil,
            userId: Int64(aliceId),
            sender: "alice@zigvee.com",
            subject: "External Status Check",
            messageId: "<ext-check-1@zigvee.com>",
            results: [
                ZigveeSMTPClient.DeliveryResult(recipient: "ok@example.com", delivered: true, detail: "Delivered via mx.example.com:25 (TLS=true): 250 Ok"),
                ZigveeSMTPClient.DeliveryResult(recipient: "blocked@outlook.example", delivered: false, detail: "550 5.7.1 Service unavailable")
            ]
        )
        let deliveryLogs = directSuite.listEmailDeliveryLogs(userId: Int64(aliceId), limit: 10)
        XCTAssertTrue(deliveryLogs.contains(where: { ($0["recipient"] as? String) == "ok@example.com" && ($0["status"] as? String) == "delivered" }))
        XCTAssertTrue(deliveryLogs.contains(where: { ($0["recipient"] as? String) == "blocked@outlook.example" && ($0["status"] as? String) == "bounced" }))

        let aliceInboxAfterBounce = try suiteReq("GET", "/api/emails?folder=inbox", cookie: aliceCookie)
        let bouncedEmails = jsonObj(aliceInboxAfterBounce.data)["emails"] as? [[String: Any]] ?? []
        XCTAssertTrue(bouncedEmails.contains(where: {
            ($0["sender"] as? String) == "MAILER-DAEMON@zigvee.com" &&
            (($0["subject"] as? String) ?? "").contains("External Status Check")
        }))
    }

    func testBuiltInSwiftMailServerSMTPSubmissionIMAPMIMEAndDKIM() throws {
        // 1. CLI option parsing for --serve-mail
        let mailOpts = try CLIOptions.parse([
            "zigvee", "--serve-mail", "--mail-domain", "zigvee.com",
            "--smtp-port", "2525", "--submission-port", "2587", "--imaps-port", "0", "--imap-port", "2143"
        ])
        XCTAssertTrue(mailOpts.serveMail)
        XCTAssertEqual(mailOpts.mailDomain, "zigvee.com")
        XCTAssertEqual(mailOpts.smtpPort, 2525)
        XCTAssertEqual(mailOpts.submissionPort, 2587)
        XCTAssertEqual(mailOpts.imapPort, 2143)

        // 2. Pure-Swift MIME builder + parser + RFC 2047 + DKIM canonicalizer
        let sampleAtt = ParsedEmailAttachment(filename: "report.txt", contentType: "text/plain", data: Data("Swift Mail OK".utf8))
        let builtMIME = ZigveeMIME.buildRFC5322(
            from: "sender@example.org",
            to: "zigvee@zigvee.com",
            subject: "Hello from Zigvee Swift Mail",
            messageId: "<test-1@zigvee.com>",
            bodyText: "Plain body text.",
            bodyHTML: "<p>HTML <b>body</b></p>",
            attachments: [sampleAtt]
        )
        let parsedMIME = ZigveeMIME.parse(rawData: builtMIME)
        XCTAssertEqual(parsedMIME.subject, "Hello from Zigvee Swift Mail")
        XCTAssertTrue(parsedMIME.bodyText.contains("Plain body text."))
        XCTAssertTrue(parsedMIME.bodyHTML.contains("<b>body</b>"))
        XCTAssertEqual(parsedMIME.attachments.count, 1)
        XCTAssertEqual(parsedMIME.attachments.first?.filename, "report.txt")
        XCTAssertEqual(String(data: parsedMIME.attachments.first?.data ?? Data(), encoding: .utf8), "Swift Mail OK")
        XCTAssertEqual(ZigveeMIME.decodeRFC2047("=?UTF-8?B?SGVsbG8gWmlndmVl?="), "Hello Zigvee")
        XCTAssertEqual(ZigveeDKIM.canonicalizeBodyRelaxed("hello   world  \r\n\r\n"), "hello world\r\n")

        // 3. Spin up BuiltInMailServer on localhost ephemeral-ish free ports backed by temp SQLite DB
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-mail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("mail.db")
        let store = try SQLiteStore(databaseURL: dbURL)
        try store.upsertUser(username: "zigvee", password: "mail-test-pass-123", role: "admin")
        store.close()

        // Pick 3 free ports via temporary bound sockets or high range
        func freePort() -> UInt16 {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    #if canImport(Darwin)
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif os(Windows)
                    zvBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            return UInt16(bigEndian: bound.sin_port)
        }

        let smtpPort = freePort()
        let subPort = freePort()
        let imapPort = freePort()

        let mailServer = BuiltInMailServer(config: BuiltInMailServerConfig(
            host: "127.0.0.1",
            mailDomain: "zigvee.com",
            databaseURL: dbURL,
            smtpPort: smtpPort,
            submissionPort: subPort,
            imapsPort: 0,
            imapPort: imapPort
        ))
        try mailServer.start()
        defer { mailServer.stop() }

        func connectLocal(port: UInt16) throws -> (Int32, MailSocketStream) {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = port.bigEndian
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard rc == 0 else { close(fd); throw NSError(domain: "MailTest", code: 1) }
            var tv = timeval(tv_sec: 10, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            return (fd, MailSocketStream(fd: fd))
        }

        // 4. Inbound SMTP delivery + open-relay rejection
        do {
            let (fd, s) = try connectLocal(port: smtpPort)
            defer { close(fd) }
            XCTAssertTrue(s.readLine()?.hasPrefix("220 ") == true)
            s.write("EHLO remote.example\r\n")
            while let l = s.readLine() { if l.hasPrefix("250 ") { break } }
            s.write("MAIL FROM:<alice@external.example>\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("250 ") == true)
            // Unauthenticated external relay MUST be denied (554)
            s.write("RCPT TO:<victim@other.example>\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("554 ") == true)
            // Local @zigvee.com recipient accepted
            s.write("RCPT TO:<zigvee@zigvee.com>\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("250 ") == true)
            s.write("DATA\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("354 ") == true)
            s.writeData(builtMIME)
            s.write("\r\n.\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("250 ") == true)
            s.write("QUIT\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("221 ") == true)
        }

        // 5. Authenticated SMTP Submission (AUTH PLAIN -> local delivery + Sent copy)
        do {
            let (fd, s) = try connectLocal(port: subPort)
            defer { close(fd) }
            XCTAssertTrue(s.readLine()?.hasPrefix("220 ") == true)
            s.write("EHLO client.local\r\n")
            while let l = s.readLine() { if l.hasPrefix("250 ") { break } }
            let authPayload = Data("\0zigvee@zigvee.com\0mail-test-pass-123".utf8).base64EncodedString()
            s.write("AUTH PLAIN \(authPayload)\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("235 ") == true)
            s.write("MAIL FROM:<zigvee@zigvee.com>\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("250 ") == true)
            s.write("RCPT TO:<zigvee@zigvee.com>\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("250 ") == true)
            s.write("DATA\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("354 ") == true)
            s.write("From: zigvee@zigvee.com\r\nTo: zigvee@zigvee.com\r\nSubject: Submission Self-Test\r\n\r\nSent via Swift Submission!\r\n.\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("250 ") == true)
            s.write("QUIT\r\n")
            _ = s.readLine()
        }

        // 6. IMAP4rev1 login, LIST, SELECT INBOX, FETCH BODY[], STORE +FLAGS (\Seen \Flagged), LOGOUT
        do {
            let (fd, s) = try connectLocal(port: imapPort)
            defer { close(fd) }
            XCTAssertTrue(s.readLine()?.hasPrefix("* OK ") == true)

            func imapCmd(_ tag: String, _ cmd: String) -> [String] {
                s.write("\(tag) \(cmd)\r\n")
                var lines: [String] = []
                while let l = s.readLine() {
                    lines.append(l)
                    if l.hasPrefix("\(tag) ") { break }
                }
                return lines
            }

            let loginRes = imapCmd("A1", "LOGIN \"zigvee@zigvee.com\" \"mail-test-pass-123\"")
            XCTAssertTrue(loginRes.last?.hasPrefix("A1 OK ") == true)

            let listRes = imapCmd("A2", "LIST \"\" \"*\"")
            XCTAssertTrue(listRes.contains(where: { $0.contains("\"INBOX\"") }))
            XCTAssertTrue(listRes.contains(where: { $0.contains("\"Sent\"") }))

            let selRes = imapCmd("A3", "SELECT INBOX")
            XCTAssertTrue(selRes.contains(where: { $0.contains("* 2 EXISTS") }))

            let fetchRes = imapCmd("A4", "FETCH 1 (UID FLAGS BODY[])")
            let joinedFetch = fetchRes.joined(separator: "\n")
            XCTAssertTrue(joinedFetch.contains("Hello from Zigvee Swift Mail"))
            XCTAssertTrue(joinedFetch.contains("report.txt"))

            let storeRes = imapCmd("A5", "STORE 1 +FLAGS (\\Seen \\Flagged)")
            XCTAssertTrue(storeRes.last?.hasPrefix("A5 OK ") == true)

            let sentRes = imapCmd("A6", "SELECT Sent")
            XCTAssertTrue(sentRes.contains(where: { $0.contains("* 1 EXISTS") }))

            let byeRes = imapCmd("A7", "LOGOUT")
            XCTAssertTrue(byeRes.last?.hasPrefix("A7 OK ") == true)
        }
    }

    func testAppleNotesOverIMAPCreateAppendFetchHeaderFieldsUpdateAndExpunge() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-apple-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("notes.db")
        let store = try SQLiteStore(databaseURL: dbURL)
        try store.upsertUser(username: "zigvee", password: "notes-test-pass-123", role: "admin")
        store.close()

        func freePort() -> UInt16 {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    #if canImport(Darwin)
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif os(Windows)
                    zvBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            return UInt16(bigEndian: bound.sin_port)
        }

        let imapPort = freePort()
        let mailServer = BuiltInMailServer(config: BuiltInMailServerConfig(
            host: "127.0.0.1",
            mailDomain: "zigvee.com",
            databaseURL: dbURL,
            smtpPort: 0,
            submissionPort: 0,
            imapsPort: 0,
            imapPort: imapPort
        ))
        try mailServer.start()
        defer { mailServer.stop() }

        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = imapPort.bigEndian
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(rc, 0)
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let s = MailSocketStream(fd: fd)

        func imapCmd(_ tag: String, _ cmd: String) -> [String] {
            s.write("\(tag) \(cmd)\r\n")
            var lines: [String] = []
            while let l = s.readLine() {
                lines.append(l)
                if l.hasPrefix("\(tag) ") { break }
            }
            return lines
        }

        // 1. Greeting advertises UIDPLUS and LITERAL+
        let greeting = s.readLine() ?? ""
        XCTAssertTrue(greeting.contains("UIDPLUS"))
        XCTAssertTrue(greeting.contains("LITERAL+"))

        let loginRes = imapCmd("N1", "LOGIN \"zigvee@zigvee.com\" \"notes-test-pass-123\"")
        XCTAssertTrue(loginRes.last?.hasPrefix("N1 OK ") == true)

        // 2. Hierarchy delimiter + default Notes mailbox + custom sub-mailbox
        let delimRes = imapCmd("N2", "LIST \"\" \"\"")
        XCTAssertTrue(delimRes.contains(where: { $0.contains("\\Noselect") && $0.contains("\"/\"") }))

        let list1 = imapCmd("N3", "LIST \"\" \"*\"")
        XCTAssertTrue(list1.contains(where: { $0.contains("\"Notes\"") }))

        XCTAssertTrue(imapCmd("N4", "CREATE \"Notes\"").last?.hasPrefix("N4 OK ") == true)
        XCTAssertTrue(imapCmd("N5", "SUBSCRIBE \"Notes\"").last?.hasPrefix("N5 OK ") == true)
        XCTAssertTrue(imapCmd("N6", "CREATE \"Notes/Work\"").last?.hasPrefix("N6 OK ") == true)

        let list2 = imapCmd("N7", "LIST \"\" \"*\"")
        XCTAssertTrue(list2.contains(where: { $0.contains("\\HasChildren") && $0.contains("\"Notes\"") }))
        XCTAssertTrue(list2.contains(where: { $0.contains("\"Notes/Work\"") }))

        // 3. APPEND an Apple Note (synchronizing literal) and verify [APPENDUID 1 <uid>]
        let noteUUID = "11223344-5566-7788-99AA-BBCCDDEEFF00"
        let noteV1 = [
            "Content-Type: text/html; charset=utf-8",
            "From: zigvee@zigvee.com",
            "Subject: Grocery List",
            "Date: Mon, 28 Dec 2026 14:15:00 -0600",
            "X-Uniform-Type-Identifier: com.apple.mail-note",
            "X-Universally-Unique-Identifier: \(noteUUID)",
            "X-Mail-Created-Date: Mon, 28 Dec 2026 14:15:00 -0600",
            "Message-Id: <note-v1@zigvee.com>",
            "",
            "<html><body><div>Grocery List</div><div><br></div><div>Coffee &amp; Milk</div></body></html>"
        ].joined(separator: "\r\n")
        let noteV1Data = Data(noteV1.utf8)

        s.write("N8 APPEND \"Notes\" (\\Seen) \"28-Dec-2026 14:15:00 -0600\" {\(noteV1Data.count)}\r\n")
        let cont = s.readLine() ?? ""
        XCTAssertTrue(cont.hasPrefix("+ "))
        s.writeData(noteV1Data)
        s.write("\r\n")
        let appendResp1 = s.readLine() ?? ""
        XCTAssertTrue(appendResp1.hasPrefix("N8 OK [APPENDUID 1 "))

        // Extract UID1 from [APPENDUID 1 <uid>]
        let uid1Str = appendResp1
            .components(separatedBy: "[APPENDUID 1 ").dropFirst().first?
            .components(separatedBy: "]").first ?? ""
        let uid1 = try XCTUnwrap(Int64(uid1Str))

        // 4. SELECT Notes -> 1 EXISTS, verify HEADER.FIELDS filtering + Apple X-* preservation
        let selNotes = imapCmd("N9", "SELECT \"Notes\"")
        XCTAssertTrue(selNotes.contains(where: { $0.contains("* 1 EXISTS") }))

        let hdrFetch = imapCmd(
            "N10",
            "UID FETCH 1:* (FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS (Subject From X-Uniform-Type-Identifier X-Universally-Unique-Identifier)])"
        ).joined(separator: "\n")
        XCTAssertTrue(hdrFetch.contains("BODY[HEADER.FIELDS (Subject From X-Uniform-Type-Identifier X-Universally-Unique-Identifier)]"))
        XCTAssertTrue(hdrFetch.contains("X-Uniform-Type-Identifier: com.apple.mail-note"))
        XCTAssertTrue(hdrFetch.contains("X-Universally-Unique-Identifier: \(noteUUID)"))
        XCTAssertTrue(hdrFetch.contains("Subject: Grocery List"))
        XCTAssertFalse(hdrFetch.contains("X-Mail-Created-Date:"))

        // 5. UID SEARCH HEADER by Apple Note UUID
        let searchRes = imapCmd("N11", "UID SEARCH HEADER X-Universally-Unique-Identifier \(noteUUID)")
        XCTAssertTrue(searchRes.contains(where: { $0.contains("* SEARCH \(uid1)") }))

        // 6. UID FETCH BODY.PEEK[] returns exact HTML body verbatim
        let fullFetch = imapCmd("N12", "UID FETCH \(uid1) (BODY.PEEK[])").joined(separator: "\n")
        XCTAssertTrue(fullFetch.contains("Coffee &amp; Milk"))
        XCTAssertTrue(fullFetch.contains("X-Uniform-Type-Identifier: com.apple.mail-note"))

        // 7. Edit note flow: APPEND v2 via LITERAL+ {N+}, UID STORE +FLAGS (\Deleted), UID EXPUNGE uid1
        let noteV2 = noteV1.replacingOccurrences(of: "Coffee &amp; Milk", with: "Coffee, Milk &amp; Eggs")
        let noteV2Data = Data(noteV2.utf8)
        s.write("N13 APPEND \"Notes\" (\\Seen) {\(noteV2Data.count)+}\r\n")
        s.writeData(noteV2Data)
        s.write("\r\n")
        let appendResp2 = s.readLine() ?? ""
        XCTAssertTrue(appendResp2.hasPrefix("N13 OK [APPENDUID 1 "))
        let uid2Str = appendResp2
            .components(separatedBy: "[APPENDUID 1 ").dropFirst().first?
            .components(separatedBy: "]").first ?? ""
        let uid2 = try XCTUnwrap(Int64(uid2Str))
        XCTAssertGreaterThan(uid2, uid1)

        XCTAssertTrue(imapCmd("N14", "UID STORE \(uid1) +FLAGS.SILENT (\\Deleted)").last?.hasPrefix("N14 OK ") == true)
        let expungeRes = imapCmd("N15", "UID EXPUNGE \(uid1)")
        XCTAssertTrue(expungeRes.contains(where: { $0.contains("* 1 EXPUNGE") }))
        XCTAssertTrue(expungeRes.last?.hasPrefix("N15 OK ") == true)

        // Notes now has 1 message (v2), and Trash & INBOX remain completely clean (0 messages)
        let selNotesAfter = imapCmd("N16", "SELECT \"Notes\"")
        XCTAssertTrue(selNotesAfter.contains(where: { $0.contains("* 1 EXISTS") }))
        let v2Fetch = imapCmd("N17", "UID FETCH \(uid2) (BODY.PEEK[])").joined(separator: "\n")
        XCTAssertTrue(v2Fetch.contains("Coffee, Milk &amp; Eggs"))

        let trashStatus = imapCmd("N18", "STATUS \"Trash\" (MESSAGES)")
        XCTAssertTrue(trashStatus.contains(where: { $0.contains("MESSAGES 0") }))
        let inboxStatus = imapCmd("N19", "STATUS \"INBOX\" (MESSAGES)")
        XCTAssertTrue(inboxStatus.contains(where: { $0.contains("MESSAGES 0") }))

        // 8. RENAME and DELETE custom sub-mailbox
        XCTAssertTrue(imapCmd("N20", "RENAME \"Notes/Work\" \"Notes/Projects\"").last?.hasPrefix("N20 OK ") == true)
        let list3 = imapCmd("N21", "LIST \"\" \"*\"")
        XCTAssertTrue(list3.contains(where: { $0.contains("\"Notes/Projects\"") }))
        XCTAssertFalse(list3.contains(where: { $0.contains("\"Notes/Work\"") }))

        XCTAssertTrue(imapCmd("N22", "DELETE \"Notes/Projects\"").last?.hasPrefix("N22 OK ") == true)
        let list4 = imapCmd("N23", "LIST \"\" \"*\"")
        XCTAssertFalse(list4.contains(where: { $0.contains("\"Notes/Projects\"") }))

        // 9. Mail custom folder + RFC 6851 UID MOVE (zero ghost duplicates in Trash)
        XCTAssertTrue(greeting.contains("MOVE"))
        XCTAssertTrue(imapCmd("N24", "CREATE \"Receipts\"").last?.hasPrefix("N24 OK ") == true)
        let receiptMsg = "From: shop@example.org\r\nTo: zigvee@zigvee.com\r\nSubject: Order #42\r\n\r\nThank you for your order.\r\n"
        let receiptData = Data(receiptMsg.utf8)
        s.write("N25 APPEND \"INBOX\" {\\(receiptData.count)+}\r\n".replacingOccurrences(of: "\\(receiptData.count)", with: "\(receiptData.count)"))
        s.writeData(receiptData)
        s.write("\r\n")
        let appendInbox = s.readLine() ?? ""
        XCTAssertTrue(appendInbox.hasPrefix("N25 OK [APPENDUID 1 "))
        let inboxUIDStr = appendInbox
            .components(separatedBy: "[APPENDUID 1 ").dropFirst().first?
            .components(separatedBy: "]").first ?? ""
        let inboxUID = try XCTUnwrap(Int64(inboxUIDStr))

        XCTAssertTrue(imapCmd("N26", "SELECT \"INBOX\"").contains(where: { $0.contains("* 1 EXISTS") }))
        let moveRes = imapCmd("N27", "UID MOVE \(inboxUID) \"Receipts\"")
        XCTAssertTrue(moveRes.contains(where: { $0.contains("COPYUID 1 \(inboxUID)") }))
        XCTAssertTrue(moveRes.contains(where: { $0.contains("* 1 EXPUNGE") }))
        XCTAssertTrue(moveRes.last?.hasPrefix("N27 OK ") == true)

        XCTAssertTrue(imapCmd("N28", "STATUS \"INBOX\" (MESSAGES)").contains(where: { $0.contains("MESSAGES 0") }))
        XCTAssertTrue(imapCmd("N29", "STATUS \"Trash\" (MESSAGES)").contains(where: { $0.contains("MESSAGES 0") }))
        XCTAssertTrue(imapCmd("N30", "STATUS \"Receipts\" (MESSAGES)").contains(where: { $0.contains("MESSAGES 1") }))

        XCTAssertTrue(imapCmd("N31", "LOGOUT").last?.hasPrefix("N31 OK ") == true)
    }

    func testInlineCIDHTMLImagesPreservedOverSMTPIMAPAndResolvedInWebmail() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-cid-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. Parse multipart/related with Content-ID and application/octet-stream PNG
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let pngB64 = pngBytes.base64EncodedString()
        let rawEmail = [
            "From: sender@example.org",
            "To: zigvee@zigvee.com",
            "Subject: Inline Logo Verification",
            "MIME-Version: 1.0",
            "Content-Type: multipart/related; boundary=\"REL_BOUNDARY\"",
            "",
            "--REL_BOUNDARY",
            "Content-Type: text/html; charset=utf-8",
            "",
            "<html><body><img src=\"cid:logo12345\" alt=\"Logo\"><p>Hello HTML</p></body></html>",
            "--REL_BOUNDARY",
            "Content-Type: application/octet-stream; name=\"header.png\"",
            "Content-ID: <logo12345>",
            "Content-Disposition: inline; filename=\"header.png\"",
            "Content-Transfer-Encoding: base64",
            "",
            pngB64,
            "--REL_BOUNDARY--",
            ""
        ].joined(separator: "\r\n")

        let parsed = ZigveeMIME.parse(rawData: Data(rawEmail.utf8))
        XCTAssertEqual(parsed.attachments.count, 1)
        XCTAssertEqual(parsed.attachments.first?.contentId, "logo12345")
        XCTAssertEqual(parsed.attachments.first?.contentType, "image/png")

        // 2. Built RFC 5322 fallback keeps multipart/related + Content-ID
        let rebuilt = String(decoding: ZigveeMIME.buildRFC5322(
            from: parsed.from, to: parsed.to, subject: parsed.subject,
            messageId: "<cid-1@zigvee.com>", bodyText: parsed.bodyText,
            bodyHTML: parsed.bodyHTML, attachments: parsed.attachments
        ), as: UTF8.self)
        XCTAssertTrue(rebuilt.contains("multipart/related"))
        XCTAssertTrue(rebuilt.contains("Content-ID: <logo12345>"))

        // 3. Deliver via SMTP -> verify IMAP preserves raw Content-ID AND Webmail resolves cid: to data:image/png;base64,...
        let dbURL = tmp.appendingPathComponent("cid.db")
        let store = try SQLiteStore(databaseURL: dbURL)
        try store.upsertUser(username: "zigvee", password: "cid-test-password-1", role: "admin")
        store.close()

        func freePort() -> UInt16 {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    #if canImport(Darwin)
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif os(Windows)
                    zvBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            return UInt16(bigEndian: bound.sin_port)
        }

        let smtpPort = freePort()
        let imapPort = freePort()
        let webPort = freePort()

        let mailServer = BuiltInMailServer(config: BuiltInMailServerConfig(
            host: "127.0.0.1", mailDomain: "zigvee.com", databaseURL: dbURL,
            smtpPort: smtpPort, submissionPort: 0, imapsPort: 0, imapPort: imapPort
        ))
        try mailServer.start()
        defer { mailServer.stop() }

        let webServer = BuiltInWebServer(config: BuiltInWebServerConfig(
            host: "127.0.0.1", port: webPort, rootDirectory: tmp,
            databasePath: dbURL, apiSeedUser: "zigvee", apiSeedPassword: "cid-test-password-1"
        ))
        try webServer.start()
        defer { webServer.stop() }

        func connectLocal(port: UInt16) throws -> (Int32, MailSocketStream) {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = port.bigEndian
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard rc == 0 else { close(fd); throw NSError(domain: "CIDTest", code: 1) }
            var tv = timeval(tv_sec: 10, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            return (fd, MailSocketStream(fd: fd))
        }

        // SMTP inbound delivery
        do {
            let (fd, s) = try connectLocal(port: smtpPort)
            defer { close(fd) }
            _ = s.readLine()
            s.write("EHLO remote.example\r\n")
            while let l = s.readLine() { if l.hasPrefix("250 ") { break } }
            s.write("MAIL FROM:<sender@example.org>\r\n"); _ = s.readLine()
            s.write("RCPT TO:<zigvee@zigvee.com>\r\n"); _ = s.readLine()
            s.write("DATA\r\n"); _ = s.readLine()
            s.writeData(Data(rawEmail.utf8))
            s.write("\r\n.\r\n")
            XCTAssertTrue(s.readLine()?.hasPrefix("250 ") == true)
            s.write("QUIT\r\n"); _ = s.readLine()
        }

        // IMAP FETCH BODY[] returns verbatim multipart/related + Content-ID
        do {
            let (fd, s) = try connectLocal(port: imapPort)
            defer { close(fd) }
            _ = s.readLine()
            func cmd(_ tag: String, _ text: String) -> [String] {
                s.write("\(tag) \(text)\r\n")
                var lines: [String] = []
                while let l = s.readLine() {
                    lines.append(l)
                    if l.hasPrefix("\(tag) ") { break }
                }
                return lines
            }
            XCTAssertTrue(cmd("C1", "LOGIN \"zigvee@zigvee.com\" \"cid-test-password-1\"").last?.hasPrefix("C1 OK ") == true)
            XCTAssertTrue(cmd("C2", "SELECT INBOX").contains(where: { $0.contains("* 1 EXISTS") }))
            let bodyResp = cmd("C3", "FETCH 1 (BODY.PEEK[])").joined(separator: "\n")
            XCTAssertTrue(bodyResp.contains("multipart/related"))
            XCTAssertTrue(bodyResp.contains("Content-ID: <logo12345>"))
            _ = cmd("C4", "LOGOUT")
        }

        // Webmail GET /api/emails/1 resolves cid:logo12345 to data:image/png;base64,...
        let loginURL = URL(string: "http://127.0.0.1:\(webServer.boundPort)/api/login")!
        var loginReq = URLRequest(url: loginURL)
        loginReq.httpMethod = "POST"
        loginReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        loginReq.httpBody = Data("{\"username\":\"zigvee\",\"password\":\"cid-test-password-1\"}".utf8)
        let sem1 = DispatchSemaphore(value: 0)
        var cookieHeader = ""
        URLSession.shared.dataTask(with: loginReq) { _, resp, _ in
            if let http = resp as? HTTPURLResponse,
               let sc = http.allHeaderFields["Set-Cookie"] as? String {
                cookieHeader = sc.split(separator: ";").first.map(String.init) ?? ""
            }
            sem1.signal()
        }.resume()
        sem1.wait()
        XCTAssertFalse(cookieHeader.isEmpty)

        var getReq = URLRequest(url: URL(string: "http://127.0.0.1:\(webServer.boundPort)/api/emails/1")!)
        getReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        let sem2 = DispatchSemaphore(value: 0)
        var bodyHTML = ""
        URLSession.shared.dataTask(with: getReq) { data, _, _ in
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let email = obj["email"] as? [String: Any] {
                bodyHTML = (email["body_html"] as? String) ?? ""
            }
            sem2.signal()
        }.resume()
        sem2.wait()
        XCTAssertTrue(bodyHTML.contains("data:image/png;base64,\(pngB64)"))
        XCTAssertFalse(bodyHTML.contains("cid:logo12345"))
    }

    func testCalDAVCardDAVMobileConfigAndIMAPIdleSpecialUse() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigvee-dav-idle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbURL = tmp.appendingPathComponent("dav.db")
        let store = try SQLiteStore(databaseURL: dbURL)
        try store.upsertUser(username: "zigvee", password: "dav-test-password-1", role: "admin")
        store.close()

        func freePort() -> UInt16 {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    #if canImport(Darwin)
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif os(Windows)
                    zvBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            return UInt16(bigEndian: bound.sin_port)
        }

        let webPort = freePort()
        let smtpPort = freePort()
        let imapPort = freePort()

        let webServer = BuiltInWebServer(config: BuiltInWebServerConfig(
            host: "127.0.0.1", port: webPort, rootDirectory: tmp,
            databasePath: dbURL, apiSeedUser: "zigvee", apiSeedPassword: "dav-test-password-1"
        ))
        try webServer.start()
        defer { webServer.stop() }

        let mailServer = BuiltInMailServer(config: BuiltInMailServerConfig(
            host: "127.0.0.1", mailDomain: "zigvee.com", databaseURL: dbURL,
            smtpPort: smtpPort, submissionPort: 0, imapsPort: 0, imapPort: imapPort
        ))
        try mailServer.start()
        defer { mailServer.stop() }

        let basicAuth = "Basic " + Data("zigvee@zigvee.com:dav-test-password-1".utf8).base64EncodedString()

        func rawHTTP(_ method: String, _ path: String, headers: [String: String] = [:], body: Data = Data()) throws -> (status: Int, headers: String, body: String) {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = webServer.boundPort.bigEndian
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard rc == 0 else { throw NSError(domain: "DAVTest", code: 1) }
            var tv = timeval(tv_sec: 10, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var reqLines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1", "Connection: close", "Content-Length: \(body.count)"]
            for (k, v) in headers { reqLines.append("\(k): \(v)") }
            var payload = Data((reqLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            payload.append(body)
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var off = 0
                while off < payload.count {
                    let n = send(fd, base.advanced(by: off), payload.count - off, 0)
                    if n <= 0 { break }
                    off += n
                }
            }
            var resp = Data()
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                resp.append(buf, count: n)
            }
            let str = String(decoding: resp, as: UTF8.self)
            let parts = str.components(separatedBy: "\r\n\r\n")
            let hdrs = parts.first ?? ""
            let b = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : ""
            let statusLine = hdrs.components(separatedBy: "\r\n").first ?? ""
            let code = Int(statusLine.split(separator: " ").dropFirst().first ?? "0") ?? 0
            return (code, hdrs, b)
        }

        // 1. Well-known CalDAV & CardDAV discovery + Principal
        let wkCal = try rawHTTP("PROPFIND", "/.well-known/caldav")
        XCTAssertEqual(wkCal.status, 301)
        XCTAssertTrue(wkCal.headers.contains("Location: /caldav/"))

        let wkCard = try rawHTTP("PROPFIND", "/.well-known/carddav")
        XCTAssertEqual(wkCard.status, 301)
        XCTAssertTrue(wkCard.headers.contains("Location: /carddav/"))

        let unauth = try rawHTTP("PROPFIND", "/caldav/")
        XCTAssertEqual(unauth.status, 401)

        let rootProp = try rawHTTP("PROPFIND", "/caldav/", headers: ["Authorization": basicAuth, "Depth": "0"])
        XCTAssertEqual(rootProp.status, 207)
        XCTAssertTrue(rootProp.body.contains("/dav/principals/zigvee/"))

        let princ = try rawHTTP("PROPFIND", "/dav/principals/zigvee/", headers: ["Authorization": basicAuth, "Depth": "0"])
        XCTAssertEqual(princ.status, 207)
        XCTAssertTrue(princ.body.contains("/caldav/zigvee/"))
        XCTAssertTrue(princ.body.contains("/carddav/zigvee/"))

        // 2. CalDAV PUT VEVENT + VTODO Reminder, REPORT calendar-multiget, GET, combined .ics feed
        let calHome = try rawHTTP("PROPFIND", "/caldav/zigvee/", headers: ["Authorization": basicAuth, "Depth": "1"])
        XCTAssertEqual(calHome.status, 207)
        XCTAssertTrue(calHome.body.contains("/caldav/zigvee/personal/"))
        XCTAssertTrue(calHome.body.contains("/caldav/zigvee/reminders/"))
        XCTAssertTrue(calHome.body.contains("VEVENT") && calHome.body.contains("VTODO"))

        let eventICS = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:ev-001\r\nDTSTART:20261230T150000Z\r\nDTEND:20261230T160000Z\r\nSUMMARY:Zigvee Launch Review\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let putEv = try rawHTTP("PUT", "/caldav/zigvee/personal/ev-001.ics", headers: ["Authorization": basicAuth, "Content-Type": "text/calendar"], body: Data(eventICS.utf8))
        XCTAssertEqual(putEv.status, 201)
        XCTAssertTrue(putEv.headers.contains("ETag:"))

        let todoICS = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTODO\r\nUID:todo-001\r\nSUMMARY:Buy Coffee\r\nSTATUS:NEEDS-ACTION\r\nEND:VTODO\r\nEND:VCALENDAR\r\n"
        let putTodo = try rawHTTP("PUT", "/caldav/zigvee/personal/todo-001.ics", headers: ["Authorization": basicAuth, "Content-Type": "text/calendar"], body: Data(todoICS.utf8))
        XCTAssertEqual(putTodo.status, 201)

        let mgetXML = "<C:calendar-multiget xmlns:D=\"DAV:\" xmlns:C=\"urn:ietf:params:xml:ns:caldav\"><D:prop><D:getetag/><C:calendar-data/></D:prop><D:href>/caldav/zigvee/personal/ev-001.ics</D:href></C:calendar-multiget>"
        let repCal = try rawHTTP("REPORT", "/caldav/zigvee/personal/", headers: ["Authorization": basicAuth, "Depth": "1"], body: Data(mgetXML.utf8))
        XCTAssertEqual(repCal.status, 207)
        XCTAssertTrue(repCal.body.contains("Zigvee Launch Review"))
        XCTAssertFalse(repCal.body.contains("Buy Coffee"))

        let getEv = try rawHTTP("GET", "/caldav/zigvee/personal/ev-001.ics", headers: ["Authorization": basicAuth])
        XCTAssertEqual(getEv.status, 200)
        XCTAssertTrue(getEv.body.contains("Zigvee Launch Review"))

        let getFeed = try rawHTTP("GET", "/caldav/zigvee/personal.ics", headers: ["Authorization": basicAuth])
        XCTAssertEqual(getFeed.status, 200)
        XCTAssertTrue(getFeed.body.contains("BEGIN:VCALENDAR"))
        XCTAssertTrue(getFeed.body.contains("Zigvee Launch Review"))

        // 3. CardDAV PUT vCard, REPORT addressbook-multiget, GET
        let vcf = "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:ct-001\r\nFN:Ada Lovelace\r\nEMAIL:ada@example.org\r\nEND:VCARD\r\n"
        let putCt = try rawHTTP("PUT", "/carddav/zigvee/contacts/ct-001.vcf", headers: ["Authorization": basicAuth, "Content-Type": "text/vcard"], body: Data(vcf.utf8))
        XCTAssertEqual(putCt.status, 201)

        let getCt = try rawHTTP("GET", "/carddav/zigvee/contacts/ct-001.vcf", headers: ["Authorization": basicAuth])
        XCTAssertEqual(getCt.status, 200)
        XCTAssertTrue(getCt.body.contains("Ada Lovelace"))

        // 4. Web REST APIs (Calendar, Contacts, Delivery Logs, Apple .mobileconfig)
        let loginResp = try rawHTTP("POST", "/api/login", headers: ["Content-Type": "application/json"], body: Data("{\"username\":\"zigvee\",\"password\":\"dav-test-password-1\"}".utf8))
        XCTAssertEqual(loginResp.status, 200)
        let setCookie = loginResp.headers.components(separatedBy: "\r\n")
            .first(where: { $0.lowercased().hasPrefix("set-cookie:") })?
            .components(separatedBy: ":").dropFirst().joined(separator: ":")
            .split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        XCTAssertFalse(setCookie.isEmpty)

        let calList = try rawHTTP("GET", "/api/calendar/events", headers: ["Cookie": setCookie])
        XCTAssertEqual(calList.status, 200)
        XCTAssertTrue(calList.body.contains("Zigvee Launch Review"))
        XCTAssertTrue(calList.body.contains("Buy Coffee"))

        let ctList = try rawHTTP("GET", "/api/contacts", headers: ["Cookie": setCookie])
        XCTAssertEqual(ctList.status, 200)
        XCTAssertTrue(ctList.body.contains("Ada Lovelace"))

        let prof = try rawHTTP("GET", "/api/apple/mobileconfig", headers: ["Cookie": setCookie])
        XCTAssertEqual(prof.status, 200)
        XCTAssertTrue(prof.body.contains("com.apple.mail.managed"))
        XCTAssertTrue(prof.body.contains("com.apple.caldav.account"))
        XCTAssertTrue(prof.body.contains("com.apple.carddav.account"))
        XCTAssertTrue(prof.body.contains("/dav/principals/zigvee/"))

        let davProf = try rawHTTP("GET", "/api/apple/mobileconfig?scope=dav", headers: ["Cookie": setCookie])
        XCTAssertEqual(davProf.status, 200)
        XCTAssertFalse(davProf.body.contains("com.apple.mail.managed"))
        XCTAssertTrue(davProf.body.contains("com.apple.caldav.account"))
        XCTAssertTrue(davProf.body.contains("com.apple.carddav.account"))
        XCTAssertTrue(davProf.body.contains("/dav/principals/zigvee/"))

        let delivLogs = try rawHTTP("GET", "/api/emails/delivery-logs", headers: ["Cookie": setCookie])
        XCTAssertEqual(delivLogs.status, 200)
        XCTAssertTrue(delivLogs.body.contains("\"logs\""))

        // 5. IMAP SPECIAL-USE (Junk, Archive) + RFC 2177 IDLE instant push notification
        func openLocal(port: UInt16) throws -> (Int32, MailSocketStream) {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = port.bigEndian
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard rc == 0 else { close(fd); throw NSError(domain: "IDLETest", code: 1) }
            var tv = timeval(tv_sec: 10, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            return (fd, MailSocketStream(fd: fd))
        }

        let (ifd, isock) = try openLocal(port: imapPort)
        defer { close(ifd) }
        let greet = isock.readLine() ?? ""
        XCTAssertTrue(greet.contains("IDLE"))
        XCTAssertTrue(greet.contains("SPECIAL-USE"))

        func imapCmd(_ tag: String, _ text: String) -> [String] {
            isock.write("\(tag) \(text)\r\n")
            var out: [String] = []
            while let l = isock.readLine() {
                out.append(l)
                if l.hasPrefix("\(tag) ") { break }
            }
            return out
        }

        XCTAssertTrue(imapCmd("I1", "LOGIN \"zigvee@zigvee.com\" \"dav-test-password-1\"").last?.hasPrefix("I1 OK ") == true)
        let listOut = imapCmd("I2", "LIST \"\" \"*\"").joined(separator: "\n")
        XCTAssertTrue(listOut.contains("\\Junk") && listOut.contains("\"Junk\""))
        XCTAssertTrue(listOut.contains("\\Archive") && listOut.contains("\"Archive\""))
        XCTAssertTrue(imapCmd("I3", "SELECT INBOX").contains(where: { $0.contains("* 0 EXISTS") }))

        // Enter IDLE and deliver an SMTP message concurrently -> expect instant "* 1 EXISTS" push!
        isock.write("I4 IDLE\r\n")
        XCTAssertEqual(isock.readLine()?.hasPrefix("+ idling"), true)

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            if let (sfd, ssock) = try? openLocal(port: smtpPort) {
                defer { close(sfd) }
                _ = ssock.readLine()
                ssock.write("EHLO push.example\r\n")
                while let l = ssock.readLine() { if l.hasPrefix("250 ") { break } }
                ssock.write("MAIL FROM:<push@example.org>\r\n"); _ = ssock.readLine()
                ssock.write("RCPT TO:<zigvee@zigvee.com>\r\n"); _ = ssock.readLine()
                ssock.write("DATA\r\n"); _ = ssock.readLine()
                ssock.write("From: push@example.org\r\nTo: zigvee@zigvee.com\r\nSubject: Push Test\r\n\r\nInstant IDLE!\r\n.\r\n")
                _ = ssock.readLine()
                ssock.write("QUIT\r\n"); _ = ssock.readLine()
            }
        }

        let pushLine = isock.readLine() ?? ""
        XCTAssertEqual(pushLine, "* 1 EXISTS")
        isock.write("DONE\r\n")
        XCTAssertTrue((isock.readLine() ?? "").hasPrefix("I4 OK "))
        _ = imapCmd("I5", "LOGOUT")
    }

    func testCameraCommand() {
        for line in ["-cam -facedection -gui", "--cam", "-CAM -facedetection", "-gui -cam"] {
            XCTAssertTrue(CLIOptions.wantsCamera(line.components(separatedBy: " ")), line)
        }
        // The words can also be part of a question or another option's value.
        for line in ["--gui", "-p -cam", "--gui --gui-port 8000"] {
            XCTAssertFalse(CLIOptions.wantsCamera(line.components(separatedBy: " ")), line)
        }
        XCTAssertFalse(CLIOptions.wantsCamera([]))
    }
}
