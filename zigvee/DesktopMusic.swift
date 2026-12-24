// DesktopMusic.swift — songs made on this PC for Music Studio (`zigvee --gui`).
//
// The Mac app runs ACE-Step 1.5 through MLX (Apple only). Here the same model family runs through acestep.cpp (MIT),
// a GGML program built by windows\build-music-engine.ps1 and shipped in the `music-engine` folder beside zigvee.exe:
//   ace-lm      plans the song: missing lyrics, tempo and key, then the audio codes
//   ace-synth   turns the codes into 48 kHz stereo audio
// It uses the graphics card through Vulkan when there is one, otherwise the processor.
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum MusicModels {
    /// One file of each role is needed. `standard` marks the set the one-click download fetches.
    struct Part { let role, file, name, size, summary: String; let standard: Bool }

    static let repo = "Serveurperso/ACE-Step-1.5-GGUF"
    static let parts: [Part] = [
        Part(role: "planner", file: "acestep-5Hz-lm-1.7B-Q8_0.gguf", name: "Song planner, medium (1.7B)", size: "2.0 GB", summary: "Writes the song structure and any missing lyrics.", standard: true),
        Part(role: "generator", file: "acestep-v15-turbo-Q8_0.gguf", name: "Music generator, turbo", size: "2.6 GB", summary: "Fast: 8 steps per song.", standard: true),
        Part(role: "text", file: "Qwen3-Embedding-0.6B-Q8_0.gguf", name: "Text reader", size: "0.8 GB", summary: "Understands the style description.", standard: true),
        Part(role: "decoder", file: "vae-BF16.gguf", name: "Audio decoder", size: "0.3 GB", summary: "Produces the final sound.", standard: true),
        Part(role: "planner", file: "acestep-5Hz-lm-0.6B-Q8_0.gguf", name: "Song planner, small (0.6B)", size: "0.7 GB", summary: "Quicker, simpler songs.", standard: false),
        Part(role: "planner", file: "acestep-5Hz-lm-4B-Q8_0.gguf", name: "Song planner, large (4B)", size: "4.5 GB", summary: "Best quality; wants 8 GB or more of graphics memory.", standard: false),
        Part(role: "generator", file: "acestep-v15-sft-Q8_0.gguf", name: "Music generator, high quality", size: "2.6 GB", summary: "50 steps per song, so several times slower.", standard: false)
    ]

    static func url(_ file: String) -> String { "https://huggingface.co/\(repo)/resolve/main/\(file)" }

    static func installed(_ role: String, in files: [String]) -> [Part] { parts.filter { $0.role == role && files.contains($0.file) } }

    static func isReady(_ files: [String]) -> Bool {
        ["planner", "generator", "text", "decoder"].allSatisfy { !installed($0, in: files).isEmpty }
    }

    struct Song {
        var caption = "", lyrics = "", instrumental = false, seconds = 30, bpm = 0
        var keyScale = "", timeSignature = "4/4", language = "en"
        var planner = "", generator = ""
    }

    /// The engine's request file. An empty value means "let the planner decide".
    static func request(_ song: Song) -> [String: Any] {
        let turbo = song.generator.contains("turbo")
        let lyrics = song.lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [String: Any] = [
            "caption": song.caption,
            "lyrics": song.instrumental ? "[Instrumental]" : lyrics,
            "duration": song.seconds,
            "timesignature": String(song.timeSignature.prefix(while: { $0 != "/" })),
            "lm_model": song.planner, "synth_model": song.generator,
            "inference_steps": turbo ? 8 : 50, "guidance_scale": 1.0, "shift": turbo ? 3.0 : 1.0,
            "output_format": "wav16"
        ]
        if song.bpm > 0 { out["bpm"] = song.bpm }
        if !song.keyScale.isEmpty { // "A Minor" -> "A minor"
            let words = song.keyScale.split(separator: " ")
            out["keyscale"] = words.count == 2 ? "\(words[0]) \(words[1].lowercased())" : song.keyScale
        }
        if !song.instrumental { out["vocal_language"] = song.language }
        return out
    }

    /// Reads the engine's log and says how far along it is. Later lines win.
    static func progress(log: String, seconds: Int) -> (stage: String, fraction: Double, detail: String)? {
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            func numbers(_ pattern: String) -> [Double]? {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
                let text = String(line)
                guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
                return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).flatMap { Double(text[$0]) } }
            }
            if line.hasPrefix("[VAE") { return ("Making the audio", 0.85, "Decoding 48 kHz stereo…") }
            if let n = numbers(#"^\[DiT\] Step (\d+)/(\d+)"#), n.count == 2, n[1] > 0 {
                return ("Making the audio", 0.55 + 0.3 * n[0] / n[1], "Step \(Int(n[0])) of \(Int(n[1]))")
            }
            if let n = numbers(#"^\[LM-Phase2\] Step \d+, \d+ active, (\d+) total codes"#), let codes = n.first {
                let done = min(1, codes / Double(max(1, seconds * 5))) // the planner writes 5 codes per second of music
                return ("Composing", 0.15 + 0.35 * done, "\(Int(codes / 5)) of \(seconds) seconds planned")
            }
            if line.hasPrefix("[LM-Phase1] Step") { return ("Composing", 0.12, "Planning the song and lyrics…") }
        }
        return nil
    }
}

