import AppKit
import Foundation
import PDFKit

/// Represents a user-attached file (text, code, PDF, or image) ready to send to any Local Metal or Cloud API model.
struct ChatAttachment: Identifiable, Equatable {
    enum Kind: Equatable {
        case text(String)
        case image(mimeType: String, base64: String, width: Int, height: Int)
        case binary(description: String)
    }

    let id: UUID
    let filename: String
    let fileExtension: String
    let byteCount: Int
    let originalPath: String
    let kind: Kind

    init(
        id: UUID = UUID(),
        filename: String,
        fileExtension: String,
        byteCount: Int,
        originalPath: String,
        kind: Kind
    ) {
        self.id = id
        self.filename = filename
        self.fileExtension = fileExtension
        self.byteCount = byteCount
        self.originalPath = originalPath
        self.kind = kind
    }

    var isImage: Bool {
        if case .image = kind { return true }
        return false
    }

    var iconName: String {
        switch kind {
        case .image: return "photo"
        case .text:
            let ext = fileExtension.lowercased()
            if ext == "pdf" { return "doc.richtext" }
            if ["swift", "py", "js", "ts", "c", "cpp", "h", "sh", "json", "html", "css", "yaml", "yml"].contains(ext) {
                return "chevron.left.forwardslash.chevron.right"
            }
            return "doc.text"
        case .binary:
            return "paperclip"
        }
    }

    var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }

    var summaryChip: String {
        switch kind {
        case .image(_, _, let w, let h):
            return "\(filename) (\(w)×\(h))"
        case .text, .binary:
            return "\(filename) (\(sizeLabel))"
        }
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp"]

    /// Loads any local file (image, PDF, code, or plain text) into a `ChatAttachment`.
    static func load(from url: URL) throws -> ChatAttachment {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let filename = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let byteCount = (attrs[.size] as? NSNumber)?.intValue ?? 0

        // 1. Images -> resize if huge (max 1600px) and JPEG-encode for fast multimodal Cloud API delivery
        if imageExtensions.contains(ext) {
            if let img = NSImage(contentsOf: url),
               let encoded = encodeImageForAPI(img) {
                return ChatAttachment(
                    filename: filename,
                    fileExtension: ext,
                    byteCount: byteCount,
                    originalPath: url.path,
                    kind: .image(
                        mimeType: encoded.mimeType,
                        base64: encoded.base64,
                        width: encoded.width,
                        height: encoded.height
                    )
                )
            }
            return ChatAttachment(
                filename: filename,
                fileExtension: ext,
                byteCount: byteCount,
                originalPath: url.path,
                kind: .binary(description: "Image file at \(url.path) (\(ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)))")
            )
        }

        // 2. PDF -> extract selectable text natively via PDFKit
        if ext == "pdf" {
            if let doc = PDFDocument(url: url) {
                var pages: [String] = []
                for idx in 0..<doc.pageCount {
                    if let pageText = doc.page(at: idx)?.string,
                       !pageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        pages.append("--- Page \(idx + 1) ---\n\(pageText)")
                    }
                }
                let combined = pages.joined(separator: "\n\n")
                if !combined.isEmpty {
                    return ChatAttachment(
                        filename: filename,
                        fileExtension: ext,
                        byteCount: byteCount,
                        originalPath: url.path,
                        kind: .text(combined)
                    )
                }
            }
            return ChatAttachment(
                filename: filename,
                fileExtension: ext,
                byteCount: byteCount,
                originalPath: url.path,
                kind: .binary(description: "Scanned/non-text PDF at \(url.path)")
            )
        }

        if ext == "docx" {
            let text = try DocumentText.extract(name: filename, data: Data(contentsOf: url))
            return ChatAttachment(filename: filename, fileExtension: ext, byteCount: byteCount, originalPath: url.path, kind: .text(text))
        }

        // 3. Text / Code / Markdown / JSON / CSV / Logs (read up to 512 KB)
        let data = try Data(contentsOf: url)
        let slice = data.count > 512_000 ? data.prefix(512_000) : data
        if let text = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1),
           !text.contains("\u{0000}") {
            return ChatAttachment(
                filename: filename,
                fileExtension: ext,
                byteCount: byteCount,
                originalPath: url.path,
                kind: .text(text)
            )
        }

        return ChatAttachment(
            filename: filename,
            fileExtension: ext,
            byteCount: byteCount,
            originalPath: url.path,
            kind: .binary(description: "Binary file \(filename) at \(url.path) (\(ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)))")
        )
    }

    /// Formats the user prompt + attached text/PDF/image context safely for either Local Metal or Cloud APIs.
    static func composeUserMessagePayload(
        userText: String,
        attachments: [ChatAttachment],
        isCloud: Bool
    ) -> [String: Any] {
        let maxCharsPerFile = isCloud ? 36_000 : 8_000
        var textBlocks: [String] = []
        var imagePayloads: [[String: Any]] = []

        for att in attachments {
            switch att.kind {
            case .text(let body):
                let clipped: String
                if body.count > maxCharsPerFile {
                    clipped = String(body.prefix(maxCharsPerFile)) + "\n... [truncated after \(maxCharsPerFile) chars]"
                } else {
                    clipped = body
                }
                let lang = ["pdf", "docx"].contains(att.fileExtension) ? "text" : att.fileExtension
                textBlocks.append("[Attached file: \(att.filename)]\n```\(lang)\n\(clipped)\n```")

            case .image(let mimeType, let base64, let w, let h):
                if isCloud {
                    imagePayloads.append([
                        "filename": att.filename,
                        "mime_type": mimeType,
                        "base64": base64
                    ])
                } else {
                    textBlocks.append("[Attached image: \(att.filename) (\(w)×\(h)) at \(att.originalPath) — Note: local text-only GGUF model cannot view image pixels directly; switch to Gemini, ChatGPT, or Claude for vision analysis.]")
                }

            case .binary(let desc):
                textBlocks.append("[Attached file: \(desc)]")
            }
        }

        let trimmedUser = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        var combinedText = textBlocks.joined(separator: "\n\n")
        if !trimmedUser.isEmpty {
            combinedText = combinedText.isEmpty ? trimmedUser : "\(combinedText)\n\n\(trimmedUser)"
        } else if !imagePayloads.isEmpty && combinedText.isEmpty {
            combinedText = "Please inspect the attached image(s)."
        }

        var msg: [String: Any] = [
            "role": "user",
            "content": combinedText
        ]
        if !imagePayloads.isEmpty {
            msg["image_attachments"] = imagePayloads
        }
        return msg
    }

    private static func encodeImageForAPI(_ image: NSImage, maxDimension: CGFloat = 1600) -> (mimeType: String, base64: String, width: Int, height: Int)? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let origW = CGFloat(cgImage.width)
        let origH = CGFloat(cgImage.height)
        guard origW > 0 && origH > 0 else { return nil }

        let scale = min(1.0, maxDimension / max(origW, origH))
        let targetW = max(1, Int((origW * scale).rounded()))
        let targetH = max(1, Int((origH * scale).rounded()))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetW,
            pixelsHigh: targetH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            NSImage(cgImage: cgImage, size: NSSize(width: targetW, height: targetH))
                .draw(in: NSRect(x: 0, y: 0, width: targetW, height: targetH))
        }
        NSGraphicsContext.restoreGraphicsState()

        if let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            return ("image/jpeg", jpegData.base64EncodedString(), targetW, targetH)
        }
        if let pngData = rep.representation(using: .png, properties: [:]) {
            return ("image/png", pngData.base64EncodedString(), targetW, targetH)
        }
        return nil
    }
}
