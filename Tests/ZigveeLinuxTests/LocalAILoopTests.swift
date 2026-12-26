import Foundation
import XCTest
@testable import zigvee

/// Regression test suite automatically expanded and verified by `tools/local_ai_loop.py`
/// using the local `Qwen2.5-Coder-7B` model on Metal.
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

    // AUTOLOOP_INSERT_TESTS_HERE
}
