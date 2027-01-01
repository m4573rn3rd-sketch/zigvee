import Foundation

/// Writes simple PDFs (chats and flyers) in pure Swift, with the fonts every PDF reader has built in.
/// Those fonts cover Western European text only; other characters are counted in `missing` and shown as "?".
final class PDFWriter {
    enum Face: String { case regular = "F1", bold = "F2", mono = "F3" }
    struct Color {
        var r: Double, g: Double, b: Double
        static let black = Color(r: 0.1, g: 0.1, b: 0.12), gray = Color(r: 0.42, g: 0.44, b: 0.5), white = Color(r: 1, g: 1, b: 1)
        init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }
        /// "#2F80ED", or nil.
        init?(hex: String) {
            let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            guard digits.count == 6, let value = Int(digits, radix: 16) else { return nil }
            self.init(r: Double(value >> 16 & 255) / 255, g: Double(value >> 8 & 255) / 255, b: Double(value & 255) / 255)
        }
    }

    let width: Double
    let height: Double
    let margin = 54.0
    private(set) var missing = 0
    private var pages: [String] = []
    private var images: [(data: Data, width: Int, height: Int, gray: Bool)] = []
    private var y = 0.0

    init(letter: Bool = PDFWriter.usesLetter) {
        (width, height) = letter ? (612, 792) : (595, 842)
        newPage()
    }

    static var usesLetter: Bool { ["US", "CA", "MX", "PH"].contains(Locale.current.region?.identifier ?? "US") }

    func newPage() { pages.append(""); y = height - margin }
    private func draw(_ operators: String) { pages[pages.count - 1] += operators + "\n" }
    private static func f(_ value: Double) -> String { String(format: "%.2f", value) }

    // MARK: Text

    private static let regularWidths: [Int] = [278, 278, 355, 556, 556, 889, 667, 191, 333, 333, 389, 584, 278, 333, 278, 278] + [Int](repeating: 556, count: 10)
        + [278, 278, 584, 584, 584, 556, 1015, 667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778, 667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556, 333]
        + [556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500, 222, 833, 556, 556, 556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584]
    private static let boldWidths: [Int] = [278, 333, 474, 556, 556, 889, 722, 238, 333, 333, 389, 584, 278, 333, 278, 278] + [Int](repeating: 556, count: 10)
        + [333, 333, 584, 584, 584, 611, 975, 722, 722, 722, 722, 667, 611, 778, 722, 278, 556, 722, 611, 833, 722, 778, 667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 333, 278, 333, 584, 556, 333]
        + [556, 611, 556, 611, 556, 333, 611, 611, 278, 278, 556, 278, 889, 611, 611, 611, 611, 389, 556, 333, 611, 556, 778, 556, 556, 500, 389, 280, 389, 584]

    private func encode(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        for character in text.replacingOccurrences(of: "\t", with: "    ") {
            if let ascii = character.asciiValue { if ascii >= 32 { out.append(ascii) }; continue }
            if let data = String(character).data(using: .windowsCP1252), data.count == 1 { out.append(data[data.startIndex]); continue }
            if let plain = ["→": "->", "←": "<-", "≤": "<=", "≥": ">=", "✓": "v", "−": "-", "\u{202F}": " ", "\u{2009}": " ", "\u{2011}": "-"][character] { out += Array(plain.utf8); continue }
            missing += 1
            out.append(63)
        }
        return out
    }

    static func measure(_ bytes: [UInt8], face: Face, size: Double) -> Double {
        if face == .mono { return Double(bytes.count) * 0.6 * size }
        let table = face == .bold ? boldWidths : regularWidths
        return bytes.reduce(0.0) { $0 + Double((32...126).contains($1) ? table[Int($1) - 32] : 580) } / 1000 * size
    }

    /// Breaks text at spaces so every line fits; very long words are split.
    private func wrap(_ text: String, face: Face, size: Double, width limit: Double) -> [[UInt8]] {
        var lines: [[UInt8]] = []
        for paragraph in text.components(separatedBy: "\n") {
            var line: [UInt8] = []
            for word in encode(paragraph).split(separator: 32, omittingEmptySubsequences: false).map(Array.init) {
                let joined = line.isEmpty ? word : line + [32] + word
                if Self.measure(joined, face: face, size: size) <= limit { line = joined; continue }
                if !line.isEmpty { lines.append(line) }
                line = []
                for byte in word {
                    if !line.isEmpty, Self.measure(line + [byte], face: face, size: size) > limit { lines.append(line); line = [] }
                    line.append(byte)
                }
            }
            lines.append(line)
        }
        return lines
    }

    private func place(_ bytes: [UInt8], face: Face, size: Double, color: Color, x: Double, y: Double) {
        var escaped = ""
        for byte in bytes { escaped += byte == 40 || byte == 41 || byte == 92 || byte < 32 || byte > 126 ? String(format: "\\%03o", Int(byte)) : String(UnicodeScalar(byte)) }
        draw("BT /\(face.rawValue) \(Self.f(size)) Tf \(Self.f(color.r)) \(Self.f(color.g)) \(Self.f(color.b)) rg \(Self.f(x)) \(Self.f(y)) Td (\(escaped)) Tj ET")
    }

    func text(_ text: String, face: Face = .regular, size: Double = 11, color: Color = .black, centered: Bool = false, indent: Double = 0, after: Double = 6) {
        let limit = width - margin * 2 - indent
        for line in wrap(text, face: face, size: size, width: limit) {
            if y - size * 1.35 < margin { newPage() }
            y -= size * 1.35
            let x = centered ? (width - Self.measure(line, face: face, size: size)) / 2 : margin + indent
            if !line.isEmpty { place(line, face: face, size: size, color: color, x: x, y: y) }
        }
        y -= after
    }

    func space(_ points: Double) { y -= points }
    func rectangle(x: Double, y: Double, width: Double, height: Double, color: Color) {
        draw("\(Self.f(color.r)) \(Self.f(color.g)) \(Self.f(color.b)) rg \(Self.f(x)) \(Self.f(y)) \(Self.f(width)) \(Self.f(height)) re f")
    }

    // MARK: Pictures

    /// Size and channel count from a JPEG header, or nil if it is not one.
    static func jpegSize(_ data: Data) -> (width: Int, height: Int, channels: Int)? {
        let b = [UInt8](data)
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
        var i = 2
        while i + 9 < b.count {
            guard b[i] == 0xFF else { i += 1; continue }
            let marker = b[i + 1]
            if marker == 0xFF || marker == 1 || (0xD0...0xD8).contains(marker) { i += marker == 0xFF ? 1 : 2; continue }
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                let height = Int(b[i + 5]) << 8 | Int(b[i + 6]), width = Int(b[i + 7]) << 8 | Int(b[i + 8])
                return width > 0 && height > 0 ? (width, height, Int(b[i + 9])) : nil
            }
            i += 2 + (Int(b[i + 2]) << 8 | Int(b[i + 3]))
        }
        return nil
    }

    /// Draws a JPEG centered, at most `maxHeight` tall. Returns false if it cannot be used.
    @discardableResult
    func picture(_ jpeg: Data, maxHeight: Double) -> Bool {
        guard let size = Self.jpegSize(jpeg), size.channels == 3 || size.channels == 1 else { return false }
        let limit = width - margin * 2
        let scale = min(limit / Double(size.width), maxHeight / Double(size.height))
        let w = Double(size.width) * scale, h = Double(size.height) * scale
        if y - h < margin { newPage() }
        images.append((jpeg, size.width, size.height, size.channels == 1))
        y -= h
        draw("q \(Self.f(w)) 0 0 \(Self.f(h)) \(Self.f((width - w) / 2)) \(Self.f(y)) cm /I\(images.count) Do Q")
        y -= 18
        return true
    }

    // MARK: File

    func finish(title: String) -> Data {
        var out = Data("%PDF-1.4\n%\u{E2}\u{E3}\n".utf8), offsets: [Int] = []
        func object(_ body: Data) { offsets.append(out.count); out.append(Data("\(offsets.count) 0 obj\n".utf8)); out.append(body); out.append(Data("\nendobj\n".utf8)) }
        func stream(_ header: String, _ data: Data) -> Data { Data("<< \(header)/Length \(data.count) >>\nstream\n".utf8) + data + Data("\nendstream".utf8) }
        let firstImage = 7, firstPage = firstImage + images.count
        let pictures = images.indices.map { "/I\($0 + 1) \(firstImage + $0) 0 R" }.joined(separator: " ")
        object(Data("<< /Type /Catalog /Pages 2 0 R >>".utf8))
        object(Data("<< /Type /Pages /Count \(pages.count) /Kids [\(pages.indices.map { "\(firstPage + $0 * 2) 0 R" }.joined(separator: " "))] >>".utf8))
        for name in ["Helvetica", "Helvetica-Bold", "Courier"] { object(Data("<< /Type /Font /Subtype /Type1 /BaseFont /\(name) /Encoding /WinAnsiEncoding >>".utf8)) }
        let titleHex = ([0xFEFF] + Array(title.utf16)).map { String(format: "%04X", Int($0)) }.joined()
        object(Data("<< /Title <\(titleHex)> /Producer (Zigvee) >>".utf8))
        for image in images {
            object(stream("/Type /XObject /Subtype /Image /Width \(image.width) /Height \(image.height) /ColorSpace /\(image.gray ? "DeviceGray" : "DeviceRGB") /BitsPerComponent 8 /Filter /DCTDecode ", image.data))
        }
        for (index, page) in pages.enumerated() {
            object(Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 \(Int(width)) \(Int(height))] /Resources << /Font << /F1 3 0 R /F2 4 0 R /F3 5 0 R >> /XObject << \(pictures) >> >> /Contents \(firstPage + index * 2 + 1) 0 R >>".utf8))
            object(stream("", Data(page.utf8)))
        }
        let table = out.count
        out.append(Data("xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n".utf8))
        for offset in offsets { out.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
        out.append(Data("trailer\n<< /Size \(offsets.count + 1) /Root 1 0 R /Info 6 0 R >>\nstartxref\n\(table)\n%%EOF\n".utf8))
        return out
    }
}

