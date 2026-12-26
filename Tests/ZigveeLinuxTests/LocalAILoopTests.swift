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

    func testLocalAI_QuantMathEdgeCases() throws {
        // Test 1: Quantize and dequantize a block of 32 zeros using quantizeQ8_0
        let zeros = [Float](repeating: 0, count: 32)
        let quantizedZeros = GGMLQuantMath.quantizeQ8_0(zeros)
        XCTAssertEqual(quantizedZeros.count, 34)
        let dequantizedZeros = GGMLQuantMath.dequantizeQ8_0(quantizedZeros, count: 32)
        XCTAssertTrue(dequantizedZeros.allSatisfy { $0.isZero })

        // Test 2: Quantize and dequantize a tricky array with NaN, Inf, -Inf, and 1.0
        let tricky: [Float] = [Float.nan, Float.infinity, -Float.infinity, 1.0]
        let quantizedTricky = GGMLQuantMath.quantizeQ8_0(tricky)
        let dequantizedTricky = GGMLQuantMath.dequantizeQ8_0(quantizedTricky, count: tricky.count)
        XCTAssertTrue(dequantizedTricky.allSatisfy { $0.isFinite })

        // Test 3: Round-trip quantizeF16 and dequantizeF16 with a small set of numbers
        let nums: [Float] = [-1.5, -0.25, 0.0, 2.5]
        let quantizedNums = GGMLQuantMath.quantizeF16(nums)
        let dequantizedNums = GGMLQuantMath.dequantizeF16(quantizedNums, count: nums.count)
        for (a, b) in zip(nums, dequantizedNums) {
            XCTAssertEqual(a, b, accuracy: Float(0.01))
        }

        // Test 4: Prune magnitude with different ratios
        var w: [Float] = [0.1, -0.2, 0.3, -0.4, 0.5, -0.6, 0.7, -0.8]
        let (zeroed0, threshold0) = GGMLQuantMath.pruneMagnitude(&w, ratio: 0.0)
        XCTAssertEqual(zeroed0, 0)
        let (zeroed25, threshold25) = GGMLQuantMath.pruneMagnitude(&w, ratio: 0.25)
        XCTAssertTrue(zeroed25 >= 2)
    }

    func testLocalAI_DesktopValidationAndTags() throws {
        // Test isValidConversationID
        XCTAssertFalse(DesktopApp.isValidConversationID(""))
        XCTAssertFalse(DesktopApp.isValidConversationID("../evil"))
        XCTAssertFalse(DesktopApp.isValidConversationID("has space"))
        XCTAssertFalse(DesktopApp.isValidConversationID(String(repeating: "a", count: 65)))
        XCTAssertTrue(DesktopApp.isValidConversationID("chat-123-ABC"))

        // Test normalizeTags
        let normalizedTags = DesktopApp.normalizeTags([" #Swift ", "swift", "Zigvee#"])
        XCTAssertEqual(normalizedTags, ["Swift", "Zigvee"])

        // Test mcpEndpoints
        if let endpoints = DesktopApp.mcpEndpoints(from: "http://127.0.0.1:8090/") {
            XCTAssertEqual(endpoints.mcpURL.absoluteString, "http://127.0.0.1:8090/mcp")
        } else {
            XCTFail("Expected non-nil MCP endpoints")
        }

        if let _ = DesktopApp.mcpEndpoints(from: "ftp://evil") {
            XCTFail("Expected nil MCP endpoints for invalid URL")
        }
    }

    // AUTOLOOP_INSERT_TESTS_HERE
}
