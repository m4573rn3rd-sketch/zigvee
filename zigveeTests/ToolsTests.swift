import XCTest

final class ToolsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-ai-tools-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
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

    func testWriteAndReadFileWithLineRange() throws {
        let nestedPath = tempDir.appendingPathComponent("sub/notes.txt").path
        let content = "line1\nline2\nline3\nline4"

        let (writeRes, writeSummary) = LocalTools.execute(
            name: "write_file",
            args: ["path": nestedPath, "content": content]
        )
        let writeObj = try decodeJSON(writeRes)
        XCTAssertEqual(writeObj["ok"] as? Bool, true)
        XCTAssertTrue(writeSummary.contains("wrote"))

        let (readRes, _) = LocalTools.execute(
            name: "read_file",
            args: ["path": nestedPath, "start_line": 2, "end_line": 3]
        )
        let readObj = try decodeJSON(readRes)
        XCTAssertEqual(readObj["total_lines"] as? Int, 4)
        XCTAssertEqual(readObj["content"] as? String, "2: line2\n3: line3")
    }

    func testReadMissingFileReturnsErrorJSON() throws {
        let missing = tempDir.appendingPathComponent("does-not-exist.txt").path
        let (res, _) = LocalTools.execute(name: "read_file", args: ["path": missing])
        let obj = try decodeJSON(res)
        XCTAssertNotNil(obj["error"] as? String)
    }

    func testListDirSortsDirectoriesBeforeFiles() throws {
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent("z_dir"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent("a_dir"), withIntermediateDirectories: true)
        try "hello".write(to: tempDir.appendingPathComponent("b_file.txt"), atomically: true, encoding: .utf8)
        try "world".write(to: tempDir.appendingPathComponent("a_file.txt"), atomically: true, encoding: .utf8)

        let (res, summary) = LocalTools.execute(name: "list_dir", args: ["path": tempDir.path])
        let obj = try decodeJSON(res)
        let entries = try XCTUnwrap(obj["entries"] as? [[String: Any]])
        let names = entries.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["a_dir", "z_dir", "a_file.txt", "b_file.txt"])
        XCTAssertTrue(summary.contains("4 entries"))
    }

    func testRunCommandCapturesStdoutStderrAndExitCode() throws {
        let (res, summary) = LocalTools.execute(
            name: "run_command",
            args: ["command": "echo out_ok && echo err_note >&2", "cwd": tempDir.path]
        )
        let obj = try decodeJSON(res)
        XCTAssertEqual(obj["exit_code"] as? Int, 0)
        XCTAssertEqual((obj["stdout"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), "out_ok")
        XCTAssertEqual((obj["stderr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), "err_note")
        XCTAssertTrue(summary.contains("exit 0"))
    }

    func testRunCommandRejectsEmptyCommand() throws {
        let (res, _) = LocalTools.execute(name: "run_command", args: ["command": "   "])
        let obj = try decodeJSON(res)
        XCTAssertEqual(obj["error"] as? String, "Empty command")
    }

    func testUnknownToolReturnsError() throws {
        let (res, _) = LocalTools.execute(name: "launch_missiles", args: [:])
        let obj = try decodeJSON(res)
        XCTAssertTrue((obj["error"] as? String)?.contains("Unknown tool") == true)
    }

    func testTruncatePreservesShortTextAndTruncatesLongText() {
        XCTAssertEqual(LocalTools.truncate("abc", limit: 10), "abc")
        let truncated = LocalTools.truncate("abcdefghij", limit: 4)
        XCTAssertTrue(truncated.hasPrefix("abcd"))
        XCTAssertTrue(truncated.contains("truncated 6 chars"))
    }

    func testFormatPreviewShowsRelevantDetails() {
        let cmdPreview = LocalTools.formatPreview(
            name: "run_command",
            args: ["command": "ls -la", "cwd": "/tmp"]
        )
        XCTAssertTrue(cmdPreview.contains("run_command"))
        XCTAssertTrue(cmdPreview.contains("ls -la"))
        XCTAssertTrue(cmdPreview.contains("/tmp"))

        let manyLines = (1...20).map { "line \($0)" }.joined(separator: "\n")
        let writePreview = LocalTools.formatPreview(
            name: "write_file",
            args: ["path": "/tmp/out.txt", "content": manyLines]
        )
        XCTAssertTrue(writePreview.contains("8 more lines"))
    }

    func testConfirmRespectsAutoApproveAndSessionApprovedSet() {
        var approved: Set<String> = []
        XCTAssertEqual(
            LocalTools.confirm(name: "list_dir", args: [:], autoApproveAll: true, approvedTools: &approved),
            .allow
        )

        approved.insert("read_file")
        XCTAssertEqual(
            LocalTools.confirm(name: "read_file", args: ["path": "/tmp/a"], autoApproveAll: false, approvedTools: &approved),
            .allow
        )
    }
}