/// The two documents Zigvee makes.
enum ZigveePDF {
    struct Turn { let speaker: String; let text: String }

    static func chat(title: String, subtitle: String, turns: [Turn]) -> (data: Data, missing: Int) {
        let pdf = PDFWriter()
        pdf.text(title, face: .bold, size: 18, after: 2)
        pdf.text(subtitle, size: 9, color: .gray, after: 14)
        for turn in turns {
            pdf.text(turn.speaker, face: .bold, size: 10, color: PDFWriter.Color(r: 0.3, g: 0.32, b: 0.78), after: 2)
            var inCode = false
            for raw in turn.text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("```") || line.hasPrefix("~~~") { inCode.toggle(); continue }
                if inCode { pdf.text(raw, face: .mono, size: 9, indent: 10, after: 0); continue }
                if line.isEmpty { pdf.space(5); continue }
                let heading = line.prefix { $0 == "#" }.count
                let plain = plainMarkdown(heading > 0 && line.dropFirst(heading).hasPrefix(" ") ? String(line.dropFirst(heading + 1)) : line)
                if heading > 0, line.dropFirst(heading).hasPrefix(" ") { pdf.text(plain, face: .bold, size: heading == 1 ? 14 : 12, after: 3) } else { pdf.text(plain, after: 2) }
            }
            pdf.space(12)
        }
        return (pdf.finish(title: title), pdf.missing)
    }

    static func plainMarkdown(_ line: String) -> String {
        var text = line.replacingOccurrences(of: "^[-*+] ", with: "• ", options: .regularExpression)
        for pattern in ["\\*\\*(.+?)\\*\\*", "__(.+?)__", "`([^`]+)`"] { text = text.replacingOccurrences(of: pattern, with: "$1", options: .regularExpression) }
        text = text.replacingOccurrences(of: "\"([^`]+)\"[\"~~(.+?)~~\"]", with: "\"$1\", \"$2\"", options: .regularExpression)
        return text.replacingOccurrences(of: "\\[([^\\]]+)\\]\\((https?://[^)\\s]+)\\)", with: "$1 ($2)", options: .regularExpression)
    }

    static func flyer(title: String, body: String, footer: String, colorHex: String, picture: Data?) throws -> (data: Data, missing: Int) {
        let heading = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heading.isEmpty else { throw DocumentText.ReadError(message: "Give the flyer a title.") }
        let accent = PDFWriter.Color(hex: colorHex) ?? PDFWriter.Color(r: 0.18, g: 0.5, b: 0.93)
        let pdf = PDFWriter()
        pdf.rectangle(x: 0, y: pdf.height - 26, width: pdf.width, height: 26, color: accent)
        pdf.rectangle(x: 0, y: 0, width: pdf.width, height: 26, color: accent)
        pdf.space(26)
        pdf.text(heading, face: .bold, size: heading.count > 40 ? 30 : 40, color: accent, centered: true, after: 18)
        if let picture, !pdf.picture(picture, maxHeight: 300) { throw DocumentText.ReadError(message: "That picture could not be used. Try a JPEG.") }
        pdf.text(body.trimmingCharacters(in: .whitespacesAndNewlines), size: 16, centered: true, after: 22)
        let contact = footer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !contact.isEmpty { pdf.text(contact, face: .bold, size: 14, centered: true) }
        return (pdf.finish(title: heading), pdf.missing)
    }
}
