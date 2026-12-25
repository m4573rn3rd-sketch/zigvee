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

    // AUTOLOOP_INSERT_TESTS_HERE
}
