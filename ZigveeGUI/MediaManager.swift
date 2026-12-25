import AppKit
import Foundation
import SwiftUI

/// Lightweight in-memory image cache so Media Manager & chat bubbles render smoothly without re-decoding PNGs on every redraw.
final class MediaImageCache: @unchecked Sendable {
    static let shared = MediaImageCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()

    func image(for url: URL) -> NSImage? {
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let img = NSImage(contentsOf: url) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }

    func evict(url: URL) {
        cache.removeObject(forKey: url.path as NSString)
    }
}

enum ImageGenerationBackend: String, CaseIterable, Identifiable, Codable {
    case nanoBanana3 = "gemini-nano-banana-3"
    case nanoBanana2 = "gemini-3.1-flash-image"
    case nanoBananaPro = "gemini-3-pro-image"
    case localMetal = "local-metal"
    case mcpServer = "mcp-server"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .nanoBanana3: return "Nano Banana 3 (Cloud)"
        case .nanoBanana2: return "Nano Banana 2 (Cloud)"
        case .nanoBananaPro: return "Nano Banana Pro (Cloud)"
        case .localMetal: return "Local Metal Diffusion (Offline)"
        case .mcpServer: return "MCP Server (Remote)"
        }
    }

    var shortName: String {
        switch self {
        case .nanoBanana3: return "Nano Banana 3"
        case .nanoBanana2: return "Nano Banana 2"
        case .nanoBananaPro: return "Nano Banana Pro"
        case .localMetal: return "Local Metal"
        case .mcpServer: return "MCP Server"
        }
    }

    var isCloud: Bool {
        switch self {
        case .nanoBanana3, .nanoBanana2, .nanoBananaPro: return true
        case .localMetal, .mcpServer: return false
        }
    }

    static func fromAgentHint(_ raw: String?) -> ImageGenerationBackend? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty else {
            return nil
        }
        if s.contains("mcp") || s.contains("remote") || s.contains("server") {
            return .mcpServer
        }
        if s.contains("local") || s.contains("offline") || s.contains("sd") || s.contains("diffusion") {
            return .localMetal
        }
        if s.contains("pro") {
            return .nanoBananaPro
        }
        if s.contains("2") && !s.contains("3") {
            return .nanoBanana2
        }
        if s.contains("banana") || s.contains("gemini") || s.contains("cloud") || s.contains("3") {
            return .nanoBanana3
        }
        return nil
    }
}

enum ImageAspectRatio: String, CaseIterable, Identifiable, Codable {
    case square = "1:1"
    case landscape = "16:9"
    case portrait = "9:16"
    case photo = "4:3"
    case wide = "3:2"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .square: return "1:1 Square"
        case .landscape: return "16:9 Widescreen"
        case .portrait: return "9:16 Portrait"
        case .photo: return "4:3 Photo"
        case .wide: return "3:2 Classic"
        }
    }

    /// Dimensions in multiples of 64 optimized for fast 8 GB Apple Silicon Metal diffusion.
    var localDimensions: (width: Int, height: Int) {
        switch self {
        case .square: return (512, 512)
        case .landscape: return (640, 384)
        case .portrait: return (384, 640)
        case .photo: return (576, 448)
        case .wide: return (640, 448)
        }
    }

    static func parse(_ raw: String?) -> ImageAspectRatio {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let exact = ImageAspectRatio(rawValue: clean) else {
            return .square
        }
        return exact
    }
}

struct MediaItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var filename: String
    var prompt: String
    var negativePrompt: String = ""
    var backend: String
    var modelName: String
    var aspectRatio: String = "1:1"
    var width: Int = 512
    var height: Int = 512
    var createdAt: Date = Date()
    var sourceSessionID: UUID? = nil

    enum CodingKeys: String, CodingKey {
        case id, filename, prompt, negativePrompt, backend, modelName, aspectRatio, width, height, createdAt, sourceSessionID
    }

    init(
        id: UUID = UUID(),
        filename: String,
        prompt: String,
        negativePrompt: String = "",
        backend: String,
        modelName: String,
        aspectRatio: String = "1:1",
        width: Int = 512,
        height: Int = 512,
        createdAt: Date = Date(),
        sourceSessionID: UUID? = nil
    ) {
        self.id = id
        self.filename = filename
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.backend = backend
        self.modelName = modelName
        self.aspectRatio = aspectRatio
        self.width = width
        self.height = height
        self.createdAt = createdAt
        self.sourceSessionID = sourceSessionID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        filename = try c.decode(String.self, forKey: .filename)
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        negativePrompt = try c.decodeIfPresent(String.self, forKey: .negativePrompt) ?? ""
        backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "Local Metal"
        modelName = try c.decodeIfPresent(String.self, forKey: .modelName) ?? ""
        aspectRatio = try c.decodeIfPresent(String.self, forKey: .aspectRatio) ?? "1:1"
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 512
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 512
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        sourceSessionID = try c.decodeIfPresent(UUID.self, forKey: .sourceSessionID)
    }
}

private struct MediaLibraryDisk: Codable {
    var items: [MediaItem] = []
}

