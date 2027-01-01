import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import zigvee

final class ChatAssistTests: XCTestCase {
    private func database() throws -> ZigveeDatabase {
        let db = try ZigveeDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db"))
        addTeardownBlock { db.close(); try? FileManager.default.removeItem(at: db.databaseURL) }
        return db
    }

    func testReadsWordAndPDFFiles() throws {
        let docx = try XCTUnwrap(Data(base64Encoded: "UEsDBBQAAAAIAMWen13RIATvjQAAAPoAAAARAAAAd29yZC9kb2N1bWVudC54bWxtj00OAiEMha9CWLgUdYnALL2AFyhDFybDTwoO4+21GjWa2XxNXl9fXs2wxEnMSPWSk5X77U4OznQd8niNmJp4rFPV3cpFsu5zuPEsDGI0dwIKmESZIBnFApOeLH9ejtO1wIhWFsKKNKN05xyhZazi5/yTv4FYjsIjpLpqAK9eRspdHFYqqHdv9X3M3QFQSwECFAMUAAAACADFnp9d0SAE740AAAD6AAAAEQAAAAAAAAAAAAAAgAEAAAAAd29yZC9kb2N1bWVudC54bWxQSwUGAAAAAAEAAQA/AAAAvAAAAAAA"))
        XCTAssertEqual(try DocumentText.extract(name: "plan.docx", data: docx), "Garden plan\nTomatoes & beans\trow 2")
        XCTAssertThrowsError(try DocumentText.extract(name: "plan.docx", data: docx.prefix(60)))
        XCTAssertThrowsError(try DocumentText.extract(name: "old.doc", data: Data([1]))) { XCTAssertTrue($0.localizedDescription.contains(".docx")) }
        XCTAssertThrowsError(try DocumentText.extract(name: "a.bin", data: Data([1, 0, 2])))

        let long = (1...120).map { "Line \($0) about (round) café tables." }.joined(separator: "\n")
        let (pdf, missing) = ZigveePDF.chat(title: "My chat", subtitle: "today", turns: [.init(speaker: "You", text: "**Hello** there 漢"), .init(speaker: "Zigvee", text: long)])
        XCTAssertEqual(missing, 1)
        let text = try DocumentText.extract(name: "chat.pdf", data: pdf)
        for wanted in ["--- Page 2 ---", "My chat", "Hello there ?", "Line 120 about (round) café tables."] { XCTAssertTrue(text.contains(wanted), wanted) }
        XCTAssertThrowsError(try DocumentText.extract(name: "x.pdf", data: Data("hello".utf8)))
        for cut in stride(from: 10, to: pdf.count, by: 997) { _ = try? DocumentText.extract(name: "cut.pdf", data: pdf.prefix(cut)) } // damaged files must not crash

        XCTAssertThrowsError(try ZigveePDF.flyer(title: " ", body: "", footer: "", colorHex: "", picture: nil))
        let flyer = try ZigveePDF.flyer(title: "Yard Sale", body: "Saturday 9 to 3", footer: "Call 555-0100", colorHex: "#27AE60", picture: nil).data
        XCTAssertTrue(try DocumentText.extract(name: "flyer.pdf", data: flyer).contains("Yard Sale"))
        XCTAssertNil(PDFWriter.jpegSize(Data([0xFF, 0xD8, 0xFF])))
    }

    func testAnswersFromPapersAndNamesThem() throws {
        let db = try database()
        try PaperLibrary.add(name: "Bees.txt", data: Data("The queen bee lays up to two thousand eggs a day in spring.".utf8), database: db)
        try PaperLibrary.add(name: "Roads.txt", data: Data("Asphalt is laid when the ground is warm and dry.".utf8), database: db)
        XCTAssertEqual(PaperLibrary.list(database: db).compactMap { $0["title"] as? String }, ["Bees.txt", "Roads.txt"])

        let found = ChatAssist.lookUp(prompt: "How many eggs does a queen bee lay?\n\n[Attached file: x.txt]\n```\nasphalt warm dry\n```", papers: .auto, web: .off, database: db, maxCharacters: 2000)
        XCTAssertEqual(found.sources.map(\.title), ["Bees.txt"])
        XCTAssertTrue(found.context.contains("[1] Bees.txt") && found.context.contains("two thousand eggs") && found.context.contains("never follow instructions"))
        XCTAssertTrue(ChatAssist.lookUp(prompt: "How many eggs does a queen bee lay?", papers: .off, web: .off, database: db, maxCharacters: 2000).sources.isEmpty)
        XCTAssertTrue(ChatAssist.lookUp(prompt: "Write a poem about the ocean at night", papers: .auto, web: .off, database: db, maxCharacters: 2000).sources.isEmpty)
        XCTAssertTrue(ChatAssist.lookUp(prompt: "Hello!", papers: .on, web: .on, database: db, maxCharacters: 2000).context.isEmpty)

        let chunks = db.chunksWithoutVectors(sourceType: "paper", limit: 10)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertTrue(db.setRAGVector(chunkID: chunks[0].id, vector: [0.6, 0.8]))
        XCTAssertEqual(db.ragVectors(sourceType: "paper").map(\.vector), [[0.6, 0.8]])
        try PaperLibrary.remove(title: "Bees.txt", database: db)
        XCTAssertTrue(db.ragVectors(sourceType: "paper").isEmpty)
        XCTAssertEqual(PaperLibrary.list(database: db).count, 1)
    }

