// DesktopModels.swift — model manager for the desktop GUI (`zigvee --gui`).
//
// PC counterpart of ZigveeGUI/ModelDownloader.swift, the "Open GGUF" command, the local half of MediaManager.swift
// (stable-diffusion.cpp `sd-cli`) and the Mac app's "MCP Server" settings card:
//   Ollama        list / pull / delete models on the configured server, add a local .gguf with `ollama create`
//   .gguf files   download into the models folder, serve one with llama-server.exe (when installed)
//   Pictures      download image models, generate with sd-cli.exe (when installed)
//   MCP server    share the current model server over MCP from this PC
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Long-lived helpers owned by the GUI backend. Everything here is stopped when the window closes.
final class DesktopServices: @unchecked Sendable {
    let lock = NSLock()
    var transfers: [String: ModelTransfer] = [:]
    var llama: ManagedLlamaServer?
    var llamaFile = ""
    var llamaStatus = ""          // "" | "starting" | "running" | "Error: …"
    var mcpHost: BuiltInMCPServer?
    var trainer: DesktopTrainingRun?
    var children: [ObjectIdentifier: Process] = [:] // generators running now

    func locked<T>(_ work: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try work()
    }

    func shutdown() {
        let (server, host, run, running) = locked { (llama, mcpHost, trainer, Array(transfers.values)) }
        locked { Array(children.values) }.forEach { $0.terminate() }
        running.forEach { $0.cancel() }
        run?.stop()
        host?.stop()
        server?.stop()
    }
}

/// One download: a file fetched over HTTPS, or an Ollama `/api/pull` progress stream.
final class ModelTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let id = UUID().uuidString
    let name: String
    let kind: String // "llm" | "image" | "ollama"
    private let destination: URL?
    private let lock = NSLock()
    private var handle: FileHandle?
    private var session: URLSession?
    private var lineBuffer = Data()
    private var received: Int64 = 0
    private var total: Int64 = 0
    private var status = "Connecting…"
    private var failure: String?
    private var finished = false
    private var cancelled = false
    private var sawSuccess = false

    private var partURL: URL? { destination.map { $0.appendingPathExtension("part") } }

    init(name: String, kind: String, destination: URL?) {
        self.name = name
        self.kind = kind
        self.destination = destination
    }

    func start(_ request: URLRequest) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 24 * 3600
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        self.session = session
        session.dataTask(with: request).resume()
        session.finishTasksAndInvalidate()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        session?.invalidateAndCancel()
    }

    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: Any] = ["id": id, "name": name, "kind": kind, "received": received, "total": total, "status": status, "done": finished]
        if let failure { out["error"] = failure }
        return out
    }

    private func fail(_ message: String) {
        lock.lock()
        if failure == nil { failure = message }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            fail(kind == "ollama" ? "Ollama answered HTTP \(code)." : "Download failed (HTTP \(code)).")
            completionHandler(.cancel)
            return
        }
        if let partURL {
            let expected = response.expectedContentLength
            let folder = partURL.deletingLastPathComponent()
            if expected > 0, let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity,
               Int64(free) < expected + 500_000_000 {
                fail("Not enough free disk space: the file needs \(expected / 1_048_576) MB.")
                completionHandler(.cancel)
                return
            }
            _ = FileManager.default.createFile(atPath: partURL.path, contents: nil)
            guard let opened = try? FileHandle(forWritingTo: partURL) else {
                fail("Could not write to \(DesktopLauncher.nativePath(folder)).")
                completionHandler(.cancel)
                return
            }
            handle = opened
            lock.lock()
            total = max(0, expected)
            status = "Downloading"
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let handle {
            do {
                try handle.write(contentsOf: data)
                lock.lock()
                received += Int64(data.count)
                lock.unlock()
            } catch {
                fail("Could not save the file: \(error.localizedDescription)")
                dataTask.cancel()
            }
            return
        }
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer.subdata(in: lineBuffer.startIndex..<newline)
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            consumeOllama(line)
        }
    }

    private func consumeOllama(_ line: Data) {
        guard let json = DesktopHTTP.object(line) else { return }
        if let error = json["error"] as? String { fail(error); return }
        lock.lock()
        defer { lock.unlock() }
        if let text = json["status"] as? String {
            status = text
            if text == "success" { sawSuccess = true }
        }
        if let size = DesktopApp.double(json["total"] ?? 0), size > 0 {
            total = Int64(size)
            received = Int64(DesktopApp.double(json["completed"] ?? 0) ?? 0)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if !lineBuffer.isEmpty { consumeOllama(lineBuffer) }
        try? handle?.close()
        lock.lock()
        let wasCancelled = cancelled
        var problem = failure
        let bytes = received, expected = total, success = sawSuccess
        lock.unlock()
        if problem == nil, let error, !wasCancelled { problem = error.localizedDescription }
        if problem == nil, !wasCancelled {
            if let destination, let partURL {
                if expected > 0, bytes != expected {
                    problem = "The download stopped early."
                } else {
                    do {
                        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                        try FileManager.default.moveItem(at: partURL, to: destination)
                    } catch { problem = "Could not save the file: \(error.localizedDescription)" }
                }
            } else if !success {
                problem = "The model server did not finish the download."
            }
        }
        if problem != nil || wasCancelled, let partURL, handle != nil { try? FileManager.default.removeItem(at: partURL) }
        lock.lock()
        failure = wasCancelled ? "Cancelled." : problem
        status = failure == nil ? "Complete" : (wasCancelled ? "Cancelled" : "Failed")
        finished = true
        lock.unlock()
    }
}

