import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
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
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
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
}