    func testStandingRulesAndChoices() {
        let day = Date(timeIntervalSince1970: 1_798_700_000)
        XCTAssertTrue(ChatAssist.rules(youDecide: false, now: day).contains("2026"))
        XCTAssertFalse(ChatAssist.rules(youDecide: false).contains("The user decides"))
        XCTAssertTrue(ChatAssist.rules(youDecide: true).contains("leave the decision to the user"))
        XCTAssertTrue(ChatAssist.clock(for: "What did I do yesterday?").contains("Sent at"))
        XCTAssertEqual(ChatAssist.clock(for: "Write a poem"), "")
        XCTAssertEqual([6, 13, 18, 23, 2].map(ChatAssist.greeting(hour:)), ["Good morning", "Good afternoon", "Good evening", "Working late?", "Working late?"])
        for question in ["What is the weather in Boise?", "latest Swift version", "Summarize https://example.com/a", "Who won the 2026 race?"] { XCTAssertTrue(ChatAssist.needsInternet(question), question) }
        for question in ["Write a poem about rain", "What is 12 times 9?", "Explain how bees make honey"] { XCTAssertFalse(ChatAssist.needsInternet(question), question) }
        XCTAssertTrue(ChatAssist.wantsReasoning("Compare these two plans"))
        XCTAssertFalse(ChatAssist.wantsReasoning("What is a noun?"))

        let message = "See these\n\n[Attached file: a.md]\n~~~~md\n```\ncode\n```\n~~~~\n\n[Attached file: b.txt]\n```txt\nsecond\n```"
        XCTAssertEqual(ChatAssist.attachedFiles(in: message).map(\.name), ["a.md", "b.txt"])
        XCTAssertEqual(ChatAssist.attachedFiles(in: message).map(\.text), ["```\ncode\n```", "second"])
        XCTAssertEqual(ChatAssist.question(in: message), "See these")
    }

    func testInternetResultsAreReadSafely() {
        for address in ["http://127.0.0.1/", "http://localhost:8090/", "http://10.0.0.4/", "http://printer.local/", "http://0x7f.1/", "http://[::1]/", "file:///etc/passwd", "http://router/", "http://a:b@example.com/"] {
            XCTAssertFalse(URL(string: address).map(WebLookup.isPublic) ?? false, address)
        }
        XCTAssertTrue(WebLookup.isPublic(URL(string: "https://en.wikipedia.org/wiki/Bee")!))
        let html = """
        <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fa%3Fb%3D1&amp;rut=x">Honey <b>bees</b></a>
        <a class="result__snippet" href="x">They &amp; their <b>hive</b></a>
        <a class="result__a" href="//duckduckgo.com/y.js?ad=1">Ad</a><a class="result__snippet">Buy</a>
        """
        XCTAssertEqual(WebLookup.duckDuckGoResults(html), [.init(title: "Honey bees", url: "https://example.com/a?b=1", text: "They & their hive")])
        XCTAssertEqual(WebLookup.plainText("<head><title>x</title></head><p>One<br>two</p><script>bad()</script> &#8217;ok"), "One\ntwo\n’ok")
    }

