import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import zigvee

/// Local tools, token ledger, storage, model files and the GGUF trainer behind `zigvee --gui`.
final class DesktopFeatureTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-feature-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Trainer

    /// The analytic gradient of every kind of tensor must match a finite-difference estimate along its own direction.
    func testTrainerGradientsMatchFiniteDifferences() {
        let model = DesktopLlamaModel(preset: "micro", contextLength: 64)
        let tokens = DesktopByteTokenizer.encode("Zigvee learns quickly.")
        let inputs = Array(tokens.dropLast()), targets = Array(tokens.dropFirst())
        for _ in 0..<5 { _ = model.trainStep(inputs: inputs, targets: targets, learningRate: 0.01, weightDecay: 0) } // leave the near-zero start
        let gradients = model.gradients(inputs: inputs, targets: targets).gradients
        let layerPaths: [WritableKeyPath<DesktopLlamaModel.Layer, DesktopLlamaModel.Parameter>] =
            [\.attnNorm, \.q, \.k, \.v, \.o, \.ffnNorm, \.gate, \.up, \.down]
        var targetsToCheck: [(String, Int, ReferenceWritableKeyPath<DesktopLlamaModel, [Float]>)] = [
            ("embedding", 0, \.embedding.value), ("outputNorm", gradients.count - 2, \.outputNorm.value), ("output", gradients.count - 1, \.output.value)
        ]
        for l in 0..<2 {
            for (i, path) in layerPaths.enumerated() {
                let base: ReferenceWritableKeyPath<DesktopLlamaModel, DesktopLlamaModel.Layer> = \.layers[l]
                targetsToCheck.append(("layer \(l) tensor \(i)", 1 + l * 9 + i, base.appending(path: path).appending(path: \.value)))
            }
        }
        for (name, index, path) in targetsToCheck {
            let gradient = gradients[index]
            let norm = gradient.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
            guard norm > 1e-4 else { continue }
            let original = model[keyPath: path]
            let step: Float = 0.02
            model[keyPath: path] = zip(original, gradient).map { $0 + step * $1 / norm }
            let up = model.loss(inputs: inputs, targets: targets)
            model[keyPath: path] = zip(original, gradient).map { $0 - step * $1 / norm }
            let down = model.loss(inputs: inputs, targets: targets)
            model[keyPath: path] = original
            let estimate = (up - down) / (2 * step)
            XCTAssertEqual(estimate, norm, accuracy: max(0.01, norm * 0.08), "\(name): analytic \(norm) vs numeric \(estimate)")
        }
    }

    func testTrainerLearnsAndRoundTripsGGUF() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var config = DesktopTrainingConfig()
        config.preset = "micro"; config.contextLength = 128; config.seqLen = 32; config.steps = 40; config.learningRate = 0.01
        let output = folder.appendingPathComponent("models/tiny.gguf")
        let run = DesktopTrainingRun()
        run.run(dataset: String(repeating: "User: Hello!\nAssistant: Hi there!\n\n", count: 4), config: config, resume: nil, output: output)
        let status = run.snapshot(since: 0)
        XCTAssertNil(status["error"])
        XCTAssertEqual(status["running"] as? Bool, false)
        let losses = try XCTUnwrap(status["losses"] as? [Double])
        XCTAssertEqual(losses.count, 40)
        XCTAssertLessThan(losses.suffix(5).reduce(0, +) / 5, losses[0] * 0.6)

        let data = try Data(contentsOf: output)
        XCTAssertEqual(data.prefix(4), Data("GGUF".utf8))
        let tensors = try XCTUnwrap(GGUFReader.float32Tensors(data))
        XCTAssertEqual(tensors.count, 1 + 2 * 9 + 2)
        XCTAssertEqual(tensors["token_embd.weight"]?.count, 64 * 259)
        let reloaded = DesktopLlamaModel(preset: "micro", contextLength: 128)
        XCTAssertTrue(reloaded.load(gguf: data))
        XCTAssertEqual(reloaded.ggufData(name: config.modelName, author: AppMetadata.developerName), data)
        XCTAssertFalse(DesktopLlamaModel(preset: "tiny", contextLength: 128).load(gguf: data), "size mismatch must be refused")
        XCTAssertNil(GGUFReader.float32Tensors(data.prefix(data.count / 2)), "truncated files must be refused")
        XCTAssertNil(GGUFReader.float32Tensors(Data("GGUF".utf8) + Data(repeating: 0xFF, count: 64)))

        XCTAssertEqual(DesktopApp.trainingText(fromJSONL: #"{"prompt":"a","response":"b"}"# + "\n" + #"{"messages":[{"role":"user","content":"x"},{"role":"assistant","content":"y"}]}"#),
                       "User: a\nAssistant: b\n\nUser: x\nAssistant: y")
    }

    // MARK: Tool calling

    func testToolPayloadsAndStreamsForEveryProvider() throws {
        let tools = LocalTools.schema
        let call: [String: Any] = ["id": "c1", "type": "function", "thought_signature": "sig", "function": ["name": "list_dir", "arguments": #"{"path":"C:\\"}"#]]
        let messages: [[String: Any]] = [
            ["role": "system", "content": "S"], ["role": "user", "content": "look"],
            ["role": "assistant", "content": "", "tool_calls": [call, ["id": "c2", "type": "function", "function": ["name": "get_current_time", "arguments": "{}"]]]],
            ["role": "tool", "tool_call_id": "c1", "content": #"{"entries":[]}"#], ["role": "tool", "tool_call_id": "c2", "content": "plain"]
        ]
        let gemini = DesktopChatPayloads.gemini(messages: messages, temperature: 1, topP: 1, maxTokens: 10, tools: tools, enableThinking: false)
        let contents = try XCTUnwrap(gemini["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.count, 3)
        let callParts = try XCTUnwrap(contents[1]["parts"] as? [[String: Any]])
        XCTAssertEqual(callParts[0]["thoughtSignature"] as? String, "sig")
        let results = try XCTUnwrap(contents[2]["parts"] as? [[String: Any]])
        XCTAssertEqual(results.compactMap { ($0["functionResponse"] as? [String: Any])?["name"] as? String }, ["list_dir", "get_current_time"])
        let declarations = try XCTUnwrap(((gemini["tools"] as? [[String: Any]])?.first)?["functionDeclarations"] as? [[String: Any]])
        XCTAssertEqual(declarations.count, tools.count)
        XCTAssertNotNil((gemini["generationConfig"] as? [String: Any])?["thinkingConfig"])

        let claude = DesktopChatPayloads.anthropic(model: "claude", messages: messages, temperature: 1, maxTokens: 10, tools: tools)
        let turns = try XCTUnwrap(claude["messages"] as? [[String: Any]])
        XCTAssertEqual((turns[1]["content"] as? [[String: Any]])?.compactMap { $0["type"] as? String }, ["tool_use", "tool_use"])
        XCTAssertEqual((turns[2]["content"] as? [[String: Any]])?.compactMap { $0["tool_use_id"] as? String }, ["c1", "c2"])
        XCTAssertNotNil((claude["tools"] as? [[String: Any]])?.first?["input_schema"])

        let openAI = DesktopChatPayloads.openAI(model: "m", messages: messages, temperature: 1, topP: 1, maxTokens: 10, strictOpenAI: true, tools: tools)
        let sentCall = try XCTUnwrap(((openAI["messages"] as? [[String: Any]])?[2]["tool_calls"] as? [[String: Any]])?.first)
        XCTAssertNil(sentCall["thought_signature"])
        XCTAssertNotNil(sentCall["function"])

        func deltas(_ kind: SSETranslator.Kind, _ lines: [String]) -> [[String: Any]] {
            let translator = SSETranslator(kind: kind)
            let text = String(decoding: translator.feed(Data((lines.joined(separator: "\n\n") + "\n\n").utf8)), as: UTF8.self)
            return text.components(separatedBy: "\n").compactMap { line -> [String: Any]? in
                guard line.hasPrefix("data: "), let json = DesktopHTTP.object(Data(line.dropFirst(6).utf8)) else { return nil }
                let delta = (json["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any]
                return (delta?["tool_calls"] as? [[String: Any]])?.first
            }
        }
        let fromGemini = deltas(.gemini, [#"data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"list_dir","args":{"path":"."}},"thoughtSignature":"abc"}]}}]}"#])
        XCTAssertEqual(fromGemini.count, 1)
        XCTAssertEqual(fromGemini[0]["thought_signature"] as? String, "abc")
        XCTAssertEqual((fromGemini[0]["function"] as? [String: Any])?["name"] as? String, "list_dir")
        let fromClaude = deltas(.claude, [
            #"data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tu_1","name":"read_file","input":{}}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\"a.txt\"}"}}"#
        ])
        XCTAssertEqual(fromClaude.count, 3)
        XCTAssertEqual(fromClaude[0]["id"] as? String, "tu_1")
        XCTAssertEqual(fromClaude.compactMap { ($0["function"] as? [String: Any])?["arguments"] as? String }.joined(), #"{"path":"a.txt"}"#)
    }

    /// More output than a pipe buffer holds used to stall run_command until its timeout.
    func testRunCommandHandlesLargeOutput() {
        #if os(Windows)
        let command = "powershell -NoProfile -Command \"'x' * 300000\""
        #else
        let command = "head -c 300000 /dev/zero | tr '\\0' x"
        #endif
        let started = Date()
        let outcome = LocalTools.execute(name: "run_command", args: ["command": command])
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
        XCTAssertTrue(outcome.result.contains("xxxxxxxx"))
        XCTAssertFalse(LocalTools.isErrorResult(outcome.result, summary: outcome.summary))
    }

    // MARK: Routes

    func testToolLedgerStorageAndLibraryRoutes() async throws {
        let tmp = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let app = DesktopApp(dataDirectory: tmp.appendingPathComponent("data"), memoryStore: MemoryStore(directory: tmp.appendingPathComponent("memory")))
        let server = BuiltInWebServer(config: BuiltInWebServerConfig(host: "127.0.0.1", port: 0, rootDirectory: tmp, maxBodyBytes: 32 * 1024 * 1024))
        server.routeHandler = { request, fd, server in app.handle(request: request, fd: fd, server: server) }
        try server.start()
        defer { server.stop() }

        func call(_ method: String, _ path: String, _ body: Any? = nil, key: String? = nil) async throws -> (status: Int, json: [String: Any]) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.boundPort)/desktop-api/\(path)")))
            request.httpMethod = method
            request.setValue("1", forHTTPHeaderField: "X-Zigvee-Desktop")
            if let key { request.setValue(key, forHTTPHeaderField: "X-Zigvee-Key") }
            if let data = body as? Data { request.httpBody = data } else if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        }

        // Tools need the per-launch key, and relative paths land in the working folder.
        let work = tmp.appendingPathComponent("work")
        let settings = try await call("PUT", "settings", ["workingDirectory": DesktopLauncher.nativePath(work)])
        XCTAssertEqual(settings.status, 200)
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.path))
        let write: [String: Any] = ["name": "write_file", "args": ["path": "note.txt", "content": "hi"]]
        let refused = try await call("POST", "tools/execute", write)
        XCTAssertEqual(refused.status, 403)
        let wrongKey = try await call("POST", "tools/execute", write, key: "guess")
        XCTAssertEqual(wrongKey.status, 403)
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("note.txt").path))
        let allowed = try await call("POST", "tools/execute", write, key: app.sessionKey)
        XCTAssertEqual(allowed.status, 200)
        XCTAssertEqual(allowed.json["isError"] as? Bool, false)
        XCTAssertEqual(try String(contentsOf: work.appendingPathComponent("note.txt"), encoding: .utf8), "hi")
        let state = try await call("GET", "state")
        XCTAssertFalse(String(describing: state.json).contains(app.sessionKey), "the key must never be served")
        let relative = try await call("PUT", "settings", ["mediaDirectory": "relative/folder"])
        XCTAssertEqual(relative.status, 400)

        // Tools are only offered when asked for, never to the CLI agents, and without a picture engine there is no generate_image.
        XCTAssertTrue(app.requestedTools(body: ["provider": "local"]).isEmpty)
        XCTAssertTrue(app.requestedTools(body: ["provider": "agy", "tools": true]).isEmpty)
        let offered = app.requestedTools(body: ["provider": "local", "tools": true]).compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        XCTAssertTrue(offered.contains("run_command"))
        if app.defaultImageEngine() == nil { XCTAssertFalse(offered.contains("generate_image")) }

        // Folders opened to the Claude CLI must exist and end up as --add-dir.
        let opened = try await call("PUT", "settings", ["claudeCliFolders": [DesktopLauncher.nativePath(work)]])
        XCTAssertEqual(opened.status, 200)
        let missing = try await call("PUT", "settings", ["claudeCliFolders": [DesktopLauncher.nativePath(tmp.appendingPathComponent("nope"))]])
        XCTAssertEqual(missing.status, 400)
        let folders = try XCTUnwrap(app.loadSettings()["claudeCliFolders"] as? [String])
        XCTAssertEqual(DesktopClaudeCLI.buildArguments(model: "default", effort: "default", mode: "manual", sessionID: nil, folders: folders).suffix(2), ["--add-dir", folders[0]])

        // Token ledger.
        _ = try await call("POST", "usage", ["provider": "local", "prompt": 10, "completion": 5])
        _ = try await call("POST", "usage", ["provider": "mcp:abc", "prompt": 7, "completion": 3])
        let usage = try await call("GET", "usage")
        let ledger = try XCTUnwrap(usage.json["usage"] as? [String: Any])
        XCTAssertEqual((ledger["local"] as? [String: Any])?["promptTokens"] as? Int, 10)
        XCTAssertEqual(((ledger["cloudByProvider"] as? [String: Any])?["mcp"] as? [String: Any])?["completionTokens"] as? Int, 3)

        // Tool log and message-body search (including sub-conversations).
        _ = try await call("POST", "tool-log", ["toolName": "list_dir", "status": "Allowed", "summary": "3 entries"])
        let log = try await call("GET", "tool-log")
        XCTAssertEqual((log.json["records"] as? [[String: Any]])?.first?["toolName"] as? String, "list_dir")
        _ = try await call("PUT", "conversations/chat-1", ["title": "A", "messages": [["role": "user", "content": "x"],
            ["role": "assistant", "content": "y", "subMessages": [["role": "user", "content": "Needle here"]]]]])
        let found = try await call("GET", "search?q=needle")
        XCTAssertEqual(found.json["ids"] as? [String], ["chat-1"])

        // Uploads, titles, favorites and cover art.
        // The big one goes through curl: Foundation's URLSession on Windows stalls partway through uploads this size.
        let clip = tmp.appendingPathComponent("clip.webm")
        try Data(repeating: 7, count: 12 * 1024 * 1024).write(to: clip)
        func curl(_ title: String, _ extra: [String]) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = try XCTUnwrap(DesktopApp.findExecutable(["curl"], extra: ["/usr/bin"]))
            process.arguments = ["-s", "-m", "20", "-H", "X-Zigvee-Desktop: 1"] + extra
                + ["http://127.0.0.1:\(server.boundPort)/desktop-api/studio/upload?kind=video&ext=webm&title=\(title)"]
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        let uploaded = try curl("Clip", ["--data-binary", "@" + DesktopLauncher.nativePath(clip)])
        XCTAssertTrue(uploaded.contains("Clip.webm"), uploaded)
        let video = try XCTUnwrap(app.loadLibrary().first { ($0["kind"] as? String) == "video" })
        XCTAssertEqual(video["bytes"] as? Int, 12 * 1024 * 1024)
        // A request that ends before its Content-Length is refused, not stored as a shorter file.
        _ = try curl("Cut", ["-m", "2", "-H", "Content-Length: 50", "-d", "short"])
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(app.loadLibrary().count, 1)
        let badType = try await call("POST", "studio/upload?kind=video&ext=exe&title=Clip", Data([1]))
        XCTAssertEqual(badType.status, 400)
        let picture = try await call("POST", "studio/upload?kind=image&ext=png&title=Cover", Data([1, 2]))
        let pictureID = try XCTUnwrap((picture.json["item"] as? [String: Any])?["id"] as? String)
        let videoID = try XCTUnwrap(video["id"] as? String)
        let edited = try await call("PUT", "studio/library/\(videoID)", ["title": "Renamed", "favorite": true, "coverId": pictureID])
        XCTAssertEqual((edited.json["item"] as? [String: Any])?["title"] as? String, "Renamed")
        XCTAssertEqual((edited.json["item"] as? [String: Any])?["coverId"] as? String, pictureID)

        // Model files cannot escape their folder; downloads must be https.
        for name in ["..\\secret.gguf", "../secret.gguf", "C:evil.gguf", "note.txt"] {
            let result = try await call("POST", "model-manager/delete", ["kind": "llm", "name": name])
            XCTAssertEqual(result.status, 400, name)
        }
        let insecure = try await call("POST", "model-manager/download", ["kind": "llm", "url": "http://example.com/a.gguf"])
        XCTAssertEqual(insecure.status, 400)
        let openHost = try await call("POST", "model-manager/mcp-host", ["run": true, "lan": true, "apiKey": ""])
        XCTAssertEqual(openHost.status, 400, "sharing on the network needs a key")

        // Workspace and singer profiles.
        _ = try await call("PUT", "workspace", ["draft": "half a thought"])
        let workspace = try await call("GET", "workspace")
        XCTAssertEqual((workspace.json["workspace"] as? [String: Any])?["draft"] as? String, "half a thought")
        let singers = try await call("GET", "singers")
        XCTAssertEqual((singers.json["singers"] as? [[String: Any]])?.count, 2)
    }

    /// The download screen offers only files that work alone, and the tag Ollama needs for each.
    func testHuggingFaceFileList() throws {
        XCTAssertEqual(HuggingFace.quantization("Llama-3.2-3B-Instruct-Q4_K_M.gguf"), "Q4_K_M")
        XCTAssertEqual(HuggingFace.quantization("model-UD-IQ2_XXS.gguf"), "UD-IQ2_XXS")
        XCTAssertEqual(HuggingFace.quantization("model.f16.gguf"), "f16")
        XCTAssertNil(HuggingFace.quantization("model.gguf"))
        XCTAssertTrue(HuggingFace.isRepo("unsloth/Qwen3.5-4B-GGUF"))
        for bad in ["qwen", "a/b/c", "../b", "a/..", "a/b?x=1"] { XCTAssertFalse(HuggingFace.isRepo(bad), bad) }
        let tree: [[String: Any]] = [
            ["path": "README.md", "size": 10], ["path": "m-Q8_0.gguf", "size": 900], ["path": "m-Q4_K_M.gguf", "size": 500],
            ["path": "mmproj-m-f16.gguf", "size": 50], ["path": "m-F16-00001-of-00002.gguf", "size": 70], ["path": "sub dir/m-Q2_K.gguf", "size": 300]
        ]
        let files = HuggingFace.usableFiles(tree, repo: "a/b")
        XCTAssertEqual(files.map { $0["file"] as? String }, ["m-Q2_K.gguf", "m-Q4_K_M.gguf", "m-Q8_0.gguf"])
        XCTAssertNil(files[0]["ollama"])
        XCTAssertEqual(files[0]["url"] as? String, "https://huggingface.co/a/b/resolve/main/sub%20dir/m-Q2_K.gguf")
        XCTAssertEqual(files[1]["ollama"] as? String, "hf.co/a/b:Q4_K_M")
    }

    /// Local songs: the engine's request file, model checks and progress read from its log.
    func testLocalMusicRequestAndProgress() {
        var song = MusicModels.Song()
        song.caption = "calm piano"; song.lyrics = "ignored"; song.instrumental = true; song.seconds = 20
        song.keyScale = "F# Minor"; song.timeSignature = "6/8"; song.generator = "acestep-v15-turbo-Q8_0.gguf"
        var request = MusicModels.request(song)
        XCTAssertEqual(request["lyrics"] as? String, "[Instrumental]")
        XCTAssertEqual(request["keyscale"] as? String, "F# minor")
        XCTAssertEqual(request["timesignature"] as? String, "6")
        XCTAssertEqual(request["inference_steps"] as? Int, 8)
        XCTAssertNil(request["bpm"])
        XCTAssertNil(request["vocal_language"])
        song.instrumental = false; song.lyrics = " \n"; song.bpm = 90; song.generator = "acestep-v15-sft-Q8_0.gguf"
        request = MusicModels.request(song)
        XCTAssertEqual(request["lyrics"] as? String, "", "empty lyrics ask the planner to write them")
        XCTAssertEqual(request["bpm"] as? Int, 90)
        XCTAssertEqual(request["inference_steps"] as? Int, 50)

        let standard = MusicModels.parts.filter(\.standard).map(\.file)
        XCTAssertTrue(MusicModels.isReady(standard))
        for file in standard { XCTAssertFalse(MusicModels.isReady(standard.filter { $0 != file }), file) }

        XCTAssertNil(MusicModels.progress(log: "loading\n", seconds: 20))
        let half = MusicModels.progress(log: "[LM-Phase1] Step 50, 1 active, 40.0 tok/s\n[LM-Phase2] Step 50, 1 active, 50 total codes, 40.0 tok/s\n", seconds: 20)
        XCTAssertEqual(half?.detail, "10 of 20 seconds planned")
        XCTAssertEqual(MusicModels.progress(log: "[DiT] Step 4/8 t=0.500\r\n", seconds: 20)?.fraction ?? 0, 0.7, accuracy: 0.001)
    }

    /// Real models are larger than 2 GB, which used to crash the model list on Windows.
    func testModelListHandlesFilesOverTwoGigabytes() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-big-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("models"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = tmp.appendingPathComponent("models").appendingPathComponent("big.gguf")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 5_000_000_000) // reserves the space without writing it
        try handle.close()
        let app = DesktopApp(dataDirectory: tmp)
        let listed = app.modelFiles(in: file.deletingLastPathComponent(), extensions: ["gguf"])
        XCTAssertEqual(listed.first?["size"] as? Int64, 5_000_000_000)
    }
}
