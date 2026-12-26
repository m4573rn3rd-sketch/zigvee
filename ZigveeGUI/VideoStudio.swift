import AppKit
import AVFoundation
import AVKit
import CoreImage
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Video Studio Models, Presets & Settings

enum VideoModelKind: String, CaseIterable, Identifiable, Codable {
    // Local Apple Silicon Metal (100% Native Swift AVFoundation + CoreImage)
    case localMetalStoryboard = "local-metal-storyboard"
    case localImageToVideo = "local-image-to-video"

    // Cloud APIs (Google Veo via Gemini API, OpenAI Sora via OpenAI API)
    case googleVeo31 = "veo-3.1-generate-preview"
    case googleVeo30 = "veo-3.0-generate-001"
    case googleVeo20 = "veo-2.0-generate-001"
    case openAISora2 = "sora-2"
    case openAISora2Pro = "sora-2-pro"

    // Remote LAN / External MCP Server
    case mcpVideoServer = "mcp-video-server"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .localMetalStoryboard: return "Zigvee Metal Storyboard (Local Swift)"
        case .localImageToVideo: return "Image-to-Video Animator (Local Swift)"
        case .googleVeo31: return "Google Veo 3.1 Preview (Gemini Cloud)"
        case .googleVeo30: return "Google Veo 3.0 (Gemini Cloud)"
        case .googleVeo20: return "Google Veo 2.0 (Gemini Cloud)"
        case .openAISora2: return "OpenAI Sora 2 (OpenAI Cloud)"
        case .openAISora2Pro: return "OpenAI Sora 2 Pro (OpenAI Cloud)"
        case .mcpVideoServer: return "External MCP Video Server"
        }
    }

    var shortName: String {
        switch self {
        case .localMetalStoryboard: return "Metal Storyboard"
        case .localImageToVideo: return "Image-to-Video"
        case .googleVeo31: return "Google Veo 3.1"
        case .googleVeo30: return "Google Veo 3.0"
        case .googleVeo20: return "Google Veo 2.0"
        case .openAISora2: return "OpenAI Sora 2"
        case .openAISora2Pro: return "OpenAI Sora 2 Pro"
        case .mcpVideoServer: return "MCP Video"
        }
    }

    var subtitle: String {
        switch self {
        case .localMetalStoryboard: return "100% offline Swift Metal multi-scene AI storyboard & Music Studio muxing • 3–60s"
        case .localImageToVideo: return "100% offline Swift Metal camera motion from any Picture Studio image • 2–60s"
        case .googleVeo31: return "Flagship Google Veo 3.1 video + audio via Gemini API • 4–8s"
        case .googleVeo30: return "Google Veo 3.0 cinematic text/image-to-video via Gemini API • 4–8s"
        case .googleVeo20: return "Google Veo 2.0 text/image-to-video via Gemini API • 5–8s"
        case .openAISora2: return "OpenAI Sora 2 video generation via OpenAI API • 4–12s"
        case .openAISora2Pro: return "OpenAI Sora 2 Pro high-resolution video via OpenAI API • 4–12s"
        case .mcpVideoServer: return "Offload video rendering to a configured remote MCP server"
        }
    }

    var isLocal: Bool {
        self == .localMetalStoryboard || self == .localImageToVideo
    }

    var isGoogleVeo: Bool {
        self == .googleVeo31 || self == .googleVeo30 || self == .googleVeo20
    }

    var isOpenAISora: Bool {
        self == .openAISora2 || self == .openAISora2Pro
    }

    var minDurationSeconds: Double {
        switch self {
        case .localImageToVideo: return 2
        case .localMetalStoryboard: return 3
        case .googleVeo20: return 5
        default: return 4
        }
    }

    var maxDurationSeconds: Double {
        switch self {
        case .localMetalStoryboard, .localImageToVideo, .mcpVideoServer: return 60
        case .googleVeo31, .googleVeo30, .googleVeo20: return 8
        case .openAISora2, .openAISora2Pro: return 12
        }
    }

    var durationPresets: [Double] {
        switch self {
        case .localMetalStoryboard, .localImageToVideo: return [4, 8, 12, 20, 30, 60]
        case .googleVeo31, .googleVeo30: return [4, 6, 8]
        case .googleVeo20: return [5, 6, 8]
        case .openAISora2, .openAISora2Pro: return [4, 8, 12]
        case .mcpVideoServer: return [4, 8, 15, 30]
        }
    }

    static var localModels: [VideoModelKind] {
        [.localMetalStoryboard, .localImageToVideo]
    }

    static var cloudModels: [VideoModelKind] {
        [.googleVeo31, .googleVeo30, .googleVeo20, .openAISora2, .openAISora2Pro, .mcpVideoServer]
    }
}

enum VideoAspectRatio: String, CaseIterable, Identifiable, Codable {
    case landscape16x9 = "16:9"
    case portrait9x16 = "9:16"
    case square1x1 = "1:1"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .landscape16x9: return "16:9 Landscape"
        case .portrait9x16: return "9:16 Vertical"
        case .square1x1: return "1:1 Square"
        }
    }

    func pixelSize(resolution: VideoResolution) -> (width: Int, height: Int) {
        let base = resolution == .hd1080 ? 1080 : 720
        switch self {
        case .landscape16x9:
            return resolution == .hd1080 ? (1920, 1080) : (1280, 720)
        case .portrait9x16:
            return resolution == .hd1080 ? (1080, 1920) : (720, 1280)
        case .square1x1:
            return (base, base)
        }
    }
}

enum VideoResolution: String, CaseIterable, Identifiable, Codable {
    case hd720 = "720p"
    case hd1080 = "1080p"

    var id: String { rawValue }
    var label: String { rawValue }
}

enum VideoMotionStyle: String, CaseIterable, Identifiable, Codable {
    case kenBurnsZoomIn = "zoom_in"
    case kenBurnsZoomOut = "zoom_out"
    case cinematicPanRight = "pan_right"
    case cinematicPanLeft = "pan_left"
    case orbitalDrift = "orbit"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .kenBurnsZoomIn: return "Cinematic Zoom In"
        case .kenBurnsZoomOut: return "Slow Zoom Out"
        case .cinematicPanRight: return "Pan Left → Right"
        case .cinematicPanLeft: return "Pan Right → Left"
        case .orbitalDrift: return "Smooth Drift & Tilt"
        }
    }
}

struct VideoScenePreset: Identifiable {
    let id: String
    let name: String
    let prompt: String
    let aspectRatio: VideoAspectRatio
    let motion: VideoMotionStyle
    let durationSeconds: Double
}

struct VideoItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var fileName: String
    var createdAt: Date = Date()
    var durationSeconds: Double
    var width: Int
    var height: Int
    var fps: Int
    var aspectRatio: String
    var prompt: String
    var modelName: String
    var hasAudioTrack: Bool = false
    var isFavorite: Bool = false
    var generationSeconds: Double = 0
}

struct VideoGenerationProgress: Sendable {
    var stage: String
    var fraction: Double
    var detail: String
}

struct VideoGenerationResult: Sendable {
    var outputURL: URL
    var durationSeconds: Double
    var width: Int
    var height: Int
    var fps: Int
    var hasAudio: Bool
    var elapsedSeconds: Double
}

// MARK: - Video Library Store (~/Documents/Zigvee/videos)

final class VideoLibraryStore {
    let directory: URL
    let databaseURL: URL
    private let indexURL: URL
    private let database: ZigveeDatabase?