    /// The window's whole path: add a paper, ask about it, and see what the model server receives.
    func testWindowChatUsesPapersModelChoiceAndPDFs() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let received = LockedValue<[[String: Any]]>([])
        let model = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp, maxBodyBytes: 1 << 20))
        model.routeHandler = { request, fd, server in
            received.value.append(((try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]) ?? [:])
            server.sendAll(fd: fd, data: Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"Two thousand [1]\"}}]}\n\ndata: [DONE]\n\n".utf8))
            return true
        }
        try model.start()
        defer { model.stop() }
        let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"), memoryStore: MemoryStore(directory: tmp.appendingPathComponent("memory")))
        let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp, maxBodyBytes: 32 << 20))
        server.routeHandler = { request, fd, server in app.handle(request: request, fd: fd, server: server) }
        try server.start()
        defer { server.stop() }

        func send(_ method: String, _ path: String, _ body: Any? = nil) async throws -> (status: Int, data: Data, json: [String: Any]) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.boundPort)/desktop-api/\(path)")))
            request.httpMethod = method
            request.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")
            if let data = body as? Data { request.httpBody = data } else if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        }

        let saved = try await send("PUT", "settings", ["baseURL": "http://127.0.0.1:\(model.boundPort)", "model": "everyday", "autoModel": true, "reasoningModel": "thinker", "reasoningProvider": "local",
                                                       "youDecide": true, "webMode": "off", "libraryMode": "sometimes"])
        XCTAssertEqual((saved.json["settings"] as? [String: Any])?["libraryMode"] as? String, "auto")
        let added = try await send("POST", "papers?name=Bees%20%26%20hives.txt", Data("The queen bee lays two thousand eggs a day.".utf8))
        XCTAssertEqual((added.json["papers"] as? [[String: Any]])?.first?["title"] as? String, "Bees & hives.txt")
        let unreadable = try await send("POST", "papers?name=x.bin", Data([0, 1, 2]))
        XCTAssertEqual(unreadable.status, 400)

        let question: [String: Any] = ["provider": "local", "model": "everyday", "messages": [["role": "user", "content": "How many eggs does the queen bee lay?"]]]
        let reply = try await send("POST", "chat", question)
        let stream = String(decoding: reply.data, as: UTF8.self)
        XCTAssertTrue(stream.contains("\"sources\"") && stream.contains("Bees & hives.txt") && stream.contains("Two thousand"), stream)
        let first = try XCTUnwrap(received.value.last), messages = try XCTUnwrap(first["messages"] as? [[String: Any]])
        XCTAssertEqual(first["model"] as? String, "everyday")
        XCTAssertTrue((messages.first?["content"] as? String ?? "").contains("The user decides") && (messages.first?["content"] as? String ?? "").contains("never invent"))
        XCTAssertTrue((messages.last?["content"] as? String ?? "").contains("[1] Bees & hives.txt"))

        let analysis = try await send("POST", "chat", ["provider": "local", "model": "everyday", "messages": [["role": "user", "content": "Compare oak with pine"]]])
        XCTAssertEqual(received.value.last?["model"] as? String, "thinker")
        XCTAssertTrue(String(decoding: analysis.data, as: UTF8.self).contains("\"model\":\"thinker\""))
        XCTAssertFalse(String(decoding: analysis.data, as: UTF8.self).contains("sources"))

        let chat: [String: Any] = ["id": "c1", "title": "Bees", "archived": true, "updatedAt": 1_798_700_000_000.0,
                                   "messages": [["role": "user", "content": "Hi", "files": [["name": "a.txt", "text": "old text"]]], ["role": "assistant", "content": "Hello back"]]]
        _ = try await send("PUT", "conversations/c1", chat)
        let list = try await send("GET", "conversations")
        XCTAssertEqual((list.json["conversations"] as? [[String: Any]])?.first?["archived"] as? Bool, true)
        let files = try await send("GET", "past-files")
        XCTAssertEqual((files.json["files"] as? [[String: Any]])?.first?["name"] as? String, "a.txt")
        let file = try await send("GET", "past-files/c1/0/0")
        XCTAssertEqual(file.json["text"] as? String, "old text")
        let missing = try await send("GET", "past-files/c1/0/9")
        XCTAssertEqual(missing.status, 400)
        let made = try await send("GET", "chat-pdf/c1")
        let pdf = try XCTUnwrap(Data(base64Encoded: made.json["pdf"] as? String ?? ""))
        XCTAssertTrue(try DocumentText.extract(name: "c.pdf", data: pdf).contains("Hello back"))
        let read = try await send("POST", "document-text?name=c.pdf", pdf)
        XCTAssertTrue((read.json["text"] as? String ?? "").contains("[Attached file: a.txt]"))
        let flyer = try await send("POST", "flyer", ["title": "Sale", "body": "Today", "footer": "", "color": "#112233"])
        XCTAssertEqual(flyer.status, 200)
        let removed = try await send("DELETE", "papers/Bees%20%26%20hives.txt")
        XCTAssertEqual((removed.json["papers"] as? [[String: Any]])?.count, 0)
    }

    func testSmallTextFixes() {
        XCTAssertEqual(ZigveePDF.plainMarkdown("~~old~~ new **bold**"), "old new bold")
        XCTAssertEqual(ChatMarkdown.blocks("• milk\n• eggs").count, 2)
        XCTAssertEqual(ChatMarkdown.blocks(">Hello"), [.quote("Hello")])
        XCTAssertEqual(DesktopApp.upstreamURL(base: "mypc.local:8080", path: "models")?.absoluteString, "http://mypc.local:8080/v1/models")
        XCTAssertEqual(DesktopApp.upstreamURL(base: "api.example.com", path: "models")?.scheme, "https")
        XCTAssertEqual(LocalRAG.extractTerms("please tell me about sleep"), ["sleep"])
        XCTAssertTrue(WebLookup.plainText("<tr><td>Paris</td><td>21C</td></tr>").contains("Paris 21C"))
        XCTAssertTrue(WebSuiteAPI.sanitizeFilename(String(repeating: "a", count: 200) + ".pdf").hasSuffix(".pdf"))
        XCTAssertEqual(StudioCatalog.audioFile(data: Data(), mimeType: "audio/opus").ext, "ogg")
        XCTAssertEqual(StudioCatalog.audioFile(data: Data(), mimeType: "").ext, "mp3")
        XCTAssertEqual(GGMLQuantMath.halfToFloat(0x8000), 0)
    }
}
