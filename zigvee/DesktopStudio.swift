// DesktopStudio.swift — Music Studio, Picture Studio and Video Studio for the desktop GUI (`zigvee --gui`).
//
// The macOS app's local engines (Metal / MLX: on-device song, diffusion and storyboard models) are Apple-only.
// On Windows / Linux the studios use the same cloud and remote engines the Mac app offers:
//   Music    ACE-Step on this PC (DesktopMusic.swift) | Google Lyria (Gemini API) | External MCP music server  (/v1/audio/generations)
//   Picture  Google Nano Banana (Gemini API)     | External MCP server        (/v1/images/generations, tools/call generate_image)
//   Video    Google Veo (Gemini API), OpenAI Sora | External MCP video server (/v1/video/generations)
// Requests mirror ZigveeGUI/MusicEngines.swift, MediaManager.swift and VideoStudio.swift.
//
// Generation runs as a background job the UI polls; results land in <data dir>/media/<kind>/ with a library.json index.
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct StudioError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    static let cancelled = StudioError(message: "Cancelled.")
}

enum StudioCatalog {
    struct Model {
        let id: String
        let name: String
        let subtitle: String
        let requires: String // "gemini" | "openai" | "mcp"
        var minSeconds: Double = 0
        var maxSeconds: Double = 0
        var durations: [Double] = []
    }

    static let kinds = ["music", "image", "video"]

    static let music: [Model] = [
        Model(id: "local-music", name: "Zigvee Local Music (this PC)", subtitle: "Full songs with vocals, made on this PC • private, offline • up to 4 min", requires: "music", minSeconds: 10, maxSeconds: 240),
        Model(id: "lyria-4", name: "Google Lyria 4 (Gemini Cloud)", subtitle: "Flagship cloud studio songs via Gemini API • up to 5 min", requires: "gemini", minSeconds: 15, maxSeconds: 300),
        Model(id: "lyria-3.5", name: "Google Lyria 3.5 (Gemini Cloud)", subtitle: "Full-length cloud songs via Gemini API • up to 3 min", requires: "gemini", minSeconds: 15, maxSeconds: 180),
        Model(id: "lyria-3-pro-preview", name: "Google Lyria 3 Pro (Gemini Cloud)", subtitle: "Pro cloud song generation via Gemini API • up to 3 min", requires: "gemini", minSeconds: 15, maxSeconds: 180),
        Model(id: "lyria-3-clip-preview", name: "Google Lyria 3 Clip (Gemini Cloud)", subtitle: "Fast 30s cloud music clips via Gemini API", requires: "gemini", minSeconds: 10, maxSeconds: 30),
        Model(id: "mcp-music-server", name: "External MCP Music Server", subtitle: "Offload music synthesis to a configured remote MCP server", requires: "mcp", minSeconds: 10, maxSeconds: 300)
    ]

    static let image: [Model] = [
        Model(id: "gemini-nano-banana-3", name: "Nano Banana 3 (Cloud)", subtitle: "Google image generation via Gemini API", requires: "gemini"),
        Model(id: "gemini-3.1-flash-image", name: "Nano Banana 2 (Cloud)", subtitle: "Fast Google image generation via Gemini API", requires: "gemini"),
        Model(id: "gemini-3-pro-image", name: "Nano Banana Pro (Cloud)", subtitle: "Highest-quality Google image generation via Gemini API", requires: "gemini"),
        Model(id: "local-sd", name: "Local Stable Diffusion (sd-cli)", subtitle: "Runs on this PC through stable-diffusion.cpp • offline, needs an image model", requires: "sdcli"),
        Model(id: "mcp-server", name: "MCP Server (Remote)", subtitle: "Generate on a configured remote MCP server", requires: "mcp")
    ]

    /// Rendered by the desktop window itself (canvas + MediaRecorder) and saved through `studio/upload`.
    static let storyboardID = "local-storyboard"

    static let video: [Model] = [
        Model(id: storyboardID, name: "Zigvee Storyboard (this PC)", subtitle: "Animates Picture Studio frames with camera moves, a title and a Music Studio soundtrack • 2–60s", requires: "none", minSeconds: 2, maxSeconds: 60, durations: [4, 6, 8, 12, 20, 30, 60]),
        Model(id: "veo-3.1-generate-preview", name: "Google Veo 3.1 Preview (Gemini Cloud)", subtitle: "Flagship Google Veo 3.1 video + audio via Gemini API • 4–8s", requires: "gemini", minSeconds: 4, maxSeconds: 8, durations: [4, 6, 8]),
        Model(id: "veo-3.0-generate-001", name: "Google Veo 3.0 (Gemini Cloud)", subtitle: "Google Veo 3.0 cinematic text/image-to-video via Gemini API • 4–8s", requires: "gemini", minSeconds: 4, maxSeconds: 8, durations: [4, 6, 8]),
        Model(id: "veo-2.0-generate-001", name: "Google Veo 2.0 (Gemini Cloud)", subtitle: "Google Veo 2.0 text/image-to-video via Gemini API • 5–8s", requires: "gemini", minSeconds: 5, maxSeconds: 8, durations: [5, 6, 8]),
        Model(id: "sora-2", name: "OpenAI Sora 2 (OpenAI Cloud)", subtitle: "OpenAI Sora 2 video generation via OpenAI API • 4–12s", requires: "openai", minSeconds: 4, maxSeconds: 12, durations: [4, 8, 12]),
        Model(id: "sora-2-pro", name: "OpenAI Sora 2 Pro (OpenAI Cloud)", subtitle: "OpenAI Sora 2 Pro high-resolution video via OpenAI API • 4–12s", requires: "openai", minSeconds: 4, maxSeconds: 12, durations: [4, 8, 12]),
        Model(id: "mcp-video-server", name: "External MCP Video Server", subtitle: "Offload video rendering to a configured remote MCP server", requires: "mcp", minSeconds: 4, maxSeconds: 60, durations: [4, 8, 15, 30])
    ]