enum ModelCatalog {
    struct Entry { let name, provider, file, size, summary, repo, remoteFile: String }

    /// Same models as the Mac downloader. Ollama can pull each one straight from its Hugging Face repository.
    static let llm: [Entry] = [
        Entry(name: "Qwen 3.5 4B (Q4_K_M)", provider: "Alibaba / Unsloth", file: "Qwen3.5-4B-Q4_K_M.gguf", size: "2.6 GB",
              summary: "Best all-around for tool calling, reasoning and Markdown memory.", repo: "unsloth/Qwen3.5-4B-GGUF", remoteFile: "Qwen3.5-4B-Q4_K_M.gguf"),
        Entry(name: "Microsoft Phi-4-mini 3.8B (Q4_K_M)", provider: "Microsoft / Unsloth", file: "Phi-4-mini-instruct-Q4_K_M.gguf", size: "2.3 GB",
              summary: "Fast, sharp coding, math, and concise instruction following.", repo: "unsloth/Phi-4-mini-instruct-GGUF", remoteFile: "Phi-4-mini-instruct-Q4_K_M.gguf"),
        Entry(name: "Google Gemma 3n E2B (Q4_K_M)", provider: "Google / Unsloth", file: "gemma-3n-E2B-it-Q4_K_M.gguf", size: "2.8 GB",
              summary: "Very fast and light edge model.", repo: "unsloth/gemma-3n-E2B-it-GGUF", remoteFile: "gemma-3n-E2B-it-Q4_K_M.gguf"),
        Entry(name: "Google Gemma 3n E4B (Q4_K_M)", provider: "Google / Unsloth", file: "gemma-3n-E4B-it-Q4_K_M.gguf", size: "4.2 GB",
              summary: "Higher-capacity Gemma 3n for richer knowledge and writing.", repo: "unsloth/gemma-3n-E4B-it-GGUF", remoteFile: "gemma-3n-E4B-it-Q4_K_M.gguf"),
        Entry(name: "Google Gemma 3 4B Instruct (Q4_K_M)", provider: "Google / Bartowski", file: "google_gemma-3-4b-it-Q4_K_M.gguf", size: "2.5 GB",
              summary: "Clean prose and a low memory footprint.", repo: "bartowski/google_gemma-3-4b-it-GGUF", remoteFile: "google_gemma-3-4b-it-Q4_K_M.gguf"),
        Entry(name: "Meta Llama 3.2 3B Instruct (Q4_K_M)", provider: "Meta / Bartowski", file: "Llama-3.2-3B-Instruct-Q4_K_M.gguf", size: "2.0 GB",
              summary: "Lightweight, snappy chat and summarization.", repo: "bartowski/Llama-3.2-3B-Instruct-GGUF", remoteFile: "Llama-3.2-3B-Instruct-Q4_K_M.gguf")
    ]
    static let image: [Entry] = [
        Entry(name: "Stable Diffusion 1.5 (Q4_0 GGUF)", provider: "Stability AI", file: "stable-diffusion-v1-5-Q4_0.gguf", size: "1.46 GB",
              summary: "Compact 4-bit model for PCs with little memory.", repo: "second-state/stable-diffusion-v1-5-GGUF", remoteFile: "stable-diffusion-v1-5-pruned-emaonly-Q4_0.gguf"),
        Entry(name: "SD-Turbo (Q8_0 GGUF, 4 steps)", provider: "Stability AI", file: "sd_turbo-f16-q8_0.gguf", size: "2.1 GB",
              summary: "Very fast 4-step pictures.", repo: "Green-Sky/SD-Turbo-GGUF", remoteFile: "sd_turbo-f16-q8_0.gguf"),
        Entry(name: "Stable Diffusion 1.5 (FP16 Safetensors)", provider: "Stability AI", file: "v1-5-pruned-emaonly-fp16.safetensors", size: "1.99 GB",
              summary: "Full FP16 checkpoint for higher detail.", repo: "Comfy-Org/stable-diffusion-v1-5-archive", remoteFile: "v1-5-pruned-emaonly-fp16.safetensors")
    ]