extension Notification.Name {
    static let localAIMediaLibraryDidChange = Notification.Name("LocalAIMediaLibraryDidChange")
}

/// Persists AI-generated images on disk and indexes metadata in `zigvee.db`.
final class MediaLibraryStore {
    static var shared: MediaLibraryStore {
        MediaLibraryStore(
            directory: StorageLocations.directory(for: .generatedMedia),
            databaseURL: ZigveeDatabase.defaultDatabaseURL
        )
    }

    let directory: URL
    let databaseURL: URL
    var indexURL: URL { directory.appendingPathComponent("media_library.json") }
    private let database: ZigveeDatabase?

    init(directory: URL, databaseURL: URL? = nil) {
        let std = directory.standardizedFileURL
        self.directory = std
        let resolvedDB: URL
        if let databaseURL {
            resolvedDB = databaseURL.standardizedFileURL
        } else if std == StorageLocations.directory(for: .generatedMedia).standardizedFileURL {
            resolvedDB = ZigveeDatabase.defaultDatabaseURL
        } else {
            resolvedDB = std.appendingPathComponent("zigvee.db")
        }
        self.databaseURL = resolvedDB
        self.database = try? ZigveeDatabase.shared(at: resolvedDB)
    }

    func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func fileURL(for item: MediaItem) -> URL {
        directory.appendingPathComponent(item.filename)
    }

    func loadItems() -> [MediaItem] {
        let fm = FileManager.default
        if let db = database {
            let rows = db.listMediaItems(kind: "macos_image")
            if !rows.isEmpty || db.getKV(namespace: "macos", key: "media_library_migrated") == "true" {
                let decoder = JSONDecoder()
                let items: [MediaItem] = rows.compactMap { row in
                    guard let meta = row["metadataJSON"] as? String,
                          let data = meta.data(using: .utf8) else { return nil }
                    return try? decoder.decode(MediaItem.self, from: data)
                }
                return items
                    .filter { fm.fileExists(atPath: fileURL(for: $0).path) }
                    .sorted { $0.createdAt > $1.createdAt }
            }
        }
        // One-time migration from legacy media_library.json
        guard let data = try? Data(contentsOf: indexURL),
              let disk = try? JSONDecoder().decode(MediaLibraryDisk.self, from: data) else {
            return []
        }
        let filtered = disk.items
            .filter { fm.fileExists(atPath: fileURL(for: $0).path) }
            .sorted { $0.createdAt > $1.createdAt }
        saveItems(filtered)
        return filtered
    }

    @discardableResult
    func addItem(_ item: MediaItem) -> [MediaItem] {
        var current = loadItems()
        current.removeAll { $0.id == item.id }
        current.insert(item, at: 0)
        saveItems(current)
        NotificationCenter.default.post(name: .localAIMediaLibraryDidChange, object: nil)
        return current
    }

    @discardableResult
    func deleteItem(id: UUID) -> [MediaItem] {
        var current = loadItems()
        if let found = current.first(where: { $0.id == id }) {
            try? FileManager.default.removeItem(at: fileURL(for: found))
        }
        current.removeAll { $0.id == id }
        saveItems(current)
        NotificationCenter.default.post(name: .localAIMediaLibraryDidChange, object: nil)
        return current
    }

    private func saveItems(_ items: [MediaItem]) {
        do {
            if let db = database {
                let encoder = JSONEncoder()
                let iso = ISO8601DateFormatter()
                let rows: [(id: String, kind: String, title: String, prompt: String, model: String, filePath: String, metadataJSON: String, favorite: Bool, createdAt: String)] = items.compactMap { item in
                    guard let data = try? encoder.encode(item),
                          let json = String(data: data, encoding: .utf8) else { return nil }
                    return (
                        id: item.id.uuidString,
                        kind: "macos_image",
                        title: item.filename,
                        prompt: item.prompt,
                        model: item.modelName,
                        filePath: item.filename,
                        metadataJSON: json,
                        favorite: false,
                        createdAt: iso.string(from: item.createdAt)
                    )
                }
                try db.replaceMediaItems(rows, forKind: "macos_image")
                try db.setKV(namespace: "macos", key: "media_library_migrated", json: "true")
                return
            }
            try ensureDirectory()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(MediaLibraryDisk(items: items))
            try data.write(to: indexURL, options: .atomic)
        } catch {
            // Non-fatal
        }
    }
}

struct DownloadableImageModel: Identifiable, Hashable {
    let id: String
    let name: String
    let filename: String
    let sizeLabel: String
    let summary: String
    let url: URL
    let recommendedSteps: Int
    let recommendedCFG: Double