    static func models(kind: String) -> [Model] {
        switch kind {
        case "music": return music
        case "image": return image
        case "video": return video
        default: return []
        }
    }

    static let musicPresets: [[String: Any]] = [
        ["id": "zigvee", "name": "Zigvee Electro-Pop", "bpm": 120, "keyScale": "A Minor",
         "caption": "Polished futuristic electro-pop anthem, confident lead vocals, catchy pop hooks, driving synth bass, punchy four-on-the-floor beat, bright arpeggiated synthesizers, soaring anthemic chorus, modern high-quality production, heroic triumphant tech energy",
         "lyrics": "[verse]\nThree a.m. and the servers are humming\nRed light blinking but I'm already coming\nRacks in the cold aisle breathing in the dark\nI'm the ghost in the wire, I'm the spark\n\n[chorus]\nZigvee, Zigvee\nKeeping all the lights on, doing what I can\nUptime in my veins, automation in my hands\nI'm the one who holds the line, I'm Zigvee"],
        ["id": "synthwave", "name": "Neon Synthwave", "bpm": 108, "keyScale": "D Minor", "lyrics": "",
         "caption": "Retro-futuristic 80s synthwave, warm analog pads, punchy gated reverb drums, driving arpeggiated bassline, glowing nocturnal highway mood, crisp studio master"],
        ["id": "cinematic", "name": "Epic Orchestra", "bpm": 96, "keyScale": "C Major", "lyrics": "",
         "caption": "Sweeping cinematic orchestral score, lush soaring strings, bold brass fanfare, deep taiko percussion, uplifting heroic movie soundtrack, wide concert hall mix"],
        ["id": "lofi", "name": "Chill Lo-Fi Beats", "bpm": 82, "keyScale": "F Major", "lyrics": "",
         "caption": "Warm lo-fi hip-hop instrumental, dusty Rhodes electric piano chords, mellow jazz guitar, gentle vinyl crackle, relaxed boom-bap groove, cozy late-night coding vibe"]
    ]