extension DesktopApp {
    var musicModelsDirectory: URL { customDirectory("musicModelsDirectory") ?? secretsDirectory.appendingPathComponent("music-models") }

    /// `music-engine` next to the program, or in a parent folder when running from .build.
    static func musicEngineDirectory() -> URL? {
        let fm = FileManager.default
        #if os(Windows)
        let program = "ace-synth.exe"
        #else
        let program = "ace-synth"
        #endif
        guard var folder = Bundle.main.executableURL?.standardizedFileURL.deletingLastPathComponent() else { return nil }
        for _ in 0..<4 {
            let candidate = folder.appendingPathComponent("music-engine")
            if fm.fileExists(atPath: candidate.appendingPathComponent(program).path) { return candidate }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    func musicState() -> [String: Any] {
        let files = modelFiles(in: musicModelsDirectory, extensions: Self.llmExtensions)
        let names = files.compactMap { $0["file"] as? String }
        let engine = Self.musicEngineDirectory() != nil
        func options(_ role: String) -> [[String: Any]] { MusicModels.installed(role, in: names).map { ["file": $0.file, "name": $0.name] } }
        return ["engine": engine, "ready": engine && MusicModels.isReady(names), "files": files,
                "directory": DesktopLauncher.nativePath(musicModelsDirectory),
                "planners": options("planner"), "generators": options("generator"),
                "parts": MusicModels.parts.map { ["role": $0.role, "file": $0.file, "name": $0.name, "size": $0.size, "summary": $0.summary,
                                                  "standard": $0.standard, "url": MusicModels.url($0.file)] }]
    }

    func runLocalMusic(job: String, song: MusicModels.Song) throws -> (data: Data, lyrics: String) {
        guard let engine = Self.musicEngineDirectory() else {
            throw StudioError(message: "The music engine is missing from this copy of Zigvee. Install Zigvee again.")
        }
        let names = modelFiles(in: musicModelsDirectory, extensions: Self.llmExtensions).compactMap { $0["file"] as? String }
        guard MusicModels.isReady(names) else { throw StudioError(message: "Download the music model first: Get models → Music.") }
        var song = song
        func pick(_ role: String, _ wanted: String) -> String {
            let have = MusicModels.installed(role, in: names)
            return (have.first { $0.file == wanted } ?? have[0]).file
        }
        song.planner = pick("planner", song.planner)
        song.generator = pick("generator", song.generator)

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-music-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        try JSONSerialization.data(withJSONObject: MusicModels.request(song)).write(to: work.appendingPathComponent("request.json"))

        progress(job, "Preparing", 0.05, "Freeing graphics memory…")
        unloadOllamaModels()
        let models = DesktopLauncher.nativePath(musicModelsDirectory)
        // The planner writes request0.json (with codes); the generator turns that into request00.wav.
        try runMusicEngine(job: job, engine: engine, program: "ace-lm", arguments: ["--models", models, "--request", "request.json"], work: work, seconds: song.seconds)
        let planned = work.appendingPathComponent("request0.json")
        guard let plan = (try? Data(contentsOf: planned)).flatMap(DesktopHTTP.object) else {
            throw StudioError(message: "The song planner did not finish. Try a shorter song.")
        }
        try runMusicEngine(job: job, engine: engine, program: "ace-synth", arguments: ["--models", models, "--request", "request0.json"], work: work, seconds: song.seconds)
        guard let audio = try? Data(contentsOf: work.appendingPathComponent("request00.wav")), audio.count > 1000 else {
            throw StudioError(message: "The music engine did not produce any audio.")
        }
        return (audio, song.instrumental ? "" : (plan["lyrics"] as? String) ?? song.lyrics)
    }

    private func runMusicEngine(job: String, engine: URL, program: String, arguments: [String], work: URL, seconds: Int) throws {
        let logURL = work.appendingPathComponent(program + ".log")
        _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        let process = Process()
        #if os(Windows)
        process.executableURL = engine.appendingPathComponent(program + ".exe")
        #else
        process.executableURL = engine.appendingPathComponent(program)
        #endif
        process.arguments = arguments
        process.currentDirectoryURL = work
        process.standardOutput = log
        process.standardError = log
        process.standardInput = FileHandle.nullDevice
        progress(job, program == "ace-lm" ? "Composing" : "Making the audio", program == "ace-lm" ? 0.08 : 0.5, "Loading the model…")
        try process.run()
        services.locked { services.children[ObjectIdentifier(process)] = process }
        defer { _ = services.locked { services.children.removeValue(forKey: ObjectIdentifier(process)) } }
        func readLog() -> String { String(decoding: (try? Data(contentsOf: logURL)) ?? Data(), as: UTF8.self) }
        while process.isRunning {
            do { try checkCancelled(job) } catch {
                process.terminate()
                process.waitUntilExit() // the work folder can only be removed once the engine has let go of it
                throw error
            }
            if let now = MusicModels.progress(log: readLog(), seconds: seconds) { progress(job, now.stage, now.fraction, now.detail) }
            Thread.sleep(forTimeInterval: 0.5)
        }
        guard process.terminationStatus == 0 else {
            let text = readLog()
            if text.range(of: "out of (device )?memory|OutOfDeviceMemory|failed to allocate", options: [.regularExpression, .caseInsensitive]) != nil {
                throw StudioError(message: "The graphics card ran out of memory. Make the song shorter, use a smaller song planner, or close other programs that use the graphics card.")
            }
            throw StudioError(message: "The music engine stopped (exit \(process.terminationStatus)): \(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))")
        }
    }

    /// Chat models stay on the graphics card for minutes after a reply and leave no room for the music model.
    /// Only done for a server on this PC; Ollama loads the model again at the next message.
    private func unloadOllamaModels() {
        guard let list = ollamaRequest("api/ps"), let host = list.url?.host, ["127.0.0.1", "localhost", "::1"].contains(host),
              let running = DesktopHTTP.object(DesktopHTTP.send(list, timeout: 4).data)?["models"] as? [[String: Any]] else { return }
        for name in running.compactMap({ $0["name"] as? String }) {
            if let request = ollamaRequest("api/generate", method: "POST", body: ["model": name, "keep_alive": 0]) { _ = DesktopHTTP.send(request, timeout: 15) }
        }
    }
}