    init(directory: URL? = nil, databaseURL: URL? = nil) {
        let defaultBase = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Zigvee/videos").standardizedFileURL
        let base = (directory ?? defaultBase).standardizedFileURL
        self.directory = base
        self.indexURL = base.appendingPathComponent("video_library.json")
        let resolvedDB: URL
        if let databaseURL {
            resolvedDB = databaseURL.standardizedFileURL
        } else if base == defaultBase {
            resolvedDB = ZigveeDatabase.defaultDatabaseURL
        } else {
            resolvedDB = base.appendingPathComponent("zigvee.db")
        }
        self.databaseURL = resolvedDB
        self.database = try? ZigveeDatabase.shared(at: resolvedDB)
    }

    func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func fileURL(for item: VideoItem) -> URL {
        directory.appendingPathComponent(item.fileName)
    }

    func loadVideos() -> [VideoItem] {
        if let db = database {
            let rows = db.listMediaItems(kind: "macos_video")
            if !rows.isEmpty || db.getKV(namespace: "macos", key: "video_library_migrated") == "true" {
                let decoder = JSONDecoder()
                let items: [VideoItem] = rows.compactMap { row in
                    guard let meta = row["metadataJSON"] as? String,
                          let data = meta.data(using: .utf8) else { return nil }
                    return try? decoder.decode(VideoItem.self, from: data)
                }
                return items
                    .filter { FileManager.default.fileExists(atPath: fileURL(for: $0).path) }
                    .sorted { $0.createdAt > $1.createdAt }
            }
        }
        // One-time migration from legacy video_library.json
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([VideoItem].self, from: data) else {
            return []
        }
        let filtered = decoded
            .filter { FileManager.default.fileExists(atPath: fileURL(for: $0).path) }
            .sorted { $0.createdAt > $1.createdAt }
        saveVideos(filtered)
        return filtered
    }

    func saveVideos(_ items: [VideoItem]) {
        if let db = database {
            let enc = JSONEncoder()
            let iso = ISO8601DateFormatter()
            let rows: [(id: String, kind: String, title: String, prompt: String, model: String, filePath: String, metadataJSON: String, favorite: Bool, createdAt: String)] = items.compactMap { v in
                guard let data = try? enc.encode(v),
                      let json = String(data: data, encoding: .utf8) else { return nil }
                return (
                    id: v.id.uuidString,
                    kind: "macos_video",
                    title: v.title,
                    prompt: v.prompt,
                    model: v.modelName,
                    filePath: v.fileName,
                    metadataJSON: json,
                    favorite: false,
                    createdAt: iso.string(from: v.createdAt)
                )
            }
            try? db.replaceMediaItems(rows, forKind: "macos_video")
            try? db.setKV(namespace: "macos", key: "video_library_migrated", json: "true")
            return
        }
        ensureDirectory()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(items) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }
}

// MARK: - Native Swift Apple Silicon Metal Video Renderer (AVAssetWriter + CoreImage + Audio Muxing)

enum NativeSwiftVideoRenderer {
    struct Request: Sendable {
        var prompt: String
        var titleOverlay: String
        var durationSeconds: Double
        var fps: Int
        var aspectRatio: VideoAspectRatio
        var resolution: VideoResolution
        var motion: VideoMotionStyle
        var sourceImageURLs: [URL]
        var soundtrackURL: URL?
        var outputName: String
        var outputDirectory: URL
    }

    static func renderVideo(
        request: Request,
        onProgress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> VideoGenerationResult {
        try await Task.detached(priority: .userInitiated) {
            let startTime = Date()
            let (width, height) = request.aspectRatio.pixelSize(resolution: request.resolution)
            let fps = max(24, min(60, request.fps))
            let durationSec = max(2.0, min(60.0, request.durationSeconds))
            let totalFrames = max(fps * 2, Int(round(durationSec * Double(fps))))

            onProgress(VideoGenerationProgress(stage: "Preparing Scenes", fraction: 0.05, detail: "Loading keyframes & Metal CoreImage context…"))

            // Load user/Picture Studio images, or synthesize rich procedural scenes from prompt seed
            var sceneImages: [CIImage] = []
            for imgURL in request.sourceImageURLs {
                if let ci = CIImage(contentsOf: imgURL) {
                    sceneImages.append(ci)
                }
            }
            if sceneImages.isEmpty {
                let sceneCount = durationSec >= 12 ? 3 : (durationSec >= 6 ? 2 : 1)
                for idx in 0..<sceneCount {
                    sceneImages.append(makeProceduralScene(
                        prompt: request.prompt,
                        titleOverlay: idx == 0 ? request.titleOverlay : "",
                        sceneIndex: idx,
                        width: width,
                        height: height
                    ))
                }
            }

            try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
            let baseName = AceStepMLXEngine.sanitizeOutputName(request.outputName.isEmpty ? "zigvee-video" : request.outputName)
            let finalURL = AceStepMLXEngine.uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: "mp4")
            let rawVideoURL: URL
            if request.soundtrackURL != nil {
                rawVideoURL = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-vid-raw-\(UUID().uuidString).mp4")
            } else {
                rawVideoURL = finalURL
            }
            defer {
                if request.soundtrackURL != nil {
                    try? FileManager.default.removeItem(at: rawVideoURL)
                }
            }

            if FileManager.default.fileExists(atPath: rawVideoURL.path) {
                try FileManager.default.removeItem(at: rawVideoURL)
            }

            let writer = try AVAssetWriter(outputURL: rawVideoURL, fileType: .mp4)
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: width >= 1920 ? 10_000_000 : 5_500_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = false

            let pixelAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: pixelAttrs)
            guard writer.canAdd(input) else {
                throw NSError(domain: "NativeSwiftVideoRenderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to configure H.264 video writer."])
            }
            writer.add(input)
            writer.startWriting()
            writer.startSession(atSourceTime: .zero)

            let ciContext = CIContext(options: [.useSoftwareRenderer: false])
            let targetRect = CGRect(x: 0, y: 0, width: width, height: height)
            let colorSpace = CGColorSpaceCreateDeviceRGB()

            // Pre-fit each scene image to cover targetRect with overscan margin for smooth pan/zoom
            let fittedScenes: [CIImage] = sceneImages.map { src in
                fitAspectFill(src, to: CGSize(width: CGFloat(width) * 1.24, height: CGFloat(height) * 1.24))
            }

            let framesPerScene = max(1, totalFrames / max(1, fittedScenes.count))
            let crossfadeFrames = min(Int(Double(fps) * 0.75), max(1, framesPerScene / 4))

            for frameIdx in 0..<totalFrames {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }

                let sceneIdx = min(fittedScenes.count - 1, frameIdx / framesPerScene)
                let localFrame = frameIdx - sceneIdx * framesPerScene
                let sceneProgress = Double(localFrame) / Double(max(1, framesPerScene - 1))

                var frameImg = applyCameraMotion(
                    fittedScenes[sceneIdx],
                    targetSize: CGSize(width: width, height: height),
                    progress: sceneProgress,
                    motion: request.motion
                )

                // Smooth crossfade into next scene
                if sceneIdx + 1 < fittedScenes.count && localFrame >= framesPerScene - crossfadeFrames {
                    let blendT = Float(localFrame - (framesPerScene - crossfadeFrames)) / Float(max(1, crossfadeFrames))
                    let nextImg = applyCameraMotion(
                        fittedScenes[sceneIdx + 1],
                        targetSize: CGSize(width: width, height: height),
                        progress: 0.0,
                        motion: request.motion
                    )
                    if let dissolve = CIFilter(name: "CIDissolveTransition") {
                        dissolve.setValue(frameImg, forKey: kCIInputImageKey)
                        dissolve.setValue(nextImg, forKey: kCIInputTargetImageKey)
                        dissolve.setValue(NSNumber(value: blendT), forKey: kCIInputTimeKey)
                        if let out = dissolve.outputImage {
                            frameImg = out.cropped(to: targetRect)
                        }
                    }
                }

