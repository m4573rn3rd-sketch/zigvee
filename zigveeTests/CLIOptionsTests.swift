import XCTest

final class CLIOptionsTests: XCTestCase {
    func testDefaultValues() throws {
        let opts = try CLIOptions.parse(["zigvee"])
        XCTAssertEqual(opts.ctxSize, 4096)
        XCTAssertEqual(opts.temperature, 0.7, accuracy: 0.0001)
        XCTAssertEqual(opts.maxTokens, 2048)
        XCTAssertFalse(opts.noTools)
        XCTAssertFalse(opts.autoApprove)
        XCTAssertFalse(opts.noThink)
        XCTAssertFalse(opts.hideThinking)
        XCTAssertTrue(opts.showStats)
        XCTAssertFalse(opts.listModels)
        XCTAssertFalse(opts.verbose)
        XCTAssertFalse(opts.showHelp)
        XCTAssertTrue(opts.promptParts.isEmpty)
        XCTAssertNil(opts.model)
        XCTAssertNil(opts.url)
    }

    func testParsesAllFlagsAndPositionalPrompt() throws {
        let opts = try CLIOptions.parse([
            "zigvee",
            "-m", "my-model.gguf",
            "--models-dir", "/tmp/models",
            "--url", "http://127.0.0.1:8080",
            "-s", "Be brief.",
            "-c", "8192",
            "-t", "0.25",
            "--max-tokens", "512",
            "--no-tools",
            "-y",
            "--no-think",
            "--hide-thinking",
            "--no-stats",
            "--list-models",
            "-v",
            "hello", "world"
        ])

        XCTAssertEqual(opts.model, "my-model.gguf")
        XCTAssertEqual(opts.modelsDir.path, "/tmp/models")
        XCTAssertEqual(opts.url?.absoluteString, "http://127.0.0.1:8080")
        XCTAssertEqual(opts.systemPrompt, "Be brief.")
        XCTAssertEqual(opts.ctxSize, 8192)
        XCTAssertEqual(opts.temperature, 0.25, accuracy: 0.0001)
        XCTAssertEqual(opts.maxTokens, 512)
        XCTAssertTrue(opts.noTools)
        XCTAssertTrue(opts.autoApprove)
        XCTAssertTrue(opts.noThink)
        XCTAssertTrue(opts.hideThinking)
        XCTAssertFalse(opts.showStats)
        XCTAssertTrue(opts.listModels)
        XCTAssertTrue(opts.verbose)
        XCTAssertEqual(opts.promptParts, ["hello", "world"])
    }

    func testDoubleDashPassesDashPrefixedWordsAsPrompt() throws {
        let opts = try CLIOptions.parse(["zigvee", "--", "-not-a-flag", "--also-prompt"])
        XCTAssertEqual(opts.promptParts, ["-not-a-flag", "--also-prompt"])
    }