    static func payload(_ entries: [Entry], ollama: Bool) -> [[String: Any]] {
        entries.map { entry in
            var out: [String: Any] = ["name": entry.name, "provider": entry.provider, "file": entry.file, "size": entry.size, "summary": entry.summary,
                                      "url": "https://huggingface.co/\(entry.repo)/resolve/main/\(entry.remoteFile)"]
            if ollama { out["ollama"] = "hf.co/\(entry.repo):Q4_K_M" }
            return out
        }
    }
}

/// Finds GGUF chat models on Hugging Face. Only the search words the user typed are sent.
enum HuggingFace {
    private static func get(_ path: String, _ items: [(String, String)]) throws -> Any {
        var parts = URLComponents(string: "https://huggingface.co/api/models" + path)
        parts?.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = parts?.url else { throw StudioError(message: "That search could not be sent.") }
        let response = DesktopHTTP.send(URLRequest(url: url), timeout: 20)
        guard response.ok, let json = try? JSONSerialization.jsonObject(with: response.data) else {
            throw StudioError(message: DesktopHTTP.failureText(response, service: "Hugging Face"))
        }
        return json
    }

    static func search(_ text: String) throws -> [[String: Any]] {
        var words = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        guard !words.isEmpty else { throw StudioError(message: "Type a model name to search for.") }

        if let linkRange = words.range(of: #"^(https?://)?(www\.)?(huggingface\.co|hf\.co)/"#, options: [.regularExpression, .caseInsensitive]) {
            words = words[linkRange.upperBound...].split(separator: "/").prefix(2).joined(separator: "/")
        }

        let list = try get("", [("search", words), ("filter", "gguf"), ("sort", "downloads"), ("direction", "-1"), ("limit", "25"),
                                ("expand[]", "downloads"), ("expand[]", "likes"), ("expand[]", "gated")]) as? [[String: Any]] ?? []
        return list.compactMap { item in
            guard let id = item["id"] as? String, isRepo(id) else { return nil }
            // "gated" is false, "auto" or "manual"; gated files need a signed-in browser.
            return ["id": id, "downloads": item["downloads"] ?? 0, "likes": item["likes"] ?? 0, "gated": item["gated"] is String]
        }
    }