                guard let pool = adaptor.pixelBufferPool else {
                    throw NSError(domain: "NativeSwiftVideoRenderer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Pixel buffer pool unavailable."])
                }
                var pb: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
                guard let pixelBuffer = pb else {
                    throw NSError(domain: "NativeSwiftVideoRenderer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate CVPixelBuffer."])
                }

                ciContext.render(frameImg, to: pixelBuffer, bounds: targetRect, colorSpace: colorSpace)
                let pts = CMTime(value: CMTimeValue(frameIdx), timescale: CMTimeScale(fps))
                if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
                    throw writer.error ?? NSError(domain: "NativeSwiftVideoRenderer", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to append video frame \(frameIdx)."])
                }

                if frameIdx % max(1, fps / 2) == 0 || frameIdx == totalFrames - 1 {
                    let frac = 0.10 + 0.76 * Double(frameIdx + 1) / Double(totalFrames)
                    onProgress(VideoGenerationProgress(
                        stage: "Rendering Metal H.264 Video",
                        fraction: frac,
                        detail: "Frame \(frameIdx + 1) of \(totalFrames) (\(width)×\(height) @ \(fps)fps)…"
                    ))
                }
            }

            input.markAsFinished()
            await writer.finishWriting()
            if writer.status != .completed {
                throw writer.error ?? NSError(domain: "NativeSwiftVideoRenderer", code: 5, userInfo: [NSLocalizedDescriptionKey: "Video writer failed with status \(writer.status.rawValue)."])
            }

            var hasAudio = false
            if let audioURL = request.soundtrackURL, FileManager.default.fileExists(atPath: audioURL.path) {
                onProgress(VideoGenerationProgress(stage: "Muxing Soundtrack", fraction: 0.92, detail: "Combining Music Studio audio with video…"))
                try await muxAudioTrack(videoURL: rawVideoURL, audioURL: audioURL, outputURL: finalURL)
                hasAudio = true
            }

            onProgress(VideoGenerationProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
            return VideoGenerationResult(
                outputURL: finalURL,
                durationSeconds: durationSec,
                width: width,
                height: height,
                fps: fps,
                hasAudio: hasAudio,
                elapsedSeconds: Date().timeIntervalSince(startTime)
            )
        }.value
    }

    private static func fitAspectFill(_ image: CIImage, to targetSize: CGSize) -> CIImage {
        let ext = image.extent
        guard ext.width > 0 && ext.height > 0 else { return image }
        let scale = max(targetSize.width / ext.width, targetSize.height / ext.height)
        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let newW = ext.width * scale
        let newH = ext.height * scale
        let cropX = (newW - targetSize.width) / 2.0
        let cropY = (newH - targetSize.height) / 2.0
        return scaled
            .cropped(to: CGRect(x: cropX, y: cropY, width: targetSize.width, height: targetSize.height))
            .transformed(by: CGAffineTransform(translationX: -cropX, y: -cropY))
    }

    private static func applyCameraMotion(
        _ overscanImage: CIImage,
        targetSize: CGSize,
        progress tRaw: Double,
        motion: VideoMotionStyle
    ) -> CIImage {
        // Smooth ease-in-out
        let t = 0.5 - 0.5 * cos(tRaw * .pi)
        let ext = overscanImage.extent
        let w = targetSize.width
        let h = targetSize.height

        let scale: CGFloat
        var dx: CGFloat = 0
        var dy: CGFloat = 0

        switch motion {
        case .kenBurnsZoomIn:
            scale = CGFloat(1.0 + 0.14 * t)
        case .kenBurnsZoomOut:
            scale = CGFloat(1.14 - 0.14 * t)
        case .cinematicPanRight:
            scale = 1.04
            dx = CGFloat(-0.08 + 0.16 * t) * w
        case .cinematicPanLeft:
            scale = 1.04
            dx = CGFloat(0.08 - 0.16 * t) * w
        case .orbitalDrift:
            scale = CGFloat(1.04 + 0.08 * sin(tRaw * .pi))
            dx = CGFloat(0.05 * cos(tRaw * .pi * 2.0)) * w
            dy = CGFloat(0.03 * sin(tRaw * .pi * 2.0)) * h
        }

        let cx = ext.midX
        let cy = ext.midY
        let transform = CGAffineTransform(translationX: -cx, y: -cy)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: w / 2.0 + dx, y: h / 2.0 + dy))

        return overscanImage
            .transformed(by: transform)
            .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    private static func makeProceduralScene(
        prompt: String,
        titleOverlay: String,
        sceneIndex: Int,
        width: Int,
        height: Int
    ) -> CIImage {
        // Deterministic rich cinematic color palette seeded from prompt + sceneIndex
        var h: UInt64 = 14695981039346656037
        for b in "\(prompt)#\(sceneIndex)".utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        let hue1 = CGFloat((h % 360)) / 360.0
        let hue2 = CGFloat(((h >> 12) % 360)) / 360.0
        let hue3 = CGFloat(((h >> 24) % 360)) / 360.0

        let size = NSSize(width: width, height: height)
        let img = NSImage(size: size)
        img.lockFocus()
        defer { img.unlockFocus() }

        let c1 = NSColor(calibratedHue: hue1, saturation: 0.72, brightness: 0.22, alpha: 1.0)
        let c2 = NSColor(calibratedHue: hue2, saturation: 0.78, brightness: 0.42, alpha: 1.0)
        let grad = NSGradient(starting: c1, ending: c2)
        grad?.draw(in: NSRect(origin: .zero, size: size), angle: CGFloat(35 + sceneIndex * 40))

        // Glowing atmospheric orbs
        for i in 0..<5 {
            let ox = CGFloat(((h >> (i * 7)) % 1000)) / 1000.0 * size.width
            let oy = CGFloat(((h >> (i * 11 + 3)) % 1000)) / 1000.0 * size.height
            let r = size.width * CGFloat(0.14 + Double(i) * 0.04)
            let orbColor = NSColor(calibratedHue: (hue3 + CGFloat(i) * 0.08).truncatingRemainder(dividingBy: 1.0), saturation: 0.85, brightness: 0.9, alpha: 0.24)
            let orbGrad = NSGradient(starting: orbColor, ending: orbColor.withAlphaComponent(0.0))
            orbGrad?.draw(in: NSBezierPath(ovalIn: NSRect(x: ox - r, y: oy - r, width: r * 2, height: r * 2)), relativeCenterPosition: .zero)
        }

        // Subtle horizon grid lines
        NSColor.white.withAlphaComponent(0.08).setStroke()
        for row in 0..<8 {
            let y = size.height * CGFloat(row) / 14.0
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 0, y: y))
            path.line(to: NSPoint(x: size.width, y: y))
            path.lineWidth = 1.0
            path.stroke()
        }

        // Optional clean lower-third title caption
        let captionText = titleOverlay.trimmingCharacters(in: .whitespacesAndNewlines)
        if !captionText.isEmpty {
            let fontSize = max(24, CGFloat(height) * 0.045)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.92)
            ]
            let str = NSAttributedString(string: captionText, attributes: attrs)
            let strSize = str.size()
            let drawPt = NSPoint(x: (size.width - strSize.width) / 2.0, y: size.height * 0.14)
            str.draw(at: drawPt)
        }

        if let tiff = img.tiffRepresentation, let ci = CIImage(data: tiff) {
            return ci
        }
        return CIImage(color: CIColor(red: 0.08, green: 0.12, blue: 0.24)).cropped(to: CGRect(origin: .zero, size: size))
    }

    private static func muxAudioTrack(videoURL: URL, audioURL: URL, outputURL: URL) async throws {
        let comp = AVMutableComposition()
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)

        let videoDuration = try await videoAsset.load(.duration)
        if let vTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
           let compV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compV.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: vTrack, at: .zero)
        }

        let audioDuration = try await audioAsset.load(.duration)
        if let aTrack = try await audioAsset.loadTracks(withMediaType: .audio).first,
           let compA = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let clipDur = CMTimeMinimum(videoDuration, audioDuration)
            try compA.insertTimeRange(CMTimeRange(start: .zero, duration: clipDur), of: aTrack, at: .zero)
        }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "NativeSwiftVideoRenderer", code: 10, userInfo: [NSLocalizedDescriptionKey: "Unable to create MP4 audio mux session."])
        }
        export.outputURL = outputURL
        export.outputFileType = .mp4
        await export.export()
        if let err = export.error {
            throw err
        }
        guard export.status == .completed else {
            throw NSError(domain: "NativeSwiftVideoRenderer", code: 11, userInfo: [NSLocalizedDescriptionKey: "MP4 audio mux failed (status \(export.status.rawValue))."])
        }
    }
}