    func testRejectsUnknownOption() {
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "--bogus"])) { error in
            XCTAssertTrue(error.localizedDescription.contains("Unknown option"))
        }
    }

    func testRejectsMissingOptionValue() {
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "-m"])) { error in
            XCTAssertTrue(error.localizedDescription.contains("Missing value"))
        }
    }

    func testRejectsOutOfRangeTemperature() {
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "-t", "2.5"]))
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "-t", "-0.1"]))
    }

    func testRejectsInvalidCtxSizeAndMaxTokens() {
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "-c", "0"]))
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "-c", "abc"]))
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "--max-tokens", "-5"]))
    }

    func testRejectsInvalidURL() {
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "--url", "not-a-url"]))
    }

    func testVersionFlagAndDeveloperMetadata() throws {
        let opts = try CLIOptions.parse(["zigvee", "--version"])
        XCTAssertTrue(opts.showVersion)
        XCTAssertEqual(AppMetadata.developerName, "Brandon McClain")
        XCTAssertEqual(AppMetadata.developerEmail, "m3573rn3rd@gmail.com")
        XCTAssertEqual(AppMetadata.companyName, "Zigvee LLC")
        XCTAssertTrue(AppMetadata.versionLine.contains("Brandon McClain"))
        XCTAssertTrue(AppMetadata.versionLine.contains("m3573rn3rd@gmail.com"))
        XCTAssertTrue(AppMetadata.versionLine.contains("Zigvee LLC"))
    }

    func testWebServerCLIFlagsAndValidation() throws {
        let opts = try CLIOptions.parse([
            "zigvee",
            "--serve-web",
            "--web-host", "127.0.0.1",
            "--web-port", "8088",
            "--web-root", "/tmp/www"
        ])
        XCTAssertTrue(opts.serveWeb)
        XCTAssertEqual(opts.webHost, "127.0.0.1")
        XCTAssertEqual(opts.webPort, 8088)
        XCTAssertEqual(opts.webRoot.path, "/tmp/www")

        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "--web-port", "0"]))
        XCTAssertThrowsError(try CLIOptions.parse(["zigvee", "--web-port", "notaport"]))
    }

    func testBuiltInWebServerRendersHTMLCSSJSSVGAndBlocksTraversal() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-ai-web-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        try "<!doctype html><html><body><h1>Zigvee Live</h1></body></html>"
            .write(to: tmp.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "body { color: #38bdf8; }"
            .write(to: tmp.appendingPathComponent("styles.css"), atomically: true, encoding: .utf8)
        try "console.log('zigvee-ready');"
            .write(to: tmp.appendingPathComponent("app.js"), atomically: true, encoding: .utf8)
        try "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\"><circle cx=\"5\" cy=\"5\" r=\"4\"/></svg>"
            .write(to: tmp.appendingPathComponent("logo.svg"), atomically: true, encoding: .utf8)

        let cfg = BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp)
        let server = BuiltInWebServer(config: cfg)
        try server.start()
        defer { server.stop() }

        let port = server.boundPort
        XCTAssertGreaterThan(port, 0)

        // 1. / resolves index.html with text/html
        let (htmlData, htmlResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/")!)
        let htmlHTTP = try XCTUnwrap(htmlResp as? HTTPURLResponse)
        XCTAssertEqual(htmlHTTP.statusCode, 200)
        XCTAssertEqual(htmlHTTP.value(forHTTPHeaderField: "Content-Type"), "text/html; charset=utf-8")
        XCTAssertTrue(String(data: htmlData, encoding: .utf8)?.contains("Zigvee Live") == true)

        // 2. .css renders text/css
        let (cssData, cssResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/styles.css")!)
        let cssHTTP = try XCTUnwrap(cssResp as? HTTPURLResponse)
        XCTAssertEqual(cssHTTP.statusCode, 200)
        XCTAssertEqual(cssHTTP.value(forHTTPHeaderField: "Content-Type"), "text/css; charset=utf-8")
        XCTAssertTrue(String(data: cssData, encoding: .utf8)?.contains("#38bdf8") == true)

        // 3. .js renders application/javascript
        let (jsData, jsResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/app.js")!)
        let jsHTTP = try XCTUnwrap(jsResp as? HTTPURLResponse)
        XCTAssertEqual(jsHTTP.statusCode, 200)
        XCTAssertEqual(jsHTTP.value(forHTTPHeaderField: "Content-Type"), "application/javascript; charset=utf-8")
        XCTAssertTrue(String(data: jsData, encoding: .utf8)?.contains("zigvee-ready") == true)

        // 4. .svg renders image/svg+xml
        let (svgData, svgResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/logo.svg")!)
        let svgHTTP = try XCTUnwrap(svgResp as? HTTPURLResponse)
        XCTAssertEqual(svgHTTP.statusCode, 200)
        XCTAssertEqual(svgHTTP.value(forHTTPHeaderField: "Content-Type"), "image/svg+xml")
        XCTAssertTrue(String(data: svgData, encoding: .utf8)?.contains("<svg") == true)

        // 4b. .dmg and .zip serve download MIME types with Content-Disposition: attachment
        try Data([0x50, 0x4B, 0x03, 0x04]).write(to: tmp.appendingPathComponent("local-ai.zip"))
        try Data([0x78, 0x01, 0x00, 0x00]).write(to: tmp.appendingPathComponent("LocalAI.dmg"))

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

        // 5. /_health returns 200 JSON
        let (healthData, healthResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/_health")!)
        XCTAssertEqual((healthResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(data: healthData, encoding: .utf8)?.contains("\"status\":\"ok\"") == true)

        // 6. Missing asset returns 404
        let (_, missingResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/nope.html")!)
        XCTAssertEqual((missingResp as? HTTPURLResponse)?.statusCode, 404)

        // 7. Path traversal is rejected with .forbidden / 403
        switch server.resolveRequestPath("/%2e%2e/%2e%2e/etc/passwd") {
        case .forbidden: break
        default: XCTFail("Expected .forbidden for path traversal attempt")
        }

        // 8. POST returns 405 Method Not Allowed
        var postReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        postReq.httpMethod = "POST"
        let (_, postResp) = try await URLSession.shared.data(for: postReq)
        XCTAssertEqual((postResp as? HTTPURLResponse)?.statusCode, 405)
    }
}