    static let catalog: [DownloadableImageModel] = [
        DownloadableImageModel(
            id: "sd-1.5-q4",
            name: "Stable Diffusion 1.5 (Q4_0 GGUF)",
            filename: "stable-diffusion-v1-5-Q4_0.gguf",
            sizeLabel: "1.46 GB",
            summary: "Compact 4-bit quantized GGUF ideal for 8 GB Apple Silicon Macs.",
            url: URL(string: "https://huggingface.co/second-state/stable-diffusion-v1-5-GGUF/resolve/main/stable-diffusion-v1-5-pruned-emaonly-Q4_0.gguf")!,
            recommendedSteps: 16,
            recommendedCFG: 7.0
        ),
        DownloadableImageModel(
            id: "sd-turbo-q8",
            name: "SD-Turbo (Q8_0 GGUF • 4-step fast)",
            filename: "sd_turbo-f16-q8_0.gguf",
            sizeLabel: "2.1 GB",
            summary: "Ultra-fast 4-step distilled Stable Diffusion Turbo in GGUF format.",
            url: URL(string: "https://huggingface.co/Green-Sky/SD-Turbo-GGUF/resolve/main/sd_turbo-f16-q8_0.gguf")!,
            recommendedSteps: 4,
            recommendedCFG: 1.0
        ),
        DownloadableImageModel(
            id: "sd-1.5-fp16",
            name: "Stable Diffusion 1.5 (FP16 Safetensors)",
            filename: "v1-5-pruned-emaonly-fp16.safetensors",
            sizeLabel: "1.99 GB",
            summary: "Full FP16 pruned Stable Diffusion 1.5 checkpoint for higher detail.",
            url: URL(string: "https://huggingface.co/Comfy-Org/stable-diffusion-v1-5-archive/resolve/main/v1-5-pruned-emaonly-fp16.safetensors")!,
            recommendedSteps: 18,
            recommendedCFG: 7.0
        )
    ]
}

/// Generates images via Google Nano Banana 3 (Gemini Image API) or locally on Apple Silicon Metal via `stable-diffusion.cpp` (`sd-cli`).
enum AIImageGenerator {
    static func defaultImageModelsDir() -> URL {
        StorageLocations.directory(for: .imageModels)
    }