// MARK: - Cloud Engine: Google Veo (Gemini API v1beta predictLongRunning)

enum GoogleVeoVideoClient {
    static func generateVideo(
        modelID: String,
        apiKey: String,
        prompt: String,
        durationSeconds: Double,
        aspectRatio: VideoAspectRatio,
        resolution: VideoResolution,
        referenceImageURL: URL?,
        outputName: String,
        outputDirectory: URL,
        onProgress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> VideoGenerationResult {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw NSError(domain: "GoogleVeoVideoClient", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "Google Gemini API key not configured. Add it in Settings (⌘,) to use \(modelID)."
            ])
        }

        let startTime = Date()
        onProgress(VideoGenerationProgress(stage: "Submitting to Google \(modelID)", fraction: 0.08, detail: "Starting Veo long-running generation…"))

        guard let startURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelID):predictLongRunning") else {
            throw NSError(domain: "GoogleVeoVideoClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid Veo URL."])
        }

        var instance: [String: Any] = ["prompt": prompt]
        if let refURL = referenceImageURL, let imgData = try? Data(contentsOf: refURL) {
            let mime = refURL.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg"
            instance["image"] = [
                "bytesBase64Encoded": imgData.base64EncodedString(),
                "mimeType": mime
            ]
        }

        let clampedSec = max(4, min(8, Int(round(durationSeconds))))
        let body: [String: Any] = [
            "instances": [instance],
            "parameters": [
                "sampleCount": 1,
                "aspectRatio": aspectRatio == .square1x1 ? "16:9" : aspectRatio.rawValue,
                "resolution": resolution.rawValue,
                "durationSeconds": clampedSec
            ]
        ]

        var req = URLRequest(url: startURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.timeoutInterval = 120
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (startData, startResp) = try await URLSession.shared.data(for: req)
        guard let http = startResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let msg = String(data: startData, encoding: .utf8) ?? "HTTP error"
            throw NSError(domain: "GoogleVeoVideoClient", code: (startResp as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [
                NSLocalizedDescriptionKey: "Google Veo API error: \(msg.prefix(400))"
            ])
        }
        guard let startJSON = try JSONSerialization.jsonObject(with: startData) as? [String: Any],
              let opName = startJSON["name"] as? String else {
            throw NSError(domain: "GoogleVeoVideoClient", code: 502, userInfo: [NSLocalizedDescriptionKey: "Google Veo did not return an operation name."])
        }

        // Poll LRO until done
        guard let pollURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(opName)") else {
            throw NSError(domain: "GoogleVeoVideoClient", code: 502, userInfo: [NSLocalizedDescriptionKey: "Invalid Veo poll URL: \(opName)"])
        }

        var videoURI: String?
        for attempt in 1...90 {
            try Task.checkCancellation()
            let frac = min(0.85, 0.14 + Double(attempt) * 0.015)
            onProgress(VideoGenerationProgress(
                stage: "Rendering in Cloud (\(modelID))",
                fraction: frac,
                detail: "Polling Veo operation (check \(attempt))…"
            ))
            try await Task.sleep(nanoseconds: 5_000_000_000)

            var pollReq = URLRequest(url: pollURL)
            pollReq.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            pollReq.timeoutInterval = 60
            let (pollData, _) = try await URLSession.shared.data(for: pollReq)
            guard let pollJSON = try JSONSerialization.jsonObject(with: pollData) as? [String: Any] else { continue }
            if let errObj = pollJSON["error"] as? [String: Any], let msg = errObj["message"] as? String {
                throw NSError(domain: "GoogleVeoVideoClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Veo generation failed: \(msg)"])
            }
            if (pollJSON["done"] as? Bool) == true {
                if let respObj = pollJSON["response"] as? [String: Any],
                   let genResp = respObj["generateVideoResponse"] as? [String: Any],
                   let samples = genResp["generatedSamples"] as? [[String: Any]],
                   let first = samples.first,
                   let vid = first["video"] as? [String: Any],
                   let uri = vid["uri"] as? String {
                    videoURI = uri
                }
                break
            }
        }

        guard let dlString = videoURI, let dlURL = URL(string: dlString) else {
            throw NSError(domain: "GoogleVeoVideoClient", code: 504, userInfo: [NSLocalizedDescriptionKey: "Google Veo finished without returning a video download URI."])
        }

        onProgress(VideoGenerationProgress(stage: "Downloading MP4", fraction: 0.92, detail: "Saving Veo video to library…"))
        var dlReq = URLRequest(url: dlURL)
        dlReq.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        dlReq.timeoutInterval = 180
        let (mp4Data, _) = try await URLSession.shared.data(for: dlReq)

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let baseName = AceStepMLXEngine.sanitizeOutputName(outputName.isEmpty ? "veo-video" : outputName)
        let finalURL = AceStepMLXEngine.uniqueOutputURL(in: outputDirectory, baseName: baseName, ext: "mp4")
        try mp4Data.write(to: finalURL, options: .atomic)

        let asset = AVURLAsset(url: finalURL)
        let dur = (try? await asset.load(.duration).seconds) ?? durationSeconds
        let (w, h) = aspectRatio.pixelSize(resolution: resolution)
        onProgress(VideoGenerationProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
        return VideoGenerationResult(
            outputURL: finalURL,
            durationSeconds: dur.isFinite && dur > 0 ? dur : durationSeconds,
            width: w,
            height: h,
            fps: 24,
            hasAudio: true,
            elapsedSeconds: Date().timeIntervalSince(startTime)
        )
    }
}

// MARK: - Cloud Engine: OpenAI Sora (/v1/videos)

enum OpenAISoraVideoClient {
    static func generateVideo(
        modelID: String,
        apiKey: String,
        prompt: String,
        durationSeconds: Double,
        aspectRatio: VideoAspectRatio,
        resolution: VideoResolution,
        outputName: String,
        outputDirectory: URL,
        onProgress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> VideoGenerationResult {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw NSError(domain: "OpenAISoraVideoClient", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "OpenAI API key not configured. Add it in Settings (⌘,) to use \(modelID)."
            ])
        }

