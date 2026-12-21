import Foundation
import XCTest

/// Deterministic URLProtocol stub for testing ChatClient SSE streaming without a live llama-server.
final class MockSSEURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) throws -> (statusCode: Int, body: Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "MockSSE", code: -1))
            return
        }

        do {
            let (status, body) = try currentHandler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSSEURLProtocol.self]
        return URLSession(configuration: config)
    }
}

final class ChatClientTests: XCTestCase {
    override func tearDown() {
        MockSSEURLProtocol.lock.lock()
        MockSSEURLProtocol.handler = nil
        MockSSEURLProtocol.lock.unlock()
        super.tearDown()
    }

    private func makeClient() -> ChatClient {
        ChatClient(
            baseURL: URL(string: "http://127.0.0.1:9999")!,
            showThinking: false,
            enableThinking: true,
            enableTools: true,
            session: MockSSEURLProtocol.makeSession()
        )
    }

    func testStreamsContentAndTimings() async throws {
        let sse = """
        data: {"choices":[{"delta":{"reasoning_content":"let me think"}}]}

        data: {"choices":[{"delta":{"content":"Hello "}}]}

        data: {"choices":[{"delta":{"content":"world!"}}],"timings":{"predicted_n":2,"predicted_per_second":16.5,"prompt_n":10,"prompt_per_second":100.0}}

        data: [DONE]

        """
        MockSSEURLProtocol.handler = { _ in (200, Data(sse.utf8)) }

        let client = makeClient()
        let result = try await client.streamOnce(
            messages: [["role": "user", "content": "hi"]],
            printPrefix: false
        )

        XCTAssertEqual(result.content, "Hello world!")
        XCTAssertTrue(result.toolCalls.isEmpty)
        XCTAssertFalse(result.interrupted)
        XCTAssertEqual(result.timings?["predicted_n"] as? Int, 2)
        XCTAssertEqual(result.timings?["predicted_per_second"] as? Double ?? 0, 16.5, accuracy: 0.01)
    }

    func testReassemblesMultiChunkStreamedToolCalls() async throws {
        let sse = """
        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"list_","arguments":"{\\"path\\":"}}]}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"dir","arguments":"\\"/tmp\\"}"}}]}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_b","type":"function","function":{"name":"read_file","arguments":"{\\"path\\":\\"/tmp/x\\"}"}}]}}]}

        data: [DONE]

        """
        MockSSEURLProtocol.handler = { _ in (200, Data(sse.utf8)) }

        let client = makeClient()
        let result = try await client.streamOnce(
            messages: [["role": "user", "content": "inspect /tmp"]],
            printPrefix: false
        )

        XCTAssertEqual(result.toolCalls.count, 2)
        XCTAssertEqual(result.toolCalls[0].id, "call_a")
        XCTAssertEqual(result.toolCalls[0].name, "list_dir")
        XCTAssertEqual(result.toolCalls[0].arguments, "{\"path\":\"/tmp\"}")
        XCTAssertEqual(result.toolCalls[1].id, "call_b")
        XCTAssertEqual(result.toolCalls[1].name, "read_file")
        XCTAssertEqual(result.toolCalls[1].arguments, "{\"path\":\"/tmp/x\"}")
    }

    func testSurfacesSSEErrorEventInsteadOfBlankReply() async {
        // Regression test: llama-server sends HTTP 200 SSE with an {"error": ...} chunk on Metal compute failure.
        let sse = """
        data: {"error":{"code":500,"message":"Compute error.","type":"server_error"}}

        """
        MockSSEURLProtocol.handler = { _ in (200, Data(sse.utf8)) }

        let client = makeClient()
        do {
            _ = try await client.streamOnce(
                messages: [["role": "user", "content": "hi"]],
                printPrefix: false
            )
            XCTFail("Expected streamOnce to throw on SSE error event")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Compute error."))
        }
    }

    func testThrowsOnNon200HTTPResponse() async {
        MockSSEURLProtocol.handler = { _ in (503, Data("Loading model".utf8)) }

        let client = makeClient()
        do {
            _ = try await client.streamOnce(
                messages: [["role": "user", "content": "hi"]],
                printPrefix: false
            )
            XCTFail("Expected HTTP 503 error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("HTTP 503"))
        }
    }
}
