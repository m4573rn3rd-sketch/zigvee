import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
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

    private static func rawHTTPGet(port: UInt16, path: String) throws -> String {
        #if os(Linux)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else {
            throw NSError(domain: "LinuxCoreTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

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
}