        let startTime = Date()
        let (w, h) = aspectRatio.pixelSize(resolution: resolution)
        onProgress(VideoGenerationProgress(stage: "Submitting to OpenAI \(modelID)", fraction: 0.08, detail: "Creating Sora video job…"))

        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/videos")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 120
        let secChoice: Int = durationSeconds <= 5 ? 4 : (durationSeconds <= 10 ? 8 : 12)
        let payload: [String: Any] = [
            "model": modelID,
            "prompt": prompt,
            "seconds": "\(secChoice)",
            "size": "\(w)x\(h)"
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (startData, startResp) = try await URLSession.shared.data(for: req)
        guard let http = startResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let msg = String(data: startData, encoding: .utf8) ?? "HTTP error"
            throw NSError(domain: "OpenAISoraVideoClient", code: (startResp as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [
                NSLocalizedDescriptionKey: "OpenAI Sora API error: \(msg.prefix(400))"
            ])
        }
        guard let startJSON = try JSONSerialization.jsonObject(with: startData) as? [String: Any],
              let jobID = startJSON["id"] as? String else {
            throw NSError(domain: "OpenAISoraVideoClient", code: 502, userInfo: [NSLocalizedDescriptionKey: "OpenAI Sora did not return a job ID."])
        }

        let statusURL = URL(string: "https://api.openai.com/v1/videos/\(jobID)")!
        for attempt in 1...90 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 5_000_000_000)
            var pollReq = URLRequest(url: statusURL)
            pollReq.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let (pollData, _) = try await URLSession.shared.data(for: pollReq)
            guard let json = try JSONSerialization.jsonObject(with: pollData) as? [String: Any] else { continue }
            let st = (json["status"] as? String) ?? ""
            let pct = (json["progress"] as? Double) ?? min(85.0, Double(attempt) * 2.0)
            onProgress(VideoGenerationProgress(
                stage: "Rendering in Cloud (\(modelID))",
                fraction: max(0.15, min(0.90, pct / 100.0)),
                detail: "Status: \(st.isEmpty ? "processing" : st)…"
            ))
            if st == "completed" { break }
            if st == "failed" {
                let errMsg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "Sora job failed"
                throw NSError(domain: "OpenAISoraVideoClient", code: 500, userInfo: [NSLocalizedDescriptionKey: errMsg])
            }
        }

        onProgress(VideoGenerationProgress(stage: "Downloading MP4", fraction: 0.94, detail: "Saving Sora video…"))
        var dlReq = URLRequest(url: URL(string: "https://api.openai.com/v1/videos/\(jobID)/content")!)
        dlReq.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        dlReq.timeoutInterval = 180
        let (mp4Data, _) = try await URLSession.shared.data(for: dlReq)

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let baseName = AceStepMLXEngine.sanitizeOutputName(outputName.isEmpty ? "sora-video" : outputName)
        let finalURL = AceStepMLXEngine.uniqueOutputURL(in: outputDirectory, baseName: baseName, ext: "mp4")
        try mp4Data.write(to: finalURL, options: .atomic)

        let asset = AVURLAsset(url: finalURL)
        let dur = (try? await asset.load(.duration).seconds) ?? Double(secChoice)
        onProgress(VideoGenerationProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
        return VideoGenerationResult(
            outputURL: finalURL,
            durationSeconds: dur.isFinite && dur > 0 ? dur : Double(secChoice),
            width: w,
            height: h,
            fps: 24,
            hasAudio: true,
            elapsedSeconds: Date().timeIntervalSince(startTime)
        )
    }
}

// MARK: - Remote Engine: External MCP Video Server

enum MCPVideoClient {
    static func generateVideo(
        server: MCPServerConfig,
        prompt: String,
        durationSeconds: Double,
        aspectRatio: VideoAspectRatio,
        resolution: VideoResolution,
        outputName: String,
        outputDirectory: URL,
        onProgress: @escaping @Sendable (VideoGenerationProgress) -> Void
    ) async throws -> VideoGenerationResult {
        let startTime = Date()
        let base = server.url.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/mcp", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/v1/video/generations") else {
            throw NSError(domain: "MCPVideoClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP server URL."])
        }

        onProgress(VideoGenerationProgress(stage: "Sending to \(server.name)", fraction: 0.20, detail: "Requesting \(Int(round(durationSeconds)))s video from MCP server…"))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !server.apiKey.isEmpty {
            req.setValue("Bearer \(server.apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.timeoutInterval = 360
        let (w, h) = aspectRatio.pixelSize(resolution: resolution)
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "prompt": prompt,
            "duration": Int(round(durationSeconds)),
            "aspect_ratio": aspectRatio.rawValue,
            "width": w,
            "height": h
        ])

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "MCP error"
            throw NSError(domain: "MCPVideoClient", code: (resp as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [
                NSLocalizedDescriptionKey: "MCP Video Server error: \(msg.prefix(300))"
            ])
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let b64 = (json["b64_video"] as? String) ?? ((json["data"] as? [[String: Any]])?.first?["b64_video"] as? String),
              let raw = Data(base64Encoded: b64) else {
            throw NSError(domain: "MCPVideoClient", code: 502, userInfo: [NSLocalizedDescriptionKey: "MCP Video Server returned no base64 video payload."])
        }

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let baseName = AceStepMLXEngine.sanitizeOutputName(outputName.isEmpty ? "mcp-video" : outputName)
        let finalURL = AceStepMLXEngine.uniqueOutputURL(in: outputDirectory, baseName: baseName, ext: "mp4")
        try raw.write(to: finalURL, options: .atomic)

        let asset = AVURLAsset(url: finalURL)
        let dur = (try? await asset.load(.duration).seconds) ?? durationSeconds
        onProgress(VideoGenerationProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
        return VideoGenerationResult(
            outputURL: finalURL,
            durationSeconds: dur.isFinite && dur > 0 ? dur : durationSeconds,
            width: w,
            height: h,
            fps: 24,
            hasAudio: false,
            elapsedSeconds: Date().timeIntervalSince(startTime)
        )
    }
}

// MARK: - Video Studio ViewModel

@MainActor
final class VideoStudioViewModel: ObservableObject {
    static let presets: [VideoScenePreset] = [
        VideoScenePreset(
            id: "zigvee-trailer",
            name: "Zigvee Launch",
            prompt: "Futuristic electric-blue neural studio, glowing Apple Silicon glass wave, sleek dark titanium aesthetic, dramatic volumetric rim lighting, smooth cinematic camera push-in",
            aspectRatio: .landscape16x9,
            motion: .kenBurnsZoomIn,
            durationSeconds: 8
        ),
        VideoScenePreset(
            id: "cyberpunk-drone",
            name: "Neon Flyover",
            prompt: "Aerial drone flyover of a rain-slicked neon cybernetic skyline at midnight, vibrant magenta and cyan reflections, atmospheric fog, smooth tracking shot",
            aspectRatio: .landscape16x9,
            motion: .cinematicPanRight,
            durationSeconds: 8
        ),
        VideoScenePreset(
            id: "vertical-reel",
            name: "9:16 Social Reel",
            prompt: "Dynamic golden hour mountain ridge with glowing clouds drifting past alpine peaks, crisp 4K nature cinematography, smooth upward drift",
            aspectRatio: .portrait9x16,
            motion: .orbitalDrift,
            durationSeconds: 6
        ),
        VideoScenePreset(
            id: "album-visualizer",
            name: "Album Visualizer",
            prompt: "Hypnotic cosmic nebula swirling with iridescent indigo and amber plasma waves, seamless loopable music video backdrop",
            aspectRatio: .square1x1,
            motion: .kenBurnsZoomOut,
            durationSeconds: 12
        )
    ]

    @Published var selectedModel: VideoModelKind = .localMetalStoryboard {
        didSet {
            guard oldValue != selectedModel else { return }
            durationSeconds = max(selectedModel.minDurationSeconds, min(selectedModel.maxDurationSeconds, durationSeconds))
            refreshReadiness()
        }
    }
    @Published var selectedMCPServerID: UUID? = nil

    @Published var prompt: String = VideoStudioViewModel.presets[0].prompt
    @Published var titleOverlay: String = "Zigvee"
    @Published var durationSeconds: Double = 8.0
    @Published var aspectRatio: VideoAspectRatio = .landscape16x9
    @Published var resolution: VideoResolution = .hd720
    @Published var fps: Int = 30
    @Published var motionStyle: VideoMotionStyle = .kenBurnsZoomIn
    @Published var outputName: String = ""