    static func listLocalImageModels(in dir: URL = defaultImageModelsDir()) -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let exts: Set<String> = ["gguf", "safetensors", "ckpt"]
        return urls
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
    }

    static func findSDCLIBinary() -> URL? {
        let fm = FileManager.default
        var candidates = [
            "\(NSHomeDirectory())/.local/bin/sd-cli",
            "/usr/local/bin/sd-cli",
            "/opt/homebrew/bin/sd-cli",
            "\(NSHomeDirectory())/.local/bin/sd",
            "/usr/local/bin/sd"
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/sd-cli")
            }
        }
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return URL(fileURLWithPath: c)
        }
        return nil
    }

    static func buildNanoBananaPayload(prompt: String, aspectRatio: ImageAspectRatio) -> [String: Any] {
        [
            "contents": [[
                "role": "user",
                "parts": [["text": prompt]]
            ]],
            "generationConfig": [
                "responseModalities": ["TEXT", "IMAGE"],
                "imageConfig": [
                    "aspectRatio": aspectRatio.rawValue
                ]
            ]
        ]
    }

    /// Generates an image using Google's Nano Banana 3 / Nano Banana 2 / Nano Banana Pro API.
    static func generateWithNanoBanana(
        prompt: String,
        backend: ImageGenerationBackend = .nanoBanana3,
        aspectRatio: ImageAspectRatio = .square,
        apiKey: String,
        store: MediaLibraryStore = .shared,
        sourceSessionID: UUID? = nil
    ) async throws -> (item: MediaItem, caption: String) {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw NSError(
                domain: "AIImageGenerator",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Google Gemini API key is not configured. Add it in Settings (⌘,) → External APIs."]
            )
        }
        try store.ensureDirectory()

        let modelID = backend.rawValue
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelID):generateContent?key=\(key)") else {
            throw NSError(domain: "AIImageGenerator", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini image endpoint URL."])
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = buildNanoBananaPayload(prompt: prompt, aspectRatio: aspectRatio)
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = parseGoogleErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
            if http.statusCode == 429 {
                throw NSError(
                    domain: "AIImageGenerator",
                    code: 429,
                    userInfo: [NSLocalizedDescriptionKey: "\(backend.shortName) quota/billing limit reached (HTTP 429). Enable billing on your Gemini API key or switch to Local Metal Diffusion."]
                )
            }
            throw NSError(
                domain: "AIImageGenerator",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "\(backend.shortName) error (HTTP \(http.statusCode)): \(msg)"]
            )
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw NSError(domain: "AIImageGenerator", code: 500, userInfo: [NSLocalizedDescriptionKey: "Unexpected response from \(backend.shortName)."])
        }

        var imageData: Data? = nil
        var ext = "png"
        var captionParts: [String] = []
        for part in parts {
            if let inline = part["inlineData"] as? [String: Any],
               let b64 = inline["data"] as? String,
               let decoded = Data(base64Encoded: b64) {
                imageData = decoded
                let mime = ((inline["mimeType"] as? String) ?? "image/png").lowercased()
                if mime.contains("jpeg") || mime.contains("jpg") { ext = "jpg" }
                else if mime.contains("webp") { ext = "webp" }
                else { ext = "png" }
            } else if let text = part["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                captionParts.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        guard let imgBytes = imageData else {
            let fallbackText = captionParts.joined(separator: "\n")
            throw NSError(
                domain: "AIImageGenerator",
                code: 502,
                userInfo: [NSLocalizedDescriptionKey: fallbackText.isEmpty ? "\(backend.shortName) returned no image data." : "\(backend.shortName) did not return an image: \(fallbackText)"]
            )
        }

        let item = try saveGeneratedImageBytes(
            imgBytes,
            ext: ext,
            prompt: prompt,
            negativePrompt: "",
            backend: backend.shortName,
            modelName: modelID,
            aspectRatio: aspectRatio,
            store: store,
            sourceSessionID: sourceSessionID
        )
        return (item, captionParts.joined(separator: "\n"))
    }

    /// Generates an image 100% locally on Apple Silicon Metal using `stable-diffusion.cpp` (`sd-cli`).
    static func generateLocallyWithMetal(
        prompt: String,
        negativePrompt: String = "",
        modelURL: URL,
        aspectRatio: ImageAspectRatio = .square,
        stepsOverride: Int? = nil,
        cfgOverride: Double? = nil,
        store: MediaLibraryStore = .shared,
        sourceSessionID: UUID? = nil
    ) async throws -> MediaItem {
        guard let sdCLI = findSDCLIBinary() else {
            throw NSError(
                domain: "AIImageGenerator",
                code: 127,
                userInfo: [NSLocalizedDescriptionKey: "Local Metal diffusion binary (`sd-cli`) not found in ~/.local/bin or /usr/local/bin."]
            )
        }
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw NSError(
                domain: "AIImageGenerator",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Local image model not found at \(modelURL.path). Download one in Tools → Media → Manager."]
            )
        }
        try store.ensureDirectory()

        let isTurbo = modelURL.lastPathComponent.lowercased().contains("turbo")
        let steps = stepsOverride ?? (isTurbo ? 4 : 16)
        let cfg = cfgOverride ?? (isTurbo ? 1.0 : 7.0)
        let dims = aspectRatio.localDimensions

        let stamp = filenameTimestamp()
        let filename = "local-img-\(stamp)-\(UUID().uuidString.prefix(6)).png"
        let outURL = store.directory.appendingPathComponent(filename)

        var args = [
            "-m", modelURL.path,
            "-p", prompt,
            "-W", String(dims.width),
            "-H", String(dims.height),
            "--steps", String(steps),
            "--cfg-scale", String(format: "%.1f", cfg),
            "--vae-tiling",
            "-o", outURL.path
        ]
        let cleanNeg = negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanNeg.isEmpty {
            args.append(contentsOf: ["-n", cleanNeg])
        }

        let (exitCode, stderrText) = try await Task.detached(priority: .userInitiated) { () -> (Int32, String) in
            let proc = Process()
            proc.executableURL = sdCLI
            proc.arguments = args
            let errPipe = Pipe()
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let combined = (String(data: errData, encoding: .utf8) ?? "") + "\n" + (String(data: outData, encoding: .utf8) ?? "")
            return (proc.terminationStatus, combined.trimmingCharacters(in: .whitespacesAndNewlines))
        }.value

        guard exitCode == 0, FileManager.default.fileExists(atPath: outURL.path) else {
            let tail = String(stderrText.suffix(400))
            throw NSError(
                domain: "AIImageGenerator",
                code: Int(exitCode),
                userInfo: [NSLocalizedDescriptionKey: "Local Metal image generation failed (exit \(exitCode)): \(tail)"]
            )
        }

        let (w, h) = imagePixelSize(at: outURL) ?? dims
        let item = MediaItem(
            filename: filename,
            prompt: prompt,
            negativePrompt: cleanNeg,
            backend: "Local Metal",
            modelName: modelURL.lastPathComponent,
            aspectRatio: aspectRatio.rawValue,
            width: w,
            height: h,
            createdAt: Date(),
            sourceSessionID: sourceSessionID
        )
        _ = store.addItem(item)
        return item
    }

    /// Generates an image remotely via a connected MCP Server (`/v1/images/generations` or `tools/call` `generate_image`)
    /// and saves the PNG to `~/Documents/Zigvee/media/`.
    static func generateWithMCPServer(
        server: MCPServerConfig,
        prompt: String,
        negativePrompt: String = "",
        aspectRatio: ImageAspectRatio = .square,
        baseResolution: Int = 384,
        steps: Int? = 8,
        store: MediaLibraryStore = .shared,
        sourceSessionID: UUID? = nil
    ) async throws -> MediaItem {
        try store.ensureDirectory()
        let dims = scaledDimensions(for: aspectRatio, base: baseResolution)
        let res = try await MCPClient.generateImage(
            server: server,
            prompt: prompt,
            negativePrompt: negativePrompt,
            width: dims.width,
            height: dims.height,
            steps: steps
        )
        return try saveGeneratedImageBytes(
            res.imageData,
            ext: "png",
            prompt: prompt,
            negativePrompt: negativePrompt,
            backend: "MCP (\(server.name))",
            modelName: res.modelName,
            aspectRatio: aspectRatio,
            store: store,
            sourceSessionID: sourceSessionID
        )
    }

    /// Estimates wall-clock image generation duration in seconds based on backend, resolution, and step count.
    static func estimateGenerationSeconds(
        backend: ImageGenerationBackend,
        aspectRatio: ImageAspectRatio,
        steps: Int,
        mcpBaseResolution: Int = 384
    ) -> Double {
        let clampedSteps = max(1, steps)
        switch backend {
        case .nanoBanana3, .nanoBanana2, .nanoBananaPro:
            return 10.0
        case .localMetal:
            let dims = aspectRatio.localDimensions
            let areaFactor = Double(dims.width * dims.height) / (512.0 * 512.0)
            // Calibrated for 8 GB Apple Silicon Metal (~2.7s/step at 512x512 + ~4s model load/VAE)
            return max(6.0, 4.0 + Double(clampedSteps) * 2.7 * areaFactor)
        case .mcpServer:
            let dims = scaledDimensions(for: aspectRatio, base: mcpBaseResolution)
            let areaFactor = Double(dims.width * dims.height) / (256.0 * 256.0)
            // Calibrated against ARM64 CPU edge host (~9s load + ~15s/step at 256x256 scaled by pixel area)
            return max(15.0, 9.0 + Double(clampedSteps) * 15.0 * areaFactor)
        }
    }

    static func formatETA(elapsed: TimeInterval, estimatedTotal: TimeInterval) -> String {
        let e = max(0, Int(elapsed.rounded()))
        let total = max(1, Int(estimatedTotal.rounded()))
        let remaining = total - e
        if remaining > 2 {
            return "Elapsed \(formatDuration(e)) • Est. ~\(formatDuration(remaining)) left (~\(formatDuration(total)) total)"
        } else {
            return "Elapsed \(formatDuration(e)) • Finishing up…"
        }
    }

    private static func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let m = seconds / 60
        let s = seconds % 60
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }

    private static func scaledDimensions(for aspect: ImageAspectRatio, base: Int) -> (width: Int, height: Int) {
        let clampedBase = max(256, min(512, (base / 64) * 64))
        let scale = Double(clampedBase) / 512.0
        let raw = aspect.localDimensions
        let w = max(128, (Int((Double(raw.width) * scale).rounded()) / 64) * 64)
        let h = max(128, (Int((Double(raw.height) * scale).rounded()) / 64) * 64)
        return (w, h)
    }

    private static func saveGeneratedImageBytes(
        _ bytes: Data,
        ext: String,
        prompt: String,
        negativePrompt: String,
        backend: String,
        modelName: String,
        aspectRatio: ImageAspectRatio,
        store: MediaLibraryStore,
        sourceSessionID: UUID?
    ) throws -> MediaItem {
        let filename = "img-\(filenameTimestamp())-\(UUID().uuidString.prefix(6)).\(ext)"
        let outURL = store.directory.appendingPathComponent(filename)
        try bytes.write(to: outURL, options: .atomic)
        let dims = imagePixelSize(at: outURL) ?? aspectRatio.localDimensions
        let item = MediaItem(
            filename: filename,
            prompt: prompt,
            negativePrompt: negativePrompt,
            backend: backend,
            modelName: modelName,
            aspectRatio: aspectRatio.rawValue,
            width: dims.width,
            height: dims.height,
            createdAt: Date(),
            sourceSessionID: sourceSessionID
        )
        _ = store.addItem(item)
        return item
    }

    private static func imagePixelSize(at url: URL) -> (width: Int, height: Int)? {
        guard let img = NSImage(contentsOf: url),
              let rep = img.representations.first else {
            return nil
        }
        let w = rep.pixelsWide > 0 ? rep.pixelsWide : Int(img.size.width)
        let h = rep.pixelsHigh > 0 ? rep.pixelsHigh : Int(img.size.height)
        return (max(1, w), max(1, h))
    }

    private static func filenameTimestamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    private static func parseGoogleErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] as? [String: Any],
              let msg = err["message"] as? String else {
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return msg
    }
}

