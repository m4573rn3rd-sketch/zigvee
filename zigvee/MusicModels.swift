import Foundation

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
                return ("Composing", 0.15 + 0.35 * done, "\(min(seconds, Int(codes / 5))) of \(seconds) seconds planned")
            }
            if line.hasPrefix("[LM-Phase1] Step") { return ("Composing", 0.12, "Planning the song and lyrics…") }
        }
        return nil
    }
}