    @Published var referenceImageURLs: [URL] = []
    @Published var selectedSoundtrackURL: URL? = nil

    // Library & Playback
    @Published var videos: [VideoItem] = []
    @Published var selectedVideoID: UUID? = nil
    @Published var searchQuery: String = ""
    @Published var favoritesOnly: Bool = false
    @Published var activePlayer: AVPlayer? = nil

    // Runtime
    @Published var isGenerating: Bool = false
    @Published var progressStage: String = ""
    @Published var progressFraction: Double = 0
    @Published var progressDetail: String = ""
    @Published var statusError: String? = nil
    @Published var isReady: Bool = true
    @Published var readinessLabel: String = "Metal Ready"

    let store: VideoLibraryStore
    let externalAPIs: ExternalAPISettingsStore
    let mcpStore: MCPSettingsStore
    let musicStore: MusicLibraryStore
    let pictureStore: MediaLibraryStore
    private var generationTask: Task<Void, Never>?

    init(
        store: VideoLibraryStore = VideoLibraryStore(),
        externalAPIs: ExternalAPISettingsStore? = nil,
        mcpStore: MCPSettingsStore? = nil,
        musicStore: MusicLibraryStore = MusicLibraryStore(),
        pictureStore: MediaLibraryStore? = nil
    ) {
        self.store = store
        self.externalAPIs = externalAPIs ?? ExternalAPISettingsStore()
        self.mcpStore = mcpStore ?? MCPSettingsStore()
        self.musicStore = musicStore
        self.pictureStore = pictureStore ?? MediaLibraryStore(directory: StorageLocations.directory(for: .generatedMedia))
        self.videos = store.loadVideos()
        self.selectedMCPServerID = self.mcpStore.servers.first?.id
        if let first = self.videos.first {
            selectVideo(first)
        }
        refreshReadiness()
    }

    var filteredVideos: [VideoItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return videos.filter { item in
            if favoritesOnly && !item.isFavorite { return false }
            if q.isEmpty { return true }
            return item.title.lowercased().contains(q)
                || item.prompt.lowercased().contains(q)
                || item.modelName.lowercased().contains(q)
        }
    }

    var availableMusicTracks: [MusicTrackItem] {
        musicStore.loadTracks()
    }

    var availablePictures: [MediaItem] {
        pictureStore.loadItems()
    }

    func isModelReady(_ kind: VideoModelKind) -> Bool {
        switch kind {
        case .localMetalStoryboard, .localImageToVideo:
            return true
        case .googleVeo31, .googleVeo30, .googleVeo20:
            return externalAPIs.hasKey(for: .gemini)
        case .openAISora2, .openAISora2Pro:
            return externalAPIs.hasKey(for: .openai)
        case .mcpVideoServer:
            return !mcpStore.servers.isEmpty
        }
    }

    func refreshReadiness() {
        switch selectedModel {
        case .localMetalStoryboard, .localImageToVideo:
            isReady = true
            readinessLabel = "Metal Ready"
        case .googleVeo31, .googleVeo30, .googleVeo20:
            isReady = externalAPIs.hasKey(for: .gemini)
            readinessLabel = isReady ? "Gemini Ready" : "API Key Needed"
        case .openAISora2, .openAISora2Pro:
            isReady = externalAPIs.hasKey(for: .openai)
            readinessLabel = isReady ? "OpenAI Ready" : "API Key Needed"
        case .mcpVideoServer:
            if selectedMCPServerID == nil { selectedMCPServerID = mcpStore.servers.first?.id }
            isReady = !mcpStore.servers.isEmpty
            readinessLabel = isReady ? "MCP Ready" : "No MCP Server"
        }
    }

    func applyPreset(_ preset: VideoScenePreset) {
        prompt = preset.prompt
        aspectRatio = preset.aspectRatio
        motionStyle = preset.motion
        durationSeconds = max(selectedModel.minDurationSeconds, min(selectedModel.maxDurationSeconds, preset.durationSeconds))
    }

    func selectVideo(_ item: VideoItem) {
        selectedVideoID = item.id
        let url = store.fileURL(for: item)
        activePlayer?.pause()
        activePlayer = AVPlayer(url: url)
    }

    func pickImagesPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .webP]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            referenceImageURLs.append(contentsOf: panel.urls)
        }
    }

    func pickSoundtrackPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Audio, .wav, .mp3, .audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            selectedSoundtrackURL = panel.url
        }
    }

    func generate() {
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrompt.isEmpty || !referenceImageURLs.isEmpty else {
            statusError = "Enter a video prompt or pick at least one image."
            return
        }
        refreshReadiness()
        guard isReady else {
            statusError = "\(selectedModel.shortName) requires configuration in Settings (⌘,)."
            return
        }

        statusError = nil
        isGenerating = true
        progressStage = "Starting \(selectedModel.shortName)…"
        progressFraction = 0.03
        progressDetail = selectedModel.isLocal ? "Initializing Apple Silicon Metal encoder" : "Preparing cloud request"

        let chosenModel = selectedModel
        let clampedDur = max(chosenModel.minDurationSeconds, min(chosenModel.maxDurationSeconds, durationSeconds))
        let aspect = aspectRatio
        let res = resolution
        let fpsVal = fps
        let motion = motionStyle
        let imgs = referenceImageURLs
        let audio = selectedSoundtrackURL
        let titleText = titleOverlay
        let outName = outputName
        let outDir = store.directory
        let geminiKey = externalAPIs.apiKey(for: .gemini)
        let openAIKey = externalAPIs.apiKey(for: .openai)
        let chosenMCP = mcpStore.servers.first(where: { $0.id == selectedMCPServerID }) ?? mcpStore.servers.first

        generationTask = Task { [weak self] in
            guard let self else { return }
            let progressCB: @Sendable (VideoGenerationProgress) -> Void = { [weak self] prog in
                Task { @MainActor in
                    self?.progressStage = prog.stage
                    self?.progressFraction = prog.fraction
                    self?.progressDetail = prog.detail
                }
            }
            do {
                let result: VideoGenerationResult
                switch chosenModel {
                case .localMetalStoryboard, .localImageToVideo:
                    let req = NativeSwiftVideoRenderer.Request(
                        prompt: cleanPrompt,
                        titleOverlay: titleText,
                        durationSeconds: clampedDur,
                        fps: fpsVal,
                        aspectRatio: aspect,
                        resolution: res,
                        motion: motion,
                        sourceImageURLs: imgs,
                        soundtrackURL: audio,
                        outputName: outName,
                        outputDirectory: outDir
                    )
                    result = try await NativeSwiftVideoRenderer.renderVideo(request: req, onProgress: progressCB)
                case .googleVeo31, .googleVeo30, .googleVeo20:
                    result = try await GoogleVeoVideoClient.generateVideo(
                        modelID: chosenModel.rawValue,
                        apiKey: geminiKey,
                        prompt: cleanPrompt,
                        durationSeconds: clampedDur,
                        aspectRatio: aspect,
                        resolution: res,
                        referenceImageURL: imgs.first,
                        outputName: outName,
                        outputDirectory: outDir,
                        onProgress: progressCB
                    )
                case .openAISora2, .openAISora2Pro:
                    result = try await OpenAISoraVideoClient.generateVideo(
                        modelID: chosenModel.rawValue,
                        apiKey: openAIKey,
                        prompt: cleanPrompt,
                        durationSeconds: clampedDur,
                        aspectRatio: aspect,
                        resolution: res,
                        outputName: outName,
                        outputDirectory: outDir,
                        onProgress: progressCB
                    )
                case .mcpVideoServer:
                    guard let srv = chosenMCP else {
                        throw NSError(domain: "MCPVideoClient", code: 404, userInfo: [NSLocalizedDescriptionKey: "No MCP server configured."])
                    }
                    result = try await MCPVideoClient.generateVideo(
                        server: srv,
                        prompt: cleanPrompt,
                        durationSeconds: clampedDur,
                        aspectRatio: aspect,
                        resolution: res,
                        outputName: outName,
                        outputDirectory: outDir,
                        onProgress: progressCB
                    )
                }

                let item = VideoItem(
                    title: result.outputURL.deletingPathExtension().lastPathComponent,
                    fileName: result.outputURL.lastPathComponent,
                    createdAt: Date(),
                    durationSeconds: result.durationSeconds,
                    width: result.width,
                    height: result.height,
                    fps: result.fps,
                    aspectRatio: aspect.rawValue,
                    prompt: cleanPrompt,
                    modelName: chosenModel.shortName,
                    hasAudioTrack: result.hasAudio,
                    isFavorite: false,
                    generationSeconds: result.elapsedSeconds
                )
                self.videos.insert(item, at: 0)
                self.store.saveVideos(self.videos)
                self.isGenerating = false
                self.progressFraction = 1.0
                self.progressDetail = String(format: "Rendered in %.1fs", result.elapsedSeconds)
                self.selectVideo(item)
                self.activePlayer?.play()
            } catch is CancellationError {
                self.isGenerating = false
                self.progressStage = "Cancelled"
                self.progressDetail = "Video generation stopped."
            } catch {
                self.isGenerating = false
                self.statusError = error.localizedDescription
            }
        }
    }

    func stopGeneration() {
        generationTask?.cancel()
        generationTask = nil
    }

    func toggleFavorite(_ item: VideoItem) {
        guard let idx = videos.firstIndex(where: { $0.id == item.id }) else { return }
        videos[idx].isFavorite.toggle()
        store.saveVideos(videos)
    }

    func renameVideo(_ item: VideoItem, newTitle: String) {
        let clean = AceStepMLXEngine.sanitizeOutputName(newTitle)
        guard !clean.isEmpty, let idx = videos.firstIndex(where: { $0.id == item.id }) else { return }
        let oldURL = store.fileURL(for: item)
        let ext = oldURL.pathExtension
        let newFile = "\(clean).\(ext)"
        let newURL = store.directory.appendingPathComponent(newFile)
        if oldURL != newURL, !FileManager.default.fileExists(atPath: newURL.path) {
            try? FileManager.default.moveItem(at: oldURL, to: newURL)
            videos[idx].fileName = newFile
        }
        videos[idx].title = clean
        store.saveVideos(videos)
    }

    func deleteVideo(_ item: VideoItem) {
        if selectedVideoID == item.id {
            activePlayer?.pause()
            activePlayer = nil
            selectedVideoID = nil
        }
        try? FileManager.default.removeItem(at: store.fileURL(for: item))
        videos.removeAll { $0.id == item.id }
        store.saveVideos(videos)
    }

    func exportCopy(of item: VideoItem) {
        let src = store.fileURL(for: item)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.fileName
        if panel.runModal() == .OK, let dst = panel.url {
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.copyItem(at: src, to: dst)
        }
    }
}