/// Shared `@MainActor` controller backing both the **Tools → Media → Manager** window and chat/sub-chat image generation agents.
@MainActor
final class MediaManagerViewModel: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var items: [MediaItem] = []
    @Published var selectedItemID: UUID? = nil
    @Published var searchQuery: String = ""
    @Published var promptText: String = ""
    @Published var negativePromptText: String = ""
    @Published var selectedBackend: ImageGenerationBackend = .localMetal
    @Published var selectedAspectRatio: ImageAspectRatio = .square
    @Published var localSteps: Double = 16
    @Published var selectedMCPServerID: UUID? = nil
    @Published var mcpSteps: Double = 6
    @Published var mcpResolution: Int = 256
    @Published var availableLocalModels: [URL] = []
    @Published var selectedLocalModelURL: URL? = nil
    @Published var isGenerating: Bool = false
    @Published var generationStartedAt: Date? = nil
    @Published var generationEstimatedSeconds: Double = 30.0
    @Published var statusMessage: String = ""
    @Published var errorMessage: String? = nil

    // Local image model downloads
    @Published var activeDownloadID: String? = nil
    @Published var downloadProgress: Double = 0
    @Published var downloadStatusText: String = ""

    var store: MediaLibraryStore
    var imageModelsDir: URL
    private let externalAPIs: ExternalAPISettingsStore
    private let mcpStore: MCPSettingsStore?
    private var downloadSession: URLSession?
    private var currentDownloadTask: URLSessionDownloadTask?
    private var currentDownloadModel: DownloadableImageModel?
    private var mediaChangeObserver: NSObjectProtocol?
    private var storageChangeObserver: NSObjectProtocol?
    private let usesSharedStorageDefaults: Bool

    var onAttachImageToChat: ((URL) -> Void)?

    init(
        store: MediaLibraryStore? = nil,
        imageModelsDir: URL? = nil,
        externalAPIs: ExternalAPISettingsStore,
        mcpStore: MCPSettingsStore? = nil
    ) {
        self.usesSharedStorageDefaults = (store == nil && imageModelsDir == nil)
        self.store = store ?? MediaLibraryStore.shared
        self.imageModelsDir = imageModelsDir ?? AIImageGenerator.defaultImageModelsDir()
        self.externalAPIs = externalAPIs
        self.mcpStore = mcpStore
        super.init()
        refreshLibrary()
        refreshLocalModels()
        selectedMCPServerID = mcpStore?.servers.first?.id
        if selectedLocalModelURL == nil && externalAPIs.hasKey(for: .gemini) {
            selectedBackend = .nanoBanana3
        }
        mediaChangeObserver = NotificationCenter.default.addObserver(
            forName: .localAIMediaLibraryDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLibrary()
            }
        }
        if usesSharedStorageDefaults {
            storageChangeObserver = NotificationCenter.default.addObserver(
                forName: .localAIStorageLocationsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadStorageLocations()
                }
            }
        }
    }

    func reloadStorageLocations() {
        store = MediaLibraryStore.shared
        imageModelsDir = AIImageGenerator.defaultImageModelsDir()
        refreshLibrary()
        refreshLocalModels()
    }

    deinit {
        if let obs = mediaChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = storageChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    var availableMCPServers: [MCPServerConfig] {
        mcpStore?.servers ?? []
    }

    func selectedMCPServer(fallback: MCPServerConfig? = nil) -> MCPServerConfig? {
        if let id = selectedMCPServerID, let found = availableMCPServers.first(where: { $0.id == id }) {
            return found
        }
        return fallback ?? availableMCPServers.first
    }

    var sdCLIAvailable: Bool {
        AIImageGenerator.findSDCLIBinary() != nil
    }

    var filteredItems: [MediaItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.prompt.lowercased().contains(q)
                || $0.modelName.lowercased().contains(q)
                || $0.backend.lowercased().contains(q)
                || $0.filename.lowercased().contains(q)
        }
    }

    var selectedItem: MediaItem? {
        if let id = selectedItemID, let found = items.first(where: { $0.id == id }) {
            return found
        }
        return filteredItems.first
    }

    func fileURL(for item: MediaItem) -> URL {
        store.fileURL(for: item)
    }

    func refreshLibrary() {
        items = store.loadItems()
        if selectedItemID == nil {
            selectedItemID = items.first?.id
        }
    }

    func refreshLocalModels() {
        availableLocalModels = AIImageGenerator.listLocalImageModels(in: imageModelsDir)
        if selectedLocalModelURL == nil || !(availableLocalModels.contains(selectedLocalModelURL!)) {
            selectedLocalModelURL = availableLocalModels.first
        }
        if let u = selectedLocalModelURL, u.lastPathComponent.lowercased().contains("turbo") {
            localSteps = 4
        }
    }

    func isLocalModelInstalled(_ model: DownloadableImageModel) -> Bool {
        FileManager.default.fileExists(atPath: imageModelsDir.appendingPathComponent(model.filename).path)
    }

    func generateFromUI() {
        let prompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isGenerating else { return }
        isGenerating = true
        errorMessage = nil
        let estSteps = (selectedBackend == .mcpServer) ? Int(mcpSteps) : Int(localSteps)
        generationStartedAt = Date()
        generationEstimatedSeconds = AIImageGenerator.estimateGenerationSeconds(
            backend: selectedBackend,
            aspectRatio: selectedAspectRatio,
            steps: estSteps,
            mcpBaseResolution: mcpResolution
        )
        statusMessage = "Creating image with \(selectedBackend.shortName)…"

        let backend = selectedBackend
        let aspect = selectedAspectRatio
        let neg = negativePromptText
        let localModel = selectedLocalModelURL
        let steps = Int(localSteps)
        let mcpServer = selectedMCPServer()
        let mcpStepCount = Int(mcpSteps)
        let mcpRes = mcpResolution

        Task {
            do {
                let item: MediaItem
                if backend.isCloud {
                    let key = externalAPIs.apiKey(for: .gemini)
                    let res = try await AIImageGenerator.generateWithNanoBanana(
                        prompt: prompt,
                        backend: backend,
                        aspectRatio: aspect,
                        apiKey: key,
                        store: store
                    )
                    item = res.item
                } else if backend == .mcpServer {
                    guard let server = mcpServer else {
                        throw NSError(domain: "MediaManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "No External MCP server configured. Add one in Settings (⌘,) → MCP Servers."])
                    }
                    item = try await AIImageGenerator.generateWithMCPServer(
                        server: server,
                        prompt: prompt,
                        negativePrompt: neg,
                        aspectRatio: aspect,
                        baseResolution: mcpRes,
                        steps: mcpStepCount,
                        store: store
                    )
                } else {
                    guard let modelURL = localModel else {
                        throw NSError(domain: "MediaManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "No local image model installed. Download Stable Diffusion 1.5 or SD-Turbo below."])
                    }
                    item = try await AIImageGenerator.generateLocallyWithMetal(
                        prompt: prompt,
                        negativePrompt: neg,
                        modelURL: modelURL,
                        aspectRatio: aspect,
                        stepsOverride: steps,
                        store: store
                    )
                }
                refreshLibrary()
                selectedItemID = item.id
                statusMessage = "Generated \(item.width)×\(item.height) with \(item.backend)"
            } catch {
                errorMessage = error.localizedDescription
                statusMessage = "Generation failed"
            }
            isGenerating = false
            generationStartedAt = nil
        }
    }

    /// Invoked by main conversation and sub-conversation agents via the `generate_image` tool.
    /// Supports explicit `nano_banana_3` / `local` / `mcp`, or `"auto"` (uses active MCP server if connected & capable, or Local Metal / Nano Banana 3).
    func generateForAgent(
        prompt: String,
        aspectRatioRaw: String?,
        backendHint: String?,
        sourceSessionID: UUID?,
        activeMCPServer: MCPServerConfig? = nil
    ) async throws -> (item: MediaItem, note: String) {
        refreshLocalModels()
        let aspect = ImageAspectRatio.parse(aspectRatioRaw)
        let requested = ImageGenerationBackend.fromAgentHint(backendHint)
        let geminiKey = externalAPIs.apiKey(for: .gemini)
        let localModel = selectedLocalModelURL ?? availableLocalModels.first

        // Explicit MCP Server request
        if requested == .mcpServer {
            guard let server = activeMCPServer ?? selectedMCPServer() else {
                throw NSError(domain: "AIImageGenerator", code: 404, userInfo: [NSLocalizedDescriptionKey: "No MCP Server configured. Add one in Settings (⌘,) → MCP Servers."])
            }
            let item = try await AIImageGenerator.generateWithMCPServer(
                server: server,
                prompt: prompt,
                aspectRatio: aspect,
                baseResolution: mcpResolution,
                steps: Int(mcpSteps),
                store: store,
                sourceSessionID: sourceSessionID
            )
            refreshLibrary()
            selectedItemID = item.id
            return (item, "Generated remotely on MCP Server \(server.name) (\(item.modelName))")
        }

        // Explicit local request
        if requested == .localMetal {
            guard let modelURL = localModel else {
                throw NSError(domain: "AIImageGenerator", code: 404, userInfo: [NSLocalizedDescriptionKey: "No local image model found in \(imageModelsDir.path). Download one in Tools → Media → Manager."])
            }
            let item = try await AIImageGenerator.generateLocallyWithMetal(
                prompt: prompt,
                modelURL: modelURL,
                aspectRatio: aspect,
                store: store,
                sourceSessionID: sourceSessionID
            )
            refreshLibrary()
            selectedItemID = item.id
            return (item, "Generated locally on Apple Silicon Metal (\(modelURL.lastPathComponent))")
        }

        // Explicit Nano Banana request
        if let cloudBackend = requested, cloudBackend.isCloud {
            do {
                let res = try await AIImageGenerator.generateWithNanoBanana(
                    prompt: prompt,
                    backend: cloudBackend,
                    aspectRatio: aspect,
                    apiKey: geminiKey,
                    store: store,
                    sourceSessionID: sourceSessionID
                )
                refreshLibrary()
                selectedItemID = res.item.id
                return (res.item, res.caption.isEmpty ? "Generated with \(cloudBackend.shortName)" : res.caption)
            } catch let err as NSError where err.code == 429 && localModel != nil && sdCLIAvailable {
                // Graceful fallback to local Metal if Nano Banana key hits 429 quota
                let item = try await AIImageGenerator.generateLocallyWithMetal(
                    prompt: prompt,
                    modelURL: localModel!,
                    aspectRatio: aspect,
                    store: store,
                    sourceSessionID: sourceSessionID
                )
                refreshLibrary()
                selectedItemID = item.id
                return (item, "Nano Banana quota reached (HTTP 429) — automatically generated locally on Metal (\(localModel!.lastPathComponent)).")
            }
        }

        // Auto mode: if actively chatting with an MCP server, try generating on that MCP server first; fall back cleanly if unsupported
        if let server = activeMCPServer {
            do {
                let item = try await AIImageGenerator.generateWithMCPServer(
                    server: server,
                    prompt: prompt,
                    aspectRatio: aspect,
                    baseResolution: mcpResolution,
                    steps: Int(mcpSteps),
                    store: store,
                    sourceSessionID: sourceSessionID
                )
                refreshLibrary()
                selectedItemID = item.id
                return (item, "Generated remotely on MCP Server \(server.name) (\(item.modelName))")
            } catch {
                // Fall through to Local Metal / Nano Banana if MCP server doesn't host sd-cli
            }
        }

        // Auto mode: prefer Local Metal if installed (fast, free, offline), or Nano Banana 3 if Gemini key is configured
        if let modelURL = localModel, sdCLIAvailable {
            let item = try await AIImageGenerator.generateLocallyWithMetal(
                prompt: prompt,
                modelURL: modelURL,
                aspectRatio: aspect,
                store: store,
                sourceSessionID: sourceSessionID
            )
            refreshLibrary()
            selectedItemID = item.id
            return (item, "Generated locally on Apple Silicon Metal (\(modelURL.lastPathComponent))")
        }

        if !geminiKey.isEmpty {
            let res = try await AIImageGenerator.generateWithNanoBanana(
                prompt: prompt,
                backend: .nanoBanana3,
                aspectRatio: aspect,
                apiKey: geminiKey,
                store: store,
                sourceSessionID: sourceSessionID
            )
            refreshLibrary()
            selectedItemID = res.item.id
            return (res.item, res.caption.isEmpty ? "Generated with Nano Banana 3" : res.caption)
        }

        throw NSError(
            domain: "AIImageGenerator",
            code: 404,
            userInfo: [NSLocalizedDescriptionKey: "No image backend ready. Download a local model in Tools → Media → Manager or add a Gemini API key for Nano Banana 3."]
        )
    }

    func deleteItem(_ item: MediaItem) {
        MediaImageCache.shared.evict(url: fileURL(for: item))
        items = store.deleteItem(id: item.id)
        if selectedItemID == item.id {
            selectedItemID = items.first?.id
        }
    }

    func openInDefaultApp(_ item: MediaItem) {
        NSWorkspace.shared.open(fileURL(for: item))
    }

    func copyImageToClipboard(_ item: MediaItem) {
        let url = fileURL(for: item)
        guard let img = NSImage(contentsOf: url) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([img])
        statusMessage = "Copied image to clipboard."
    }

    func openInFinder(_ item: MediaItem) {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL(for: item)])
    }

    func openMediaFolderInFinder() {
        try? store.ensureDirectory()
        NSWorkspace.shared.open(store.directory)
    }

    func attachToChat(_ item: MediaItem) {
        onAttachImageToChat?(fileURL(for: item))
        statusMessage = "Attached \(item.filename) to current chat."
    }

    func reusePrompt(_ item: MediaItem) {
        promptText = item.prompt
        negativePromptText = item.negativePrompt
        selectedAspectRatio = ImageAspectRatio.parse(item.aspectRatio)
    }

    // MARK: - Local Image Model Downloader

    func startDownload(_ model: DownloadableImageModel) {
        guard activeDownloadID == nil else { return }
        try? FileManager.default.createDirectory(at: imageModelsDir, withIntermediateDirectories: true)
        activeDownloadID = model.id
        currentDownloadModel = model
        downloadProgress = 0
        downloadStatusText = "Downloading \(model.name)…"

        let cfg = URLSessionConfiguration.default
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        downloadSession = session
        let task = session.downloadTask(with: model.url)
        currentDownloadTask = task
        task.resume()
    }

    func cancelDownload() {
        currentDownloadTask?.cancel()
        currentDownloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        activeDownloadID = nil
        currentDownloadModel = nil
        downloadStatusText = "Download cancelled."
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let frac = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
        let mbDone = Double(totalBytesWritten) / (1024 * 1024)
        let mbTotal = Double(totalBytesExpectedToWrite) / (1024 * 1024)
        Task { @MainActor in
            self.downloadProgress = frac
            if totalBytesExpectedToWrite > 0 {
                self.downloadStatusText = String(format: "%.0f / %.0f MB (%.0f%%)", mbDone, mbTotal, frac * 100)
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let tmpCopy = FileManager.default.temporaryDirectory.appendingPathComponent("imgdl-\(UUID().uuidString)")
        try? FileManager.default.moveItem(at: location, to: tmpCopy)
        Task { @MainActor in
            defer {
                self.activeDownloadID = nil
                self.currentDownloadTask = nil
                self.currentDownloadModel = nil
                self.downloadSession?.finishTasksAndInvalidate()
                self.downloadSession = nil
            }
            guard let model = self.currentDownloadModel else {
                try? FileManager.default.removeItem(at: tmpCopy)
                return
            }
            let dest = self.imageModelsDir.appendingPathComponent(model.filename)
            do {
                try FileManager.default.createDirectory(at: self.imageModelsDir, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: tmpCopy, to: dest)
                self.refreshLocalModels()
                self.selectedLocalModelURL = dest
                self.localSteps = Double(model.recommendedSteps)
                self.downloadStatusText = "Installed \(model.filename)"
            } catch {
                self.errorMessage = "Failed to save model: \(error.localizedDescription)"
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        Task { @MainActor in
            self.errorMessage = "Download failed: \(error.localizedDescription)"
            self.activeDownloadID = nil
            self.currentDownloadTask = nil
            self.currentDownloadModel = nil
        }
    }
}