    static let keyScales = ["", "C Major", "A Minor", "G Major", "E Minor", "D Major", "B Minor",
                            "F Major", "D Minor", "A Major", "F# Minor", "E Major", "C# Minor", "Bb Major", "G Minor"]
    static let timeSignatures = ["4/4", "3/4", "2/4", "6/8"]
    static let vocalGenders = ["", "male", "female", "duet", "choir"]
    static let vocalLanguages = ["en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "hi", "unknown"]
    static let imageAspects: [String: (width: Int, height: Int)] = [
        "1:1": (512, 512), "16:9": (640, 384), "9:16": (384, 640), "4:3": (576, 448), "3:2": (576, 384)
    ]
    static let videoAspects = ["16:9", "9:16", "1:1"]
    static let videoResolutions = ["720p", "1080p"]

    static func videoPixelSize(aspect: String, resolution: String) -> (width: Int, height: Int) {
        let full = resolution == "1080p"
        switch aspect {
        case "9:16": return full ? (1080, 1920) : (720, 1280)
        case "1:1": return full ? (1080, 1080) : (720, 720)
        default: return full ? (1920, 1080) : (1280, 720)
        }
    }

    static func payload() -> [String: Any] {
        func list(_ models: [Model]) -> [[String: Any]] {
            models.map { ["id": $0.id, "name": $0.name, "subtitle": $0.subtitle, "requires": $0.requires,
                          "minSeconds": $0.minSeconds, "maxSeconds": $0.maxSeconds, "durations": $0.durations] }
        }
        return [
            "music": list(music), "image": list(image), "video": list(video),
            "musicPresets": musicPresets, "keyScales": keyScales, "timeSignatures": timeSignatures,
            "vocalGenders": vocalGenders, "vocalLanguages": vocalLanguages,
            "imageAspects": ["1:1", "16:9", "9:16", "4:3", "3:2"], "videoAspects": videoAspects, "videoResolutions": videoResolutions
        ]
    }

    /// Folds the vocal choice into the style caption (port of AceStepPromptBuilder.buildEffectiveCaption).
    static func effectiveCaption(caption: String, instrumental: Bool, vocalGender: String) -> String {
        var result = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        func replace(_ pattern: String, _ template: String) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
            result = regex.stringByReplacingMatches(in: result, options: [], range: NSRange(result.startIndex..<result.endIndex, in: result), withTemplate: template)
        }
        func has(_ text: String) -> Bool { result.range(of: text, options: .caseInsensitive) != nil }
        if instrumental {
            replace(#"\b(confident\s+)?(solo\s+)?(male|female|duet|choir)\s+(lead\s+)?(vocals?|vocalist|voice|singer)\b,?\s*"#, "")
            replace(#"\s*,\s*,+"#, ", ")
            return result.trimmingCharacters(in: CharacterSet(charactersIn: ", "))
        }
        switch vocalGender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "female":
            replace(#"\b(male|man|boy|baritone|tenor)\s+(lead\s+)?(vocals?|vocalist|voice|singer)\b"#, "female $2$3")
            replace(#"\bmale\b"#, "female")
            if !has("female vocalist") { result = "female vocalist, solo female lead vocals, clear female singing voice, \(result)" }
        case "male":
            replace(#"\b(female|woman|girl|soprano|alto)\s+(lead\s+)?(vocals?|vocalist|voice|singer)\b"#, "male $2$3")
            replace(#"\bfemale\b"#, "male")
            if !has("male vocalist") { result = "male vocalist, solo male lead vocals, clear male singing voice, \(result)" }
        case "duet":
            replace(#"\b(solo\s+)?(male|female)\s+(lead\s+)?(vocals?|vocalist)\b"#, "male and female duet $3$4")
            if !has("duet") { result = "male and female vocal duet, \(result)" }
        case "choir":
            replace(#"\b(solo\s+)?(male|female)\s+(lead\s+)?(vocals?|vocalist)\b"#, "choir $3$4")
            if !has("choir") { result = "harmonized choir vocals, \(result)" }
        default:
            break
        }
        return result
    }

    /// The text prompt sent to Google Lyria for one song request.
    static func lyriaPrompt(caption: String, lyrics: String, instrumental: Bool, seconds: Int, bpm: Int,
                            keyScale: String, timeSignature: String, vocalGender: String, vocalLanguage: String) -> String {
        let style = caption.trimmingCharacters(in: CharacterSet(charactersIn: " .,\n"))
        var parts = ["Generate a \(seconds)-second song.", "Style & mood: \(style)."]
        if bpm > 0 { parts.append("Tempo: \(bpm) BPM.") }
        if !keyScale.isEmpty { parts.append("Musical key: \(keyScale).") }
        if !timeSignature.isEmpty { parts.append("Time signature: \(timeSignature).") }
        if instrumental {
            parts.append("Strictly instrumental — no vocals.")
        } else {
            if !vocalGender.isEmpty { parts.append("Vocals: \(vocalGender) vocalist (\(vocalLanguage)).") }
            let clean = lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { parts.append("Lyrics:\n\(clean)") }
        }
        return parts.joined(separator: "\n")
    }

    static func sanitizeFileName(_ raw: String, fallback: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\u{2019}", with: "")
        let allowed = cleaned.unicodeScalars.map { scalar -> Character in
            (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_") ? Character(scalar) : " "
        }
        let words = String(allowed).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        let name = String(words.prefix(60)).trimmingCharacters(in: .whitespaces)
        let reserved: Set<String> = ["CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"]
        if name.isEmpty { return fallback }
        return reserved.contains(name.uppercased()) ? "\(name)-1" : name
    }

    static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "aac": return "audio/aac"
        case "opus": return "audio/opus"
        case "mov": return "video/quicktime"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "m4a": return "audio/mp4"
        case "ogg": return "audio/ogg"
        case "flac": return "audio/flac"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "gif": return "image/gif"
        default: return "application/octet-stream"
        }
    }

    /// Picks a file extension for returned audio. Raw PCM (`audio/L16`) is wrapped in a WAV header so it plays anywhere.
    static func audioFile(data: Data, mimeType: String) -> (data: Data, ext: String) {
        let mime = mimeType.lowercased()
        if mime.contains("l16") || mime.contains("pcm") {
            func number(_ key: String, _ fallback: Int) -> Int {
                guard let range = mime.range(of: "\(key)=") else { return fallback }
                return Int(mime[range.upperBound...].prefix(while: { $0.isNumber })) ?? fallback
            }
            return (wavFile(pcm16: data, sampleRate: number("rate", 48_000), channels: number("channels", 2)), "wav")
        }
        if mime.contains("wav") { return (data, "wav") }
        if mime.contains("mp4") || mime.contains("m4a") || mime.contains("aac") { return (data, "m4a") }
        if mime.contains("ogg") || mime.contains("opus") { return (data, "ogg") }
        if mime.contains("flac") { return (data, "flac") }
        return (data, "unknown")
    }

    static func wavFile(pcm16: Data, sampleRate: Int, channels: Int) -> Data {
        func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) } }
        func le16(_ value: Int) -> [UInt8] { (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) } }
        var out = Data("RIFF".utf8)
        out.append(contentsOf: le32(36 + pcm16.count))
        out.append(Data("WAVEfmt ".utf8))
        out.append(contentsOf: le32(16) + le16(1) + le16(channels) + le32(sampleRate) + le32(sampleRate * channels * 2) + le16(channels * 2) + le16(16))
        out.append(Data("data".utf8))
        out.append(contentsOf: le32(pcm16.count))
        out.append(pcm16)
        return out
    }
}

extension DesktopApp {
    // MARK: - Media library (files + library.json index)

    var mediaDirectory: URL { customDirectory("mediaDirectory") ?? dataDirectory.appendingPathComponent("media") }
    var libraryURL: URL { mediaDirectory.appendingPathComponent("library.json") }

    func mediaFolder(kind: String) -> URL { mediaDirectory.appendingPathComponent(kind) }

    func loadLibrary() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        if let db = database {
            let rows = db.listMediaItems()
            var items: [[String: Any]] = []
            for row in rows {
                if let meta = row["metadataJSON"] as? String,
                   let data = meta.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   parsed["id"] != nil {
                    items.append(parsed)
                }
            }
            return items.sorted {
                (Self.double($0["createdAt"] ?? 0) ?? 0) > (Self.double($1["createdAt"] ?? 0) ?? 0)
            }
        }
        guard let data = try? Data(contentsOf: libraryURL),
              let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return items
    }

    func writeLibrary(_ items: [[String: Any]]) throws {
        if let db = database {
            let iso = ISO8601DateFormatter()
            let tuples: [(id: String, kind: String, title: String, prompt: String, model: String, filePath: String, metadataJSON: String, favorite: Bool, createdAt: String)] = items.compactMap { item in
                guard let id = item["id"] as? String,
                      let kind = item["kind"] as? String,
                      let data = try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]),
                      let metaStr = String(data: data, encoding: .utf8) else { return nil }
                let createdStr = Self.isoString(fromMillis: Self.double(item["createdAt"] ?? 0)) ?? iso.string(from: Date())
                return (
                    id: id,
                    kind: kind,
                    title: (item["title"] as? String) ?? "",
                    prompt: (item["prompt"] as? String) ?? "",
                    model: (item["model"] as? String) ?? "",
                    filePath: (item["file"] as? String) ?? "",
                    metadataJSON: metaStr,
                    favorite: (item["favorite"] as? Bool) ?? false,
                    createdAt: createdStr
                )
            }
            try db.replaceMediaItems(tuples)
            return
        }
        try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: libraryURL, options: .atomic)
    }

    /// Saves generated bytes as `<title>.<ext>` (made unique) and records them in `zigvee.db`, newest first.
    @discardableResult
    func addLibraryItem(kind: String, data: Data, ext: String, title: String, fields: [String: Any]) throws -> [String: Any] {
        guard StudioCatalog.kinds.contains(kind) else { throw StudioError(message: "Unknown media kind.") }
        let folder = mediaFolder(kind: kind)
        let base = StudioCatalog.sanitizeFileName(title, fallback: kind)
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var fileName = "\(base).\(ext)"
        var counter = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(fileName).path) {
            fileName = "\(base)-\(counter).\(ext)"
            counter += 1
        }
        try data.write(to: folder.appendingPathComponent(fileName), options: .atomic)
        var item = fields
        let itemID = UUID().uuidString
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? base : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let nowMs = Date().timeIntervalSince1970 * 1000
        item["id"] = itemID
        item["kind"] = kind
        item["file"] = fileName
        item["title"] = resolvedTitle
        item["mime"] = StudioCatalog.mimeType(forExtension: ext)
        item["bytes"] = data.count
        item["createdAt"] = nowMs
        if let db = database {
            let metaData = try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys])
            let metaStr = String(data: metaData, encoding: .utf8) ?? "{}"
            try db.upsertMediaItem(
                id: itemID,
                kind: kind,
                title: resolvedTitle,
                prompt: (item["prompt"] as? String) ?? "",
                model: (item["model"] as? String) ?? "",
                filePath: fileName,
                metadataJSON: metaStr,
                favorite: (item["favorite"] as? Bool) ?? false,
                createdAt: Self.isoString(fromMillis: nowMs)
            )
            return item
        }
        var items = loadLibrary()
        items.insert(item, at: 0)
        try writeLibrary(items)
        return item
    }

    func libraryFile(id: String) -> (url: URL, mime: String, name: String)? {
        guard let item = loadLibrary().first(where: { ($0["id"] as? String) == id }),
              let kind = item["kind"] as? String, StudioCatalog.kinds.contains(kind),
              let file = item["file"] as? String, !file.contains("/"), !file.contains("\\"), !file.hasPrefix(".") else { return nil }
        return (mediaFolder(kind: kind).appendingPathComponent(file), (item["mime"] as? String) ?? "application/octet-stream", file)
    }

    func deleteLibraryItem(id: String) throws {
        let file = libraryFile(id: id)
        lock.lock()
        defer { lock.unlock() }
        if let file { try? FileManager.default.removeItem(at: file.url) }
        if let db = database {
            try db.deleteMediaItem(id: id)
            return
        }
        let remaining = loadLibrary().filter { ($0["id"] as? String) != id }
        try writeLibrary(remaining)
    }

    // MARK: - Jobs

    private func updateJob(_ id: String, _ change: (inout [String: Any]) -> Void) {
        studioLock.lock()
        defer { studioLock.unlock() }
        guard var job = studioJobs[id] else { return }
        change(&job)
        studioJobs[id] = job
    }

    func studioJob(id: String) -> [String: Any]? {
        studioLock.lock()
        defer { studioLock.unlock() }
        return studioJobs[id]
    }

    func cancelStudioJob(id: String) {
        updateJob(id) { job in
            if (job["done"] as? Bool) != true { job["cancelled"] = true; job["stage"] = "Cancelling…" }
        }
    }

    func checkCancelled(_ id: String) throws {
        if (studioJob(id: id)?["cancelled"] as? Bool) == true { throw StudioError.cancelled }
    }

    func progress(_ id: String, _ stage: String, _ fraction: Double, _ detail: String) {
        updateJob(id) { job in
            if (job["cancelled"] as? Bool) == true { return }
            job["stage"] = stage
            job["fraction"] = fraction
            job["detail"] = detail
        }
    }

    /// Validates the request, starts generation on a background queue and returns the job id the UI polls.
    func startStudioJob(body: [String: Any]) throws -> String {
        let kind = (body["kind"] as? String) ?? ""
        let modelID = (body["model"] as? String) ?? ""
        guard let model = StudioCatalog.models(kind: kind).first(where: { $0.id == modelID }) else {
            throw StudioError(message: "Pick a model for this studio first.")
        }
        guard modelID != StudioCatalog.storyboardID else { throw StudioError(message: "Storyboards are rendered by the Zigvee window.") }
        let prompt = ((body["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw StudioError(message: kind == "music" ? "Describe the style of the song first." : "Describe what to generate first.")
        }
        studioLock.lock()
        let busy = studioJobs.values.contains { ($0["kind"] as? String) == kind && ($0["done"] as? Bool) != true }
        studioLock.unlock()
        if busy { throw StudioError(message: "This studio is already generating. Wait for it to finish or cancel it.") }

        let id = UUID().uuidString
        studioLock.lock()
        // Keep the table small: forget finished jobs once a new one starts.
        studioJobs = studioJobs.filter { ($0.value["done"] as? Bool) != true }
        studioJobs[id] = ["id": id, "kind": kind, "stage": "Starting", "fraction": 0.02, "detail": model.name, "done": false]
        studioLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let item: [String: Any]
                switch kind {
                case "music": item = try runMusic(job: id, model: model, prompt: prompt, body: body)
                case "image": item = try runImage(job: id, model: model, prompt: prompt, body: body)
                default: item = try runVideo(job: id, model: model, prompt: prompt, body: body)
                }
                updateJob(id) { job in
                    job["done"] = true
                    job["stage"] = "Complete"
                    job["fraction"] = 1.0
                    job["detail"] = "Saved \((item["file"] as? String) ?? "")"
                    job["item"] = item
                }
            } catch {
                let cancelled = (studioJob(id: id)?["cancelled"] as? Bool) == true
                updateJob(id) { job in
                    job["done"] = true
                    job["stage"] = cancelled ? "Cancelled" : "Failed"
                    job["error"] = cancelled ? "Cancelled." : error.localizedDescription
                }
            }
        }
        return id
    }

    // MARK: - Shared request plumbing

    private func geminiKey(for model: StudioCatalog.Model) throws -> String {
        let key = apiKey(for: .gemini)
        guard !key.isEmpty else {
            throw StudioError(message: "Google Gemini API key is not configured. Add it in Settings (Ctrl+,) → External APIs to use \(model.name).")
        }
        return key
    }

    private func studioMCPServer(body: [String: Any]) throws -> (name: String, base: URL, mcp: URL, key: String, model: String) {
        let servers = loadMCPServers().filter { ($0["isEnabled"] as? Bool) ?? true }
        let wanted = (body["mcpServerId"] as? String) ?? ""
        guard let server = servers.first(where: { ($0["id"] as? String) == wanted }) ?? servers.first,
              let endpoints = Self.mcpEndpoints(from: (server["url"] as? String) ?? "") else {
            throw StudioError(message: "No MCP server is configured. Add one in Settings (Ctrl+,) → MCP Servers.")
        }
        return ((server["name"] as? String) ?? "MCP Server", endpoints.baseURL, endpoints.mcpURL, (server["apiKey"] as? String) ?? "", (server["modelName"] as? String) ?? "")
    }

    private func geminiGenerate(model: String, key: String, body: [String: Any], timeout: TimeInterval, service: String) throws -> [[String: Any]] {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
            throw StudioError(message: "Invalid Gemini endpoint URL.")
        }
        let response = DesktopHTTP.send(DesktopHTTP.jsonRequest(url: url, body: body, headers: ["x-goog-api-key": key]), timeout: timeout)
        guard response.ok else {
            if response.status == 429 {
                throw StudioError(message: "\(service) quota/billing limit reached (HTTP 429). Enable billing on your Gemini API key or try another model.")
            }
            throw StudioError(message: DesktopHTTP.failureText(response, service: service))
        }
        guard let candidates = DesktopHTTP.object(response.data)?["candidates"] as? [[String: Any]] else {
            throw StudioError(message: "Unexpected response from \(service).")
        }
        return candidates.flatMap { (($0["content"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? [] }
    }

    private func inlineData(in parts: [[String: Any]]) -> (data: Data, mime: String)? {
        for part in parts {
            if let inline = part["inlineData"] as? [String: Any], let base64 = inline["data"] as? String,
               let data = Data(base64Encoded: base64), !data.isEmpty {
                return (data, (inline["mimeType"] as? String) ?? "")
            }
        }
        return nil
    }

    private func text(in parts: [[String: Any]]) -> String {
        parts.compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    // MARK: - Music Studio

    private func runMusic(job: String, model: StudioCatalog.Model, prompt: String, body: [String: Any]) throws -> [String: Any] {
        let instrumental = (body["instrumental"] as? Bool) ?? false
        let lyrics = instrumental ? "" : ((body["lyrics"] as? String) ?? "")
        let requested = Self.double(body["duration"] ?? 30) ?? 30
        let seconds = Int(max(model.minSeconds, min(model.maxSeconds, requested)).rounded())
        let bpm = max(0, min(240, Int(Self.double(body["bpm"] ?? 0) ?? 0)))
        func choice(_ key: String, _ allowed: [String], _ fallback: String) -> String {
            let value = (body[key] as? String) ?? fallback
            return allowed.contains(value) ? value : fallback
        }
        let keyScale = choice("keyScale", StudioCatalog.keyScales, "")
        let timeSignature = choice("timeSignature", StudioCatalog.timeSignatures, "4/4")
        let vocalGender = choice("vocalGender", StudioCatalog.vocalGenders, "")
        let vocalLanguage = choice("vocalLanguage", StudioCatalog.vocalLanguages, "en")
        let caption = StudioCatalog.effectiveCaption(caption: prompt, instrumental: instrumental, vocalGender: vocalGender)
        let title = ((body["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let audio: (data: Data, ext: String)
        var finalLyrics = lyrics
        if model.requires == "gemini" {
            let key = try geminiKey(for: model)
            progress(job, "Composing in Cloud", 0.3, "Waiting for \(model.name) — a full song can take a few minutes…")
            let parts = try geminiGenerate(model: model.id, key: key, body: [
                "contents": [["role": "user", "parts": [["text": StudioCatalog.lyriaPrompt(
                    caption: caption, lyrics: lyrics, instrumental: instrumental, seconds: seconds, bpm: bpm,
                    keyScale: keyScale, timeSignature: timeSignature, vocalGender: vocalGender, vocalLanguage: vocalLanguage)]]]],
                "generationConfig": ["responseModalities": ["AUDIO", "TEXT"]]
            ], timeout: 300, service: model.name)
            guard let inline = inlineData(in: parts) else {
                let note = text(in: parts)
                throw StudioError(message: note.isEmpty ? "\(model.name) returned no audio data." : "\(model.name) did not return audio: \(note.prefix(300))")
            }
            audio = StudioCatalog.audioFile(data: inline.data, mimeType: inline.mime)
        } else if model.requires == "music" {
            let result = try runLocalMusic(job: job, song: MusicModels.Song(
                caption: caption, lyrics: lyrics, instrumental: instrumental, seconds: seconds, bpm: bpm, keyScale: keyScale,
                timeSignature: timeSignature, language: vocalLanguage,
                planner: (body["planner"] as? String) ?? "", generator: (body["generator"] as? String) ?? ""))
            audio = (result.data, "wav")
            finalLyrics = result.lyrics
        } else {
            let server = try studioMCPServer(body: body)
            progress(job, "Composing on \(server.name)", 0.3, "Generating a \(seconds)s track remotely…")
            let request = DesktopHTTP.jsonRequest(url: server.base.appendingPathComponent("v1/audio/generations"), body: [
                "prompt": caption, "lyrics": lyrics, "instrumental": instrumental, "duration": seconds, "bpm": bpm,
                "key_scale": keyScale, "time_signature": timeSignature, "vocal_gender": vocalGender,
                "vocal_language": vocalLanguage, "steps": 8, "format": "wav"
            ], headers: ["Authorization": server.key.isEmpty ? "" : "Bearer \(server.key)"])
            // An older graphics card needs several minutes for a longer song.
            let response = DesktopHTTP.send(request, timeout: 1800, isCancelled: { (self.studioJob(id: job)?["cancelled"] as? Bool) == true })
            try checkCancelled(job)
            guard response.ok else { throw StudioError(message: DesktopHTTP.failureText(response, service: "MCP music server \(server.name)")) }
            let json = DesktopHTTP.object(response.data) ?? [:]
            guard let base64 = (json["b64_audio"] as? String) ?? ((json["data"] as? [[String: Any]])?.first?["b64_audio"] as? String),
                  let data = Data(base64Encoded: base64), !data.isEmpty else {
                throw StudioError(message: "The MCP music server did not return base64 audio.")
            }
            let format = ((json["format"] as? String) ?? "wav").lowercased()
            audio = (data, ["wav", "mp3", "m4a", "ogg", "flac"].contains(format) ? format : "wav")
            if finalLyrics.isEmpty, let written = json["lyrics"] as? String { finalLyrics = written }
        }
        try checkCancelled(job)
        progress(job, "Saving Audio", 0.92, "Writing the track to the Music Studio library…")
        return try addLibraryItem(kind: "music", data: audio.data, ext: audio.ext, title: title.isEmpty ? String(prompt.prefix(40)) : title, fields: [
            "prompt": prompt, "lyrics": finalLyrics, "model": model.id, "modelName": model.name,
            "meta": ["duration": seconds, "bpm": bpm, "keyScale": keyScale, "timeSignature": timeSignature,
                     "instrumental": instrumental, "vocalGender": vocalGender, "vocalLanguage": vocalLanguage]
        ])
    }

    // MARK: - Picture Studio

    private func runImage(job: String, model: StudioCatalog.Model, prompt: String, body: [String: Any]) throws -> [String: Any] {
        let aspect = StudioCatalog.imageAspects[(body["aspect"] as? String) ?? ""] != nil ? (body["aspect"] as? String) ?? "1:1" : "1:1"
        let size = StudioCatalog.imageAspects[aspect] ?? (512, 512)
        let negative = ((body["negativePrompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var image: Data
        var ext = "png"
        var modelName = model.name

        if model.requires == "gemini" {
            let key = try geminiKey(for: model)
            progress(job, "Generating in Cloud", 0.35, "Waiting for \(model.name)…")
            let parts = try geminiGenerate(model: model.id, key: key, body: [
                "contents": [["role": "user", "parts": [["text": prompt]]]],
                "generationConfig": ["responseModalities": ["TEXT", "IMAGE"], "imageConfig": ["aspectRatio": aspect]]
            ], timeout: 120, service: model.name)
            guard let inline = inlineData(in: parts) else {
                let note = text(in: parts)
                throw StudioError(message: note.isEmpty ? "\(model.name) returned no image data." : "\(model.name) did not return an image: \(note.prefix(300))")
            }
            image = inline.data
            let mime = inline.mime.lowercased()
            ext = mime.contains("jpeg") || mime.contains("jpg") ? "jpg" : (mime.contains("webp") ? "webp" : "png")
        } else if model.requires == "sdcli" {
            let result = try runLocalDiffusion(job: job, prompt: prompt, negative: negative, size: size, body: body)
            image = result.data
            modelName = result.modelName
        } else {
            let server = try studioMCPServer(body: body)
            progress(job, "Generating on \(server.name)", 0.35, "Remote image generation can take several minutes…")
            var payload: [String: Any] = ["prompt": prompt, "response_format": "b64_json", "width": size.width, "height": size.height, "size": "\(size.width)x\(size.height)"]
            if !negative.isEmpty { payload["negative_prompt"] = negative }
            let auth = ["Authorization": server.key.isEmpty ? "" : "Bearer \(server.key)"]
            let response = DesktopHTTP.send(DesktopHTTP.jsonRequest(url: server.base.appendingPathComponent("v1/images/generations"), body: payload, headers: auth), timeout: 900)
            if response.error == nil, response.status == 404 || response.status == 405 {
                // No REST image endpoint: fall back to the standard MCP `tools/call generate_image`.
                var arguments: [String: Any] = ["prompt": prompt, "width": size.width, "height": size.height]
                if !negative.isEmpty { arguments["negative_prompt"] = negative }
                let result = try Self.mcpRPC(url: server.mcp, apiKey: server.key, method: "tools/call",
                                             params: ["name": "generate_image", "arguments": arguments], timeout: 900)
                guard let blocks = result["content"] as? [[String: Any]],
                      let block = blocks.first(where: { ($0["type"] as? String) == "image" }),
                      let base64 = block["data"] as? String, let data = Data(base64Encoded: base64) else {
                    throw StudioError(message: "MCP server \(server.name) does not support remote image generation.")
                }
                image = data
            } else {
                guard response.ok else { throw StudioError(message: DesktopHTTP.failureText(response, service: "MCP server \(server.name)")) }
                let json = DesktopHTTP.object(response.data) ?? [:]
                guard let base64 = (json["data"] as? [[String: Any]])?.first?["b64_json"] as? String, let data = Data(base64Encoded: base64) else {
                    throw StudioError(message: "MCP server \(server.name) returned an invalid image payload.")
                }
                image = data
                if let used = json["model"] as? String, !used.isEmpty { modelName = used }
            }
            if image.starts(with: [0xFF, 0xD8]) { ext = "jpg" }
        }
        try checkCancelled(job)
        progress(job, "Saving Image", 0.92, "Writing the picture to the library…")
        let title = ((body["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return try addLibraryItem(kind: "image", data: image, ext: ext, title: title.isEmpty ? String(prompt.prefix(40)) : title, fields: [
            "prompt": prompt, "model": model.id, "modelName": modelName, "meta": ["aspect": aspect, "negativePrompt": negative]
        ])
    }

    // MARK: - Video Studio

    private func runVideo(job: String, model: StudioCatalog.Model, prompt: String, body: [String: Any]) throws -> [String: Any] {
        let aspect = StudioCatalog.videoAspects.contains((body["aspect"] as? String) ?? "") ? (body["aspect"] as? String) ?? "16:9" : "16:9"
        let resolution = StudioCatalog.videoResolutions.contains((body["resolution"] as? String) ?? "") ? (body["resolution"] as? String) ?? "720p" : "720p"
        let requested = max(model.minSeconds, min(model.maxSeconds, Self.double(body["duration"] ?? 8) ?? 8))
        let size = StudioCatalog.videoPixelSize(aspect: aspect, resolution: resolution)
        var seconds = Int(requested.rounded())
        var video: Data

        switch model.requires {
        case "gemini":
            let key = try geminiKey(for: model)
            progress(job, "Submitting to Google Veo", 0.06, "Starting Veo long-running generation…")
            var instance: [String: Any] = ["prompt": prompt]
            if let referenceID = body["referenceImageId"] as? String, let reference = libraryFile(id: referenceID),
               reference.mime.hasPrefix("image/"), let data = try? Data(contentsOf: reference.url) {
                instance["image"] = ["bytesBase64Encoded": data.base64EncodedString(), "mimeType": reference.mime]
            }
            seconds = max(4, min(8, seconds))
            let start = DesktopHTTP.send(DesktopHTTP.jsonRequest(
                url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model.id):predictLongRunning")!,
                body: ["instances": [instance], "parameters": [
                    "sampleCount": 1, "aspectRatio": aspect == "1:1" ? "16:9" : aspect, "resolution": resolution, "durationSeconds": seconds
                ]],
                headers: ["x-goog-api-key": key]), timeout: 120)
            guard start.ok else { throw StudioError(message: DesktopHTTP.failureText(start, service: "Google Veo")) }
            guard let operation = DesktopHTTP.object(start.data)?["name"] as? String,
                  let pollURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(operation)") else {
                throw StudioError(message: "Google Veo did not return an operation name.")
            }
            var videoURI: String?
            for attempt in 1...90 {
                try checkCancelled(job)
                progress(job, "Rendering in Cloud", min(0.85, 0.12 + Double(attempt) * 0.015), "Polling the Veo operation (check \(attempt))…")
                Thread.sleep(forTimeInterval: 5)
                var poll = URLRequest(url: pollURL)
                poll.setValue(key, forHTTPHeaderField: "x-goog-api-key")
                guard let json = DesktopHTTP.object(DesktopHTTP.send(poll, timeout: 60).data) else { continue }
                if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
                    throw StudioError(message: "Veo generation failed: \(message)")
                }
                if (json["done"] as? Bool) == true {
                    let samples = ((json["response"] as? [String: Any])?["generateVideoResponse"] as? [String: Any])?["generatedSamples"] as? [[String: Any]]
                    videoURI = (samples?.first?["video"] as? [String: Any])?["uri"] as? String
                    break
                }
            }
            guard let videoURI, let downloadURL = URL(string: videoURI) else {
                throw StudioError(message: "Google Veo finished without returning a video download link.")
            }
            progress(job, "Downloading MP4", 0.9, "Saving the Veo video…")
            var download = URLRequest(url: downloadURL)
            download.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            let file = DesktopHTTP.send(download, timeout: 180)
            guard file.ok, !file.data.isEmpty else { throw StudioError(message: DesktopHTTP.failureText(file, service: "the Veo download")) }
            video = file.data

        case "openai":
            let key = apiKey(for: .openai)
            guard !key.isEmpty else {
                throw StudioError(message: "OpenAI API key is not configured. Add it in Settings (Ctrl+,) → External APIs to use \(model.name).")
            }
            let auth = ["Authorization": "Bearer \(key)"]
            seconds = requested <= 5 ? 4 : (requested <= 10 ? 8 : 12)
            progress(job, "Submitting to OpenAI", 0.06, "Creating the Sora video job…")
            let start = DesktopHTTP.send(DesktopHTTP.jsonRequest(url: URL(string: "https://api.openai.com/v1/videos")!, body: [
                "model": model.id, "prompt": prompt, "seconds": "\(seconds)", "size": "\(size.width)x\(size.height)"
            ], headers: auth), timeout: 120)
            guard start.ok else { throw StudioError(message: DesktopHTTP.failureText(start, service: "OpenAI Sora")) }
            guard let jobID = DesktopHTTP.object(start.data)?["id"] as? String, Self.isValidConversationID(jobID.replacingOccurrences(of: "_", with: "-")) else {
                throw StudioError(message: "OpenAI Sora did not return a job ID.")
            }
            var completed = false
            for attempt in 1...90 {
                try checkCancelled(job)
                Thread.sleep(forTimeInterval: 5)
                var poll = URLRequest(url: URL(string: "https://api.openai.com/v1/videos/\(jobID)")!)
                poll.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                guard let json = DesktopHTTP.object(DesktopHTTP.send(poll, timeout: 60).data) else { continue }
                let status = (json["status"] as? String) ?? ""
                let percent = Self.double(json["progress"] ?? Double(min(85, attempt * 2))) ?? 0
                progress(job, "Rendering in Cloud", max(0.12, min(0.9, percent / 100)), "Status: \(status.isEmpty ? "processing" : status)…")
                if status == "completed" { completed = true; break }
                if status == "failed" {
                    throw StudioError(message: ((json["error"] as? [String: Any])?["message"] as? String) ?? "The Sora job failed.")
                }
            }
            guard completed else { throw StudioError(message: "The Sora job did not finish in time.") }
            progress(job, "Downloading MP4", 0.94, "Saving the Sora video…")
            var download = URLRequest(url: URL(string: "https://api.openai.com/v1/videos/\(jobID)/content")!)
            download.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let file = DesktopHTTP.send(download, timeout: 180)
            guard file.ok, !file.data.isEmpty else { throw StudioError(message: DesktopHTTP.failureText(file, service: "the Sora download")) }
            video = file.data

        default:
            let server = try studioMCPServer(body: body)
            progress(job, "Sending to \(server.name)", 0.2, "Requesting a \(seconds)s video from the MCP server…")
            let response = DesktopHTTP.send(DesktopHTTP.jsonRequest(url: server.base.appendingPathComponent("v1/video/generations"), body: [
                "prompt": prompt, "duration": seconds, "aspect_ratio": aspect, "width": size.width, "height": size.height
            ], headers: ["Authorization": server.key.isEmpty ? "" : "Bearer \(server.key)"]), timeout: 360)
            guard response.ok else { throw StudioError(message: DesktopHTTP.failureText(response, service: "MCP video server \(server.name)")) }
            let json = DesktopHTTP.object(response.data) ?? [:]
            guard let base64 = (json["b64_video"] as? String) ?? ((json["data"] as? [[String: Any]])?.first?["b64_video"] as? String),
                  let data = Data(base64Encoded: base64), !data.isEmpty else {
                throw StudioError(message: "The MCP video server returned no base64 video payload.")
            }
            video = data
        }
        try checkCancelled(job)
        let title = ((body["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return try addLibraryItem(kind: "video", data: video, ext: "mp4", title: title.isEmpty ? String(prompt.prefix(40)) : title, fields: [
            "prompt": prompt, "model": model.id, "modelName": model.name,
            "meta": ["duration": seconds, "aspect": aspect, "resolution": resolution, "width": size.width, "height": size.height]
        ])
    }

    // MARK: - Routes (/desktop-api/studio/...)

    func handleStudio(method: String, segments: [String], body: [String: Any]?, fd: Int32, server: BuiltInWebServer,
                      reply: (Int, String, [String: Any]) -> Void) {
        let action = segments.count > 1 ? segments[1] : ""
        switch (method, action, segments.count) {
        case ("GET", "catalog", 2):
            reply(200, "OK", StudioCatalog.payload())

        case ("GET", "library", 2):
            reply(200, "OK", ["items": loadLibrary(), "directory": mediaDirectory.path])

        case ("DELETE", "library", 3):
            do {
                try deleteLibraryItem(id: segments[2])
                reply(200, "OK", ["ok": true])
            } catch {
                reply(500, "Internal Server Error", ["error": error.localizedDescription])
            }

        case ("GET", "file", 3):
            guard let file = libraryFile(id: segments[2]), let data = try? Data(contentsOf: file.url) else {
                reply(404, "Not Found", ["error": "That file is no longer in the library folder."])
                return
            }
            server.sendResponse(fd: fd, status: 200, reason: "OK", contentType: file.mime,
                                extraHeaders: ["Cache-Control": "no-store"], body: data, headOnly: false)

        case ("POST", "generate", 2):
            guard let body else { reply(400, "Bad Request", ["error": "Expected a JSON object."]); return }
            do {
                reply(200, "OK", ["jobId": try startStudioJob(body: body)])
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }

        case ("GET", "jobs", 3):
            if let job = studioJob(id: segments[2]) {
                reply(200, "OK", ["job": job])
            } else {
                reply(404, "Not Found", ["error": "Unknown studio job."])
            }

        case ("POST", "cancel", 3):
            cancelStudioJob(id: segments[2])
            reply(200, "OK", ["ok": true])

        case ("POST", "reveal", 2):
            let kind = (body?["kind"] as? String) ?? ""
            let folder = StudioCatalog.kinds.contains(kind) ? mediaFolder(kind: kind) : mediaDirectory
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            DesktopLauncher.revealInFileManager(folder)
            reply(200, "OK", ["ok": true])

        default:
            reply(404, "Not Found", ["error": "Unknown studio route."])
        }
    }
}