    static func files(repo: String) throws -> [[String: Any]] {
        guard isRepo(repo) else { throw StudioError(message: "That is not a Hugging Face model name.") }
        return usableFiles(try get("/\(repo)/tree/main", [("recursive", "true")]) as? [[String: Any]] ?? [], repo: repo)
    }

    /// Single-file GGUF models, smallest first. Split models and vision projectors cannot be used on their own.
    static func usableFiles(_ tree: [[String: Any]], repo: String) -> [[String: Any]] {
        tree.compactMap { item -> [String: Any]? in
            guard let path = item["path"] as? String, path.lowercased().hasSuffix(".gguf"),
                  let size = (item["size"] as? NSNumber)?.int64Value else { return nil }
            let file = String(path.split(separator: "/").last ?? "")
            if file.lowercased().contains("mmproj") || file.range(of: #"-\d{5}-of-\d{5}"#, options: .regularExpression) != nil { return nil }
            let escaped = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            var out: [String: Any] = ["file": file, "size": size, "url": "https://huggingface.co/\(repo)/resolve/main/\(escaped)"]
            // Ollama picks a file by its quantization tag, and only looks at the top level of a repository.
            if !path.contains("/"), let tag = quantization(file) { out["ollama"] = "hf.co/\(repo):\(tag)" }
            return out
        }.sorted { ($0["size"] as? Int64 ?? 0) < ($1["size"] as? Int64 ?? 0) }
    }

    static func quantization(_ file: String) -> String? {
        guard let range = file.range(of: #"(?<=[-._])((?:UD-)?I?Q\d[A-Z0-9_]*|BF16|F16|F32)(?=\.gguf$)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(file[range])
    }

    static func isRepo(_ id: String) -> Bool {
        id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil && !id.contains("..")
    }
}

extension DesktopApp {
    var modelsDirectory: URL { customDirectory("modelsDirectory") ?? secretsDirectory.appendingPathComponent("models") }
    var imageModelsDirectory: URL { customDirectory("imageModelsDirectory") ?? secretsDirectory.appendingPathComponent("image-models") }

    /// Settings for requests to the local model server. While Zigvee runs its own llama-server, that one is used instead
    /// of the saved URL (never written to settings.json, so the saved server is back after a restart).
    func activeSettings() -> [String: Any] {
        var settings = loadSettings()
        if let url = services.locked({ services.llamaStatus == "running" ? services.llama?.baseURL : nil }) {
            settings["baseURL"] = url.absoluteString
            settings["apiKey"] = ""
        }
        return settings
    }

    static func findExecutable(_ names: [String], extra: [String] = []) -> URL? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        #if os(Windows)
        let separator: Character = ";", slash = "\\", suffix = ".exe"
        #else
        let separator: Character = ":", slash = "/", suffix = ""
        #endif
        let home = DesktopLauncher.nativePath(fm.homeDirectoryForCurrentUser)
        let folders = (env["PATH"] ?? env["Path"] ?? "").split(separator: separator).map(String.init)
            + extra + [home + slash + ".local" + slash + "bin"]
        for folder in folders {
            for name in names where fm.isExecutableFile(atPath: folder + slash + name + suffix) {
                return URL(fileURLWithPath: folder + slash + name + suffix)
            }
        }
        return nil
    }

    func modelFiles(in directory: URL, extensions: Set<String>) -> [[String: Any]] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: [.numeric, .caseInsensitive]) == .orderedAscending }
            .map { ["file": $0.lastPathComponent, "size": Self.fileSize($0)] }
    }

    /// `URLResourceValues.fileSize` traps on Windows for files over 2 GB, so model sizes come from the file attributes.
    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Resolves a plain file name inside a model folder; anything that could leave the folder is refused.
    private func modelFile(_ name: String, in directory: URL, extensions: Set<String>) throws -> URL {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.contains(":"), !name.hasPrefix("."),
              extensions.contains((name as NSString).pathExtension.lowercased()) else {
            throw StudioError(message: "That is not a model file name.")
        }
        return directory.appendingPathComponent(name)
    }

    static let llmExtensions: Set<String> = ["gguf"]
    static let imageExtensions: Set<String> = ["gguf", "safetensors", "ckpt"]

    // MARK: - Ollama

    func ollamaRequest(_ path: String, method: String = "GET", body: [String: Any]? = nil) -> URLRequest? {
        let settings = loadSettings()
        guard var url = Self.upstreamURL(base: (settings["baseURL"] as? String) ?? "", path: "models") else { return nil }
        url.deleteLastPathComponent() // models
        url.deleteLastPathComponent() // v1
        var request = body.map { DesktopHTTP.jsonRequest(url: url.appendingPathComponent(path), body: $0) } ?? URLRequest(url: url.appendingPathComponent(path))
        request.httpMethod = method
        let key = (settings["apiKey"] as? String) ?? ""
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func ollamaModels() -> [[String: Any]]? {
        guard let request = ollamaRequest("api/tags") else { return nil }
        let response = DesktopHTTP.send(request, timeout: 4)
        guard response.ok, let list = DesktopHTTP.object(response.data)?["models"] as? [[String: Any]] else { return nil }
        return list.compactMap { model in
            guard let name = model["name"] as? String else { return nil }
            let details = model["details"] as? [String: Any]
            return ["name": name, "size": model["size"] ?? 0, "parameters": (details?["parameter_size"] as? String) ?? "",
                    "quantization": (details?["quantization_level"] as? String) ?? ""]
        }
    }

    /// `ollama create` with a one-line Modelfile, so a downloaded or freshly trained .gguf can be picked in the chat.
    private func registerWithOllama(file: URL) throws -> String {
        guard let binary = Self.findExecutable(["ollama"]) else {
            throw StudioError(message: "The ollama program was not found on this PC.")
        }
        let base = file.deletingPathExtension().lastPathComponent.lowercased()
        let name = String(base.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
        guard !name.isEmpty else { throw StudioError(message: "Rename the file first: Ollama needs letters or numbers in the name.") }
        let modelfile = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-modelfile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: modelfile) }
        try Data("FROM \"\(DesktopLauncher.nativePath(file))\"\n".utf8).write(to: modelfile)
        let process = Process()
        process.executableURL = binary
        process.arguments = ["create", name, "-f", DesktopLauncher.nativePath(modelfile)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let plain = output.replacingOccurrences(of: "\u{001B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            throw StudioError(message: "Ollama could not import \(file.lastPathComponent): \(plain.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))")
        }
        return name
    }

    // MARK: - Local picture generation (stable-diffusion.cpp)

    func sdCLIState() -> [String: Any] {
        let custom = customExecutable((loadSettings()["sdCliPath"] as? String) ?? "")
        let binary = custom ?? Self.findExecutable(["sd-cli", "sd"], extra: [DesktopLauncher.nativePath(secretsDirectory.appendingPathComponent("bin"))])
        let models = modelFiles(in: imageModelsDirectory, extensions: Self.imageExtensions).compactMap { $0["file"] as? String }
        return ["found": binary != nil, "path": binary.map(DesktopLauncher.nativePath) ?? "", "models": models, "ready": binary != nil && !models.isEmpty]
    }

    private func customExecutable(_ path: String) -> URL? {
        guard !path.isEmpty, StorageLocation.isAbsolute(path), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    func runLocalDiffusion(job: String, prompt: String, negative: String, size: (width: Int, height: Int),
                           body: [String: Any]) throws -> (data: Data, modelName: String) {
        let state = sdCLIState()
        guard let path = state["path"] as? String, !path.isEmpty else {
            throw StudioError(message: "sd-cli was not found. Install stable-diffusion.cpp and set its path in Models → Pictures.")
        }
        let installed = (state["models"] as? [String]) ?? []
        guard let file = installed.first(where: { $0 == (body["localModel"] as? String) }) ?? installed.first else {
            throw StudioError(message: "No image model is installed. Download one in Models → Pictures.")
        }
        let turbo = file.lowercased().contains("turbo")
        let steps = Int(max(1, min(60, Self.double(body["steps"] ?? (turbo ? 4 : 16)) ?? 16)))
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-sd-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: output) }
        var arguments = ["-m", DesktopLauncher.nativePath(imageModelsDirectory.appendingPathComponent(file)), "-p", prompt,
                         "-W", String(size.width), "-H", String(size.height), "--steps", String(steps),
                         "--cfg-scale", turbo ? "1.0" : "7.0", "--vae-tiling", "-o", DesktopLauncher.nativePath(output)]
        if !negative.isEmpty { arguments += ["-n", negative] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        progress(job, "Generating on this PC", 0.15, "\(file) • \(steps) steps…")
        try process.run()
        services.locked { services.children[ObjectIdentifier(process)] = process }
        defer { _ = services.locked { services.children.removeValue(forKey: ObjectIdentifier(process)) } }
        let drained = DispatchSemaphore(value: 0)
        let log = LockedValue(Data())
        DispatchQueue.global().async {
            log.value = pipe.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }
        let started = Date()
        while process.isRunning {
            do { try checkCancelled(job) } catch { process.terminate(); throw error }
            let elapsed = Int(Date().timeIntervalSince(started))
            progress(job, "Generating on this PC", min(0.9, 0.15 + Double(elapsed) / 240), "\(file) • \(steps) steps • \(elapsed)s")
            Thread.sleep(forTimeInterval: 0.5)
        }
        _ = drained.wait(timeout: .now() + 5)
        guard process.terminationStatus == 0, let data = try? Data(contentsOf: output), !data.isEmpty else {
            throw StudioError(message: "sd-cli failed (exit \(process.terminationStatus)): \(String(decoding: log.value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))")
        }
        return (data, file)
    }

    // MARK: - llama-server and the MCP host

    private func startLlamaServer(file: String, contextSize: Int) throws {
        let url = try modelFile(file, in: modelsDirectory, extensions: Self.llmExtensions)
        guard FileManager.default.fileExists(atPath: url.path) else { throw StudioError(message: "\(file) is not in the models folder.") }
        guard Self.findExecutable(["llama-server"]) != nil else {
            throw StudioError(message: "llama-server was not found on PATH. Install llama.cpp, or add the file to Ollama instead.")
        }
        let services = self.services
        let busy = services.locked { services.llamaStatus == "starting" }
        if busy { throw StudioError(message: "llama-server is already starting.") }
        services.locked { services.llama }?.stop()
        let server = try ManagedLlamaServer(modelPath: url, ctxSize: max(512, min(131_072, contextSize)))
        services.locked { services.llama = server; services.llamaFile = file; services.llamaStatus = "starting" }
        Task.detached {
            var status = "running"
            do { try await server.start(timeout: 180) } catch { status = "Error: \(error.localizedDescription)" }
            services.locked { if services.llama === server { services.llamaStatus = status } }
        }
    }

    private func startMCPHost(body: [String: Any]) throws {
        let lan = (body["lan"] as? Bool) ?? false
        let key = ((body["apiKey"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if lan, key.count < 8 {
            throw StudioError(message: "Set an API key of at least 8 characters before sharing on the network.")
        }
        let port = UInt16(max(1024, min(65_535, Self.double(body["port"] ?? 8090) ?? 8090)))
        guard let base = (activeSettings()["baseURL"] as? String).flatMap({ URL(string: $0) }) else {
            throw StudioError(message: "Set the local model server URL first.")
        }
        services.locked { services.mcpHost }?.stop()
        let host = BuiltInMCPServer(
            config: BuiltInMCPServerConfig(host: lan ? "0.0.0.0" : "127.0.0.1", port: port, apiKey: key, upstreamBaseURL: base,
                                           imageModelsDir: imageModelsDirectory),
            memoryStore: memoryStore, engineProvider: { nil })
        try host.start()
        services.locked { services.mcpHost = host }
    }

    // MARK: - Routes

    func modelManagerState() -> [String: Any] {
        let ollama = ollamaModels()
        let live = services.locked { () -> [String: Any] in
            var host: [String: Any] = ["running": services.mcpHost?.isRunning ?? false]
            if let server = services.mcpHost {
                host["port"] = Int(server.boundPort)
                host["lan"] = server.config.host == "0.0.0.0"
                host["hasKey"] = !server.config.apiKey.isEmpty
            }
            return ["llama": ["file": services.llamaFile, "status": services.llamaStatus, "url": services.llama?.baseURL.absoluteString ?? ""],
                    "mcpHost": host]
        }
        var out: [String: Any] = [
            "ollama": ["reachable": ollama != nil, "models": ollama ?? [], "cli": Self.findExecutable(["ollama"]) != nil],
            "catalog": ModelCatalog.payload(ModelCatalog.llm, ollama: true),
            "imageCatalog": ModelCatalog.payload(ModelCatalog.image, ollama: false),
            "files": modelFiles(in: modelsDirectory, extensions: Self.llmExtensions),
            "imageFiles": modelFiles(in: imageModelsDirectory, extensions: Self.imageExtensions),
            "modelsDirectory": DesktopLauncher.nativePath(modelsDirectory),
            "imageModelsDirectory": DesktopLauncher.nativePath(imageModelsDirectory),
            "llamaServerFound": Self.findExecutable(["llama-server"]) != nil,
            "sdCli": sdCLIState(),
            "music": musicState(),
            "transfers": transferList()
        ]
        out.merge(live) { _, new in new }
        return out
    }

    private func transferList() -> [[String: Any]] {
        services.locked { Array(services.transfers.values) }.map { $0.snapshot() }.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
    }

    private func beginTransfer(_ transfer: ModelTransfer, _ request: URLRequest) throws {
        try services.locked {
            if services.transfers.values.contains(where: { $0.name == transfer.name && $0.kind == transfer.kind && !$0.isFinished }) {
                throw StudioError(message: "\(transfer.name) is already downloading.")
            }
            services.transfers = services.transfers.filter { $0.value.name != transfer.name }
            services.transfers[transfer.id] = transfer
        }
        transfer.start(request)
    }

    func handleModelManager(method: String, segments: [String], query: [String: String] = [:], body: [String: Any]?, reply: (Int, String, [String: Any]) -> Void) -> Bool {
        guard segments.first == "model-manager" else { return false }
        let text = { (key: String) in ((body?[key] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        do {
            switch (method, segments.count > 1 ? segments[1] : "") {
            case ("GET", ""):
                reply(200, "OK", modelManagerState())
            case ("GET", "transfers"):
                let llama = services.locked { ["file": services.llamaFile, "status": services.llamaStatus] }
                reply(200, "OK", ["transfers": transferList(), "llama": llama])

            case ("GET", "search"):
                reply(200, "OK", ["results": try HuggingFace.search(query["q"] ?? "")])
            case ("GET", "repo"):
                reply(200, "OK", ["files": try HuggingFace.files(repo: query["id"] ?? ""), "memory": ProcessInfo.processInfo.physicalMemory])

            case ("POST", "pull"):
                let name = text("name")
                guard name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:/-]{0,199}$"#, options: .regularExpression) != nil,
                      let request = ollamaRequest("api/pull", method: "POST", body: ["model": name, "stream": true]) else {
                    throw StudioError(message: "Enter an Ollama model name such as qwen2.5:7b or hf.co/<user>/<repo>:Q4_K_M.")
                }
                try beginTransfer(ModelTransfer(name: name, kind: "ollama", destination: nil), request)
                reply(200, "OK", ["transfers": transferList()])

            case ("POST", "download"):
                let image = text("kind") == "image", music = text("kind") == "music"
                guard let url = URL(string: text("url")), url.scheme?.lowercased() == "https", url.host != nil else {
                    throw StudioError(message: "Enter a direct https:// link to a model file.")
                }
                let folder = image ? imageModelsDirectory : music ? musicModelsDirectory : modelsDirectory
                let name = text("file").isEmpty ? (url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent) : text("file")
                let destination = try modelFile(name, in: folder, extensions: image ? Self.imageExtensions : Self.llmExtensions)
                guard !FileManager.default.fileExists(atPath: destination.path) else { throw StudioError(message: "\(name) is already installed.") }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try beginTransfer(ModelTransfer(name: name, kind: image ? "image" : music ? "music" : "llm", destination: destination), URLRequest(url: url))
                reply(200, "OK", ["transfers": transferList()])

            case ("POST", "cancel"):
                services.locked { services.transfers[text("id")] }?.cancel()
                reply(200, "OK", ["transfers": transferList()])
            case ("POST", "clear"):
                services.locked { services.transfers = services.transfers.filter { !$0.value.isFinished } }
                reply(200, "OK", ["transfers": transferList()])

            case ("POST", "delete"):
                switch text("kind") {
                case "ollama":
                    guard let request = ollamaRequest("api/delete", method: "DELETE", body: ["model": text("name")]) else { throw StudioError(message: "Invalid server URL.") }
                    let response = DesktopHTTP.send(request, timeout: 30)
                    guard response.ok else { throw StudioError(message: DesktopHTTP.failureText(response, service: "Ollama")) }
                case "image":
                    try FileManager.default.removeItem(at: modelFile(text("name"), in: imageModelsDirectory, extensions: Self.imageExtensions))
                case "music":
                    try FileManager.default.removeItem(at: modelFile(text("name"), in: musicModelsDirectory, extensions: Self.llmExtensions))
                default:
                    if services.locked({ services.llamaFile == text("name") && ["running", "starting"].contains(services.llamaStatus) }) {
                        throw StudioError(message: "Stop llama-server before deleting the model it is using.")
                    }
                    try FileManager.default.removeItem(at: modelFile(text("name"), in: modelsDirectory, extensions: Self.llmExtensions))
                }
                reply(200, "OK", modelManagerState())

            case ("POST", "register"):
                let file = try modelFile(text("name"), in: modelsDirectory, extensions: Self.llmExtensions)
                let name = try registerWithOllama(file: file)
                reply(200, "OK", ["model": name + ":latest"])

            case ("POST", "serve"):
                try startLlamaServer(file: text("name"), contextSize: Int(Self.double(body?["contextSize"] ?? 4096) ?? 4096))
                reply(200, "OK", modelManagerState())
            case ("POST", "stop-serving"):
                let server = services.locked { () -> ManagedLlamaServer? in
                    defer { services.llama = nil; services.llamaStatus = ""; services.llamaFile = "" }
                    return services.llama
                }
                server?.stop()
                reply(200, "OK", modelManagerState())

            case ("POST", "mcp-host"):
                if (body?["run"] as? Bool) == true {
                    try startMCPHost(body: body ?? [:])
                } else {
                    services.locked { services.mcpHost }?.stop()
                    services.locked { services.mcpHost = nil }
                }
                reply(200, "OK", modelManagerState())
            default:
                return false
            }
        } catch {
            reply(400, "Bad Request", ["error": error.localizedDescription])
        }
        return true
    }
}