// MARK: - SwiftUI Video Studio Window

struct VideoStudioWindowView: View {
    @ObservedObject var viewModel: VideoStudioViewModel
    @State private var renamingVideo: VideoItem? = nil
    @State private var renameDraft: String = ""

    var body: some View {
        HSplitView {
            leftComposerPanel
                .frame(minWidth: 380, idealWidth: 440, maxWidth: 540)
            rightLibraryPanel
                .frame(minWidth: 440, maxWidth: .infinity)
        }
        .frame(minWidth: 920, minHeight: 640)
        .alert("Rename Video", isPresented: Binding(
            get: { renamingVideo != nil },
            set: { if !$0 { renamingVideo = nil } }
        )) {
            TextField("Video title", text: $renameDraft)
            Button("Save") {
                if let v = renamingVideo {
                    viewModel.renameVideo(v, newTitle: renameDraft)
                }
                renamingVideo = nil
            }
            Button("Cancel", role: .cancel) { renamingVideo = nil }
        }
        .onAppear {
            viewModel.refreshReadiness()
        }
    }

    private var leftComposerPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Header
                HStack {
                    Image(systemName: "film.stack")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Zigvee Video Studio")
                            .font(.headline)
                        Text(viewModel.selectedModel.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(viewModel.isReady ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(viewModel.readinessLabel)
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((viewModel.isReady ? Color.green : Color.orange).opacity(0.15))
                    .clipShape(Capsule())
                }

                // Video Model Selector
                GroupBox("Video Model") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Model", selection: $viewModel.selectedModel) {
                            Section("Local Apple Silicon Metal (100% Swift)") {
                                ForEach(VideoModelKind.localModels) { kind in
                                    Text("● \(kind.displayName)").tag(kind)
                                }
                            }
                            Section("Cloud & Remote") {
                                ForEach(VideoModelKind.cloudModels) { kind in
                                    Text("\(viewModel.isModelReady(kind) ? "● " : "○ ")\(kind.displayName)").tag(kind)
                                }
                            }
                        }
                        .labelsHidden()

                        if viewModel.selectedModel == .mcpVideoServer {
                            if viewModel.mcpStore.servers.isEmpty {
                                Text("Add an external MCP server in Settings (⌘,).")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            } else {
                                Picker("MCP Server", selection: $viewModel.selectedMCPServerID) {
                                    ForEach(viewModel.mcpStore.servers) { srv in
                                        Text("\(srv.name) (\(srv.url))").tag(Optional(srv.id))
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(4)
                }

                // Video Length Controls
                GroupBox("Video Length") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Duration:").font(.caption.weight(.semibold))
                            Text("\(Int(viewModel.durationSeconds.rounded()))s")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15))
                                .clipShape(Capsule())
                            Spacer()
                            Stepper(
                                "",
                                value: $viewModel.durationSeconds,
                                in: viewModel.selectedModel.minDurationSeconds...viewModel.selectedModel.maxDurationSeconds,
                                step: 1
                            )
                            .labelsHidden()
                            .controlSize(.small)
                        }

                        Slider(
                            value: $viewModel.durationSeconds,
                            in: viewModel.selectedModel.minDurationSeconds...viewModel.selectedModel.maxDurationSeconds,
                            step: 1
                        )

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(viewModel.selectedModel.durationPresets, id: \.self) { sec in
                                    let sel = abs(viewModel.durationSeconds - sec) < 0.5
                                    Button("\(Int(sec))s") { viewModel.durationSeconds = sec }
                                        .buttonStyle(.bordered)
                                        .tint(sel ? .accentColor : .secondary)
                                        .controlSize(.mini)
                                }
                            }
                        }
                    }
                    .padding(4)
                }

                // Scene Presets
                VStack(alignment: .leading, spacing: 6) {
                    Text("Quick Scene Presets")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(VideoStudioViewModel.presets) { preset in
                                Button(preset.name) { viewModel.applyPreset(preset) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                }

                // Prompt
                VStack(alignment: .leading, spacing: 5) {
                    Text("Video Prompt / Storyboard Description")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $viewModel.prompt)
                        .font(.callout)
                        .frame(height: 76)
                        .padding(4)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
                }

                // Reference Images (Picture Studio integration) & Soundtrack (Music Studio integration)
                GroupBox("Picture Studio Frames & Music Studio Soundtrack") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Button {
                                viewModel.pickImagesPanel()
                            } label: {
                                Label("Add Image(s)…", systemImage: "photo.badge.plus")
                            }
                            .controlSize(.small)

                            Menu {
                                let pics = viewModel.availablePictures
                                if pics.isEmpty {
                                    Text("No Picture Studio images yet")
                                } else {
                                    ForEach(pics.prefix(15)) { item in
                                        Button(item.filename) {
                                            viewModel.referenceImageURLs.append(viewModel.pictureStore.fileURL(for: item))
                                        }
                                    }
                                }
                            } label: {
                                Label("From Picture Studio", systemImage: "photo.stack")
                            }
                            .controlSize(.small)

                            if !viewModel.referenceImageURLs.isEmpty {
                                Button("Clear") { viewModel.referenceImageURLs.removeAll() }
                                    .buttonStyle(.link)
                                    .font(.caption2)
                            }
                        }

                        if !viewModel.referenceImageURLs.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(viewModel.referenceImageURLs, id: \.self) { url in
                                        HStack(spacing: 4) {
                                            Image(systemName: "photo").font(.caption2)
                                            Text(url.lastPathComponent).font(.caption2).lineLimit(1)
                                            Button {
                                                viewModel.referenceImageURLs.removeAll { $0 == url }
                                            } label: {
                                                Image(systemName: "xmark.circle.fill").font(.caption2)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.accentColor.opacity(0.14))
                                        .clipShape(Capsule())
                                    }
                                }
                            }
                        }

                        if viewModel.selectedModel.isLocal {
                            Divider()
                            HStack(spacing: 8) {
                                Button {
                                    viewModel.pickSoundtrackPanel()
                                } label: {
                                    Label(viewModel.selectedSoundtrackURL?.lastPathComponent ?? "Attach Soundtrack…", systemImage: "music.note")
                                        .lineLimit(1)
                                }
                                .controlSize(.small)

                                Menu {
                                    let songs = viewModel.availableMusicTracks
                                    if songs.isEmpty {
                                        Text("No Music Studio songs yet")
                                    } else {
                                        ForEach(songs.prefix(15)) { song in
                                            Button(song.title) {
                                                viewModel.selectedSoundtrackURL = viewModel.musicStore.fileURL(for: song)
                                            }
                                        }
                                    }
                                } label: {
                                    Label("From Music Studio", systemImage: "music.note.list")
                                }
                                .controlSize(.small)

                                if viewModel.selectedSoundtrackURL != nil {
                                    Button("Remove") { viewModel.selectedSoundtrackURL = nil }
                                        .buttonStyle(.link)
                                        .font(.caption2)
                                }
                            }
                        }
                    }
                    .padding(4)
                }

                // Format & Motion Parameters
                GroupBox("Video Format & Camera Motion") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Aspect Ratio").font(.caption2).foregroundStyle(.secondary)
                                Picker("Aspect", selection: $viewModel.aspectRatio) {
                                    ForEach(VideoAspectRatio.allCases) { ar in
                                        Text(ar.label).tag(ar)
                                    }
                                }
                                .labelsHidden()
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Resolution").font(.caption2).foregroundStyle(.secondary)
                                Picker("Resolution", selection: $viewModel.resolution) {
                                    ForEach(VideoResolution.allCases) { r in
                                        Text(r.label).tag(r)
                                    }
                                }
                                .labelsHidden()
                            }
                        }

                        if viewModel.selectedModel.isLocal {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Camera Motion").font(.caption2).foregroundStyle(.secondary)
                                    Picker("Motion", selection: $viewModel.motionStyle) {
                                        ForEach(VideoMotionStyle.allCases) { m in
                                            Text(m.label).tag(m)
                                        }
                                    }
                                    .labelsHidden()
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Frame Rate").font(.caption2).foregroundStyle(.secondary)
                                    Picker("FPS", selection: $viewModel.fps) {
                                        Text("24 fps").tag(24)
                                        Text("30 fps").tag(30)
                                        Text("60 fps").tag(60)
                                    }
                                    .labelsHidden()
                                }
                            }

                            TextField("Optional title overlay (e.g. Zigvee)", text: $viewModel.titleOverlay)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                        }

                        TextField("Output filename (optional, e.g. Zigvee_Promo)", text: $viewModel.outputName)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                    }
                    .padding(4)
                }

                if viewModel.isGenerating {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(viewModel.progressStage).font(.caption.weight(.semibold))
                            Spacer()
                            Text("\(Int(viewModel.progressFraction * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: viewModel.progressFraction)
                        Text(viewModel.progressDetail).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                if let err = viewModel.statusError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                if viewModel.isGenerating {
                    Button(role: .destructive) {
                        viewModel.stopGeneration()
                    } label: {
                        Label("Stop Video Render", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)
                } else {
                    Button {
                        viewModel.generate()
                    } label: {
                        Label("Generate Video with \(viewModel.selectedModel.shortName)", systemImage: "film.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!viewModel.isReady)
                }
            }
            .padding(16)
        }
    }

    private var rightLibraryPanel: some View {
        VStack(spacing: 0) {
            // Native AVKit Video Player Preview
            ZStack {
                Color.black.opacity(0.92)
                if let player = viewModel.activePlayer {
                    VideoPlayer(player: player)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "play.rectangle.on.rectangle")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.45))
                        Text("Video Preview Deck")
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.75))
                        Text("Render a video on the left or select one below to play.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
            }
            .frame(height: 290)

            Divider()

            // Search & Folder Bar
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search videos, prompts, or models…", text: $viewModel.searchQuery)
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))

                Toggle(isOn: $viewModel.favoritesOnly) {
                    Label("Favorites", systemImage: viewModel.favoritesOnly ? "star.fill" : "star")
                }
                .toggleStyle(.button)
                .controlSize(.small)

                Button {
                    viewModel.store.ensureDirectory()
                    NSWorkspace.shared.open(viewModel.store.directory)
                } label: {
                    Label("Folder", systemImage: "folder")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if viewModel.filteredVideos.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film")
                        .font(.system(size: 36))
                        .foregroundStyle(.tertiary)
                    Text("No videos yet")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("Pick local Metal Storyboard, Image-to-Video (using Picture Studio frames + Music Studio soundtracks), Google Veo, OpenAI Sora, or an MCP server.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(viewModel.filteredVideos) { item in
                        videoRow(item)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func videoRow(_ item: VideoItem) -> some View {
        let isSelected = viewModel.selectedVideoID == item.id
        return HStack(spacing: 10) {
            Button {
                viewModel.selectVideo(item)
                viewModel.activePlayer?.play()
            } label: {
                Image(systemName: "play.fill")
                    .frame(width: 26, height: 26)
                    .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.16))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text("\(item.width)×\(item.height)")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                    Text(item.modelName)
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.14))
                        .foregroundStyle(.secondary)
                        .clipShape(Capsule())
                }
                Text("\(Int(item.durationSeconds.rounded()))s • \(item.fps)fps • \(item.aspectRatio)\(item.hasAudioTrack ? " • Audio" : "")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(item.prompt)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                viewModel.toggleFavorite(item)
            } label: {
                Image(systemName: item.isFavorite ? "star.fill" : "star")
                    .foregroundStyle(item.isFavorite ? .yellow : .secondary)
            }
            .buttonStyle(.plain)

            Menu {
                Button("Open in QuickTime Player") {
                    NSWorkspace.shared.open(viewModel.store.fileURL(for: item))
                }
                Button("Rename…") {
                    renameDraft = item.title
                    renamingVideo = item
                }
                Button("Save Copy…") { viewModel.exportCopy(of: item) }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([viewModel.store.fileURL(for: item)])
                }
                Divider()
                Button("Delete", role: .destructive) { viewModel.deleteVideo(item) }
            } label: {
                Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            NSWorkspace.shared.open(viewModel.store.fileURL(for: item))
        }
    }
}
