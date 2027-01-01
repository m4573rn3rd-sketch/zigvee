import Foundation

/// Reads the text out of PDF, Word and plain-text files in pure Swift, the same way on every platform.
enum DocumentText {
    static let maxFileBytes = 40 * 1024 * 1024
    static let maxCharacters = 2_000_000

    struct ReadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func extract(name: String, data: Data) throws -> String {
        guard data.count <= maxFileBytes else { throw ReadError(message: "\(name) is larger than 40 MB.") }
        let bytes = [UInt8](data)
        let ext = (name as NSString).pathExtension.lowercased()
        let text: String
        if ext == "pdf" || bytes.starts(with: Array("%PDF-".utf8)) {
            text = try PDFText(bytes: bytes, name: name).text()
        } else if ext == "docx" {
            text = try docx(bytes, name: name)
        } else if ext == "doc" {
            throw ReadError(message: "\(name) is an old Word file. Save it as .docx and try again.")
        } else {
            text = try plain(data, bytes: bytes, name: name)
        }
        return String(text.prefix(maxCharacters))
    }

    private static func plain(_ data: Data, bytes: [UInt8], name: String) throws -> String {
        if bytes.starts(with: [0xFF, 0xFE]), let text = String(data: data, encoding: .utf16) { return text }
        if bytes.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return text }
        if bytes.prefix(8000).contains(0) { throw ReadError(message: "\(name) is not a text, PDF or Word file, so it cannot be read.") }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    // MARK: - Word

    private static func docx(_ bytes: [UInt8], name: String) throws -> String {
        guard let xml = try? zipEntry(named: "word/document.xml", in: bytes) else {
            throw ReadError(message: "\(name) could not be opened as a Word file.")
        }
        let text = wordText(fromXML: String(decoding: xml, as: UTF8.self))
        guard !text.isEmpty else { throw ReadError(message: "\(name) has no readable text.") }
        return text
    }

    /// Keeps the text runs, turning paragraph ends, line breaks and table cells into plain spacing.
    static func wordText(fromXML xml: String) -> String {
        var out = ""
        var inText = false
        var rest = Substring(xml)
        while let open = rest.firstIndex(of: "<") {
            if inText { out += unescape(String(rest[..<open])) }
            guard let close = rest[open...].firstIndex(of: ">") else { break }
            let tag = rest[rest.index(after: open)..<close]
            rest = rest[rest.index(after: close)...]
            let tagName = tag.prefix { $0 != " " && $0 != "/" || ($0 == "/" && tag.first == "/") }
            switch tagName {
            case "w:t": inText = !tag.hasSuffix("/")
            case "/w:t": inText = false
            case "w:tab", "/w:tc": out += "\t"
            case "w:br", "w:cr", "/w:tr": out += "\n"
            case "/w:p": out += "\n"
            default: break
            }
        }
        return out.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var rest = Substring(text)
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—", "hellip": "…", "rsquo": "’", "lsquo": "‘", "ldquo": "“", "rdquo": "”", "deg": "°", "copy": "©"]
        while let start = rest.firstIndex(of: "&") {
            out += rest[..<start]
            rest = rest[start...]
            guard let end = rest.prefix(12).firstIndex(of: ";") else { out += "&"; rest = rest.dropFirst(); continue }
            let code = rest[rest.index(after: start)..<end]
            var value = named[String(code)]
            if value == nil, code.hasPrefix("#") {
                let digits = code.dropFirst()
                let number = digits.first.map { $0 == "x" || $0 == "X" } == true ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
                value = number.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            }
            if let value { out += value; rest = rest[rest.index(after: end)...] } else { out += "&"; rest = rest.dropFirst() }
        }
        return out + rest
    }

    // MARK: - ZIP

    static func zipEntry(named wanted: String, in b: [UInt8]) throws -> [UInt8] {
        func u16(_ i: Int) -> Int { i + 1 < b.count ? Int(b[i]) | Int(b[i + 1]) << 8 : 0 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        var end = b.count - 22
        while end >= 0, end > b.count - 66_000, u32(end) != 0x0605_4B50 { end -= 1 }
        guard end >= 0, u32(end) == 0x0605_4B50 else { throw ReadError(message: "Not a ZIP file.") }
        var at = u32(end + 16)
        for _ in 0..<u16(end + 10) {
            guard u32(at) == 0x0201_4B50, at + 46 <= b.count else { break }
            let nameLength = u16(at + 28), size = u32(at + 20), local = u32(at + 42)
            guard at + 46 + nameLength <= b.count else { break }
            if String(decoding: b[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self) == wanted {
                let start = local + 30 + u16(local + 26) + u16(local + 28)
                guard start <= b.count, size <= b.count - start else { break }
                let body = Array(b[start..<(start + size)])
                switch u16(at + 10) {
                case 0: return body
                case 8: return try Inflate.raw(body)
                default: throw ReadError(message: "Unsupported ZIP compression.")
                }
            }
            at += 46 + nameLength + u16(at + 30) + u16(at + 32)
        }
        throw ReadError(message: "\(wanted) is missing.")
    }
}

/// Decompresses DEFLATE data (RFC 1951), which Word files and PDFs use.
struct Inflate {
    static let maxOutput = 100 * 1024 * 1024
    private let input: [UInt8]
    private var position: Int
    private var bitBuffer: UInt32 = 0
    private var bitCount = 0
    private var out: [UInt8] = []

    private init(_ input: [UInt8], from start: Int) { self.input = input; position = start }

    static func raw(_ input: [UInt8]) throws -> [UInt8] {
        var inflate = Inflate(input, from: 0)
        try inflate.run()
        return inflate.out
    }

    /// zlib data (RFC 1950). Damaged files still return whatever could be read.
    static func zlib(_ input: [UInt8]) throws -> [UInt8] {
        let hasHeader = input.count > 2 && input[0] & 0x0F == 8 && (Int(input[0]) << 8 | Int(input[1])) % 31 == 0
        var inflate = Inflate(input, from: hasHeader ? 2 : 0)
        do { try inflate.run() } catch { if inflate.out.isEmpty { throw error } }
        return inflate.out
    }

    private struct Huffman {
        var counts = [Int](repeating: 0, count: 16)
        var symbols: [Int]
        init(_ lengths: ArraySlice<Int>) {
            for length in lengths { counts[length] += 1 }
            counts[0] = 0
            var offsets = [Int](repeating: 0, count: 17)
            for i in 1..<16 { offsets[i + 1] = offsets[i] + counts[i] }
            symbols = [Int](repeating: 0, count: max(1, offsets[16]))
            for (symbol, length) in lengths.enumerated() where length > 0 { symbols[offsets[length]] = symbol; offsets[length] += 1 }
        }
    }

    private static let broken = DocumentText.ReadError(message: "The compressed data is damaged.")
    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    private static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
    private static let fixedLiterals = Huffman(([Int](repeating: 8, count: 144) + [Int](repeating: 9, count: 112) + [Int](repeating: 7, count: 24) + [Int](repeating: 8, count: 8))[...])
    private static let fixedDistances = Huffman([Int](repeating: 5, count: 30)[...])

    private mutating func bits(_ count: Int) throws -> Int {
        while bitCount < count {
            guard position < input.count else { throw Self.broken }
            bitBuffer |= UInt32(input[position]) << UInt32(bitCount)
            position += 1
            bitCount += 8
        }
        let value = Int(bitBuffer & ((1 << UInt32(count)) - 1))
        bitBuffer >>= UInt32(count)
        bitCount -= count
        return value
    }

    private mutating func symbol(_ table: Huffman) throws -> Int {
        var code = 0, first = 0, index = 0
        for length in 1..<16 {
            code |= try bits(1)
            let count = table.counts[length]
            if code - count < first { return table.symbols[index + code - first] }
            index += count
            first = (first + count) << 1
            code <<= 1
        }
        throw Self.broken
    }

    private mutating func run() throws {
        var last = false
        while !last {
            last = try bits(1) == 1
            switch try bits(2) {
            case 0:
                bitBuffer = 0
                bitCount = 0
                guard position + 4 <= input.count else { throw Self.broken }
                let length = Int(input[position]) | Int(input[position + 1]) << 8
                position += 4
                guard position + length <= input.count else { throw Self.broken }
                out += input[position..<(position + length)]
                position += length
            case 1: try block(Self.fixedLiterals, Self.fixedDistances)
            case 2:
                let literals = try bits(5) + 257, distances = try bits(5) + 1, codes = try bits(4) + 4
                var lengths = [Int](repeating: 0, count: 19)
                for i in 0..<codes { lengths[Self.order[i]] = try bits(3) }
                let table = Huffman(lengths[...])
                var all: [Int] = []
                while all.count < literals + distances {
                    let value = try symbol(table)
                    if value < 16 { all.append(value); continue }
                    guard value != 16 || !all.isEmpty else { throw Self.broken }
                    let (fill, count) = value == 16 ? (all[all.count - 1], try bits(2) + 3) : value == 17 ? (0, try bits(3) + 3) : (0, try bits(7) + 11)
                    all += [Int](repeating: fill, count: count)
                }
                guard all.count == literals + distances else { throw Self.broken }
                try block(Huffman(all[0..<literals]), Huffman(all[literals...]))
            default: throw Self.broken
            }
            guard out.count <= Self.maxOutput else { throw DocumentText.ReadError(message: "The file is too large once opened.") }
        }
    }

    private mutating func block(_ literals: Huffman, _ distances: Huffman) throws {
        while true {
            let value = try symbol(literals)
            if value < 256 { out.append(UInt8(value)); continue }
            if value == 256 { return }
            guard value - 257 < 29 else { throw Self.broken }
            let length = try Self.lengthBase[value - 257] + bits(Self.lengthExtra[value - 257])
            let code = try symbol(distances)
            guard code < 30 else { throw Self.broken }
            let distance = try Self.distanceBase[code] + bits(Self.distanceExtra[code])
            guard distance <= out.count, out.count + length <= Self.maxOutput + 258 else { throw Self.broken }
            for _ in 0..<length { out.append(out[out.count - distance]) }
        }
    }
}

// MARK: - PDF

/// A small reader for text PDFs: objects, object streams, Flate data, the page tree and ToUnicode font maps.
/// Scanned pages hold no text, and encrypted files are refused.
private final class PDFText {
    indirect enum Value {
        case null, number(Double), name(String), string([UInt8]), array([Value]), dictionary(Object), reference(Int), word(String)
    }
    final class Object {
        var fields: [String: Value] = [:]
        var stream: Range<Int>?
        var font: Font?
    }
    final class Font {
        var size = 1
        var map: [Int: String]?
        var widths: [Int: Double] = [:]
        var fallback = 500.0
        var macRoman = false
        var named: [Int: String] = [:]
    }

    struct Parser {
        let b: [UInt8]
        var i: Int
        var depth = 0
        init(_ bytes: [UInt8], at start: Int = 0) { b = bytes; i = max(0, start) }

        static func isSpace(_ c: UInt8) -> Bool { c == 32 || (c >= 9 && c <= 13) || c == 0 }
        static func isDelimiter(_ c: UInt8) -> Bool { [40, 41, 60, 62, 91, 93, 123, 125, 47, 37].contains(c) }

        mutating func skip() {
            while i < b.count {
                if Self.isSpace(b[i]) { i += 1 } else if b[i] == 37 { while i < b.count, b[i] != 10, b[i] != 13 { i += 1 } } else { return }
            }
        }
        mutating func token() -> String {
            let start = i
            while i < b.count, !Self.isSpace(b[i]), !Self.isDelimiter(b[i]) { i += 1 }
            return String(decoding: b[start..<min(i, start + 200)], as: UTF8.self)
        }
        func at(_ text: StaticString) -> Bool {
            text.withUTF8Buffer { want in i + want.count <= b.count && want.indices.allSatisfy { b[i + $0] == want[$0] } }
        }

        /// The next value, `.word` for operators, or nil at the end.
        mutating func next() -> Value? {
            skip()
            guard i < b.count else { return nil }
            switch b[i] {
            case 47:
                i += 1
                let raw = token()
                return .name(raw.contains("#") ? Self.unescapeName(raw) : raw)
            case 40: return .string(literal())
            case 60:
                if i + 1 < b.count, b[i + 1] == 60 { return dictionary() }
                return .string(hex())
            case 91:
                i += 1
                depth += 1
                defer { depth -= 1 }
                var items: [Value] = []
                while depth < 60 {
                    skip()
                    guard i < b.count else { break }
                    if b[i] == 93 { i += 1; break }
                    guard let item = next() else { break }
                    items.append(item)
                }
                return .array(items)
            case 41, 62, 93, 123, 125: i += 1; return .word("")
            default: break
            }
            let text = token()
            if text.isEmpty { i += 1; return .word("") }
            guard let number = Double(text), text.first != "n", text.first != "i" else {
                return text == "null" ? .null : .word(text)
            }
            // "12 0 R" is a reference to object 12.
            if number >= 0, number == number.rounded(), number < 1e9 {
                var ahead = self
                ahead.skip()
                let generation = ahead.token()
                ahead.skip()
                if !generation.isEmpty, generation.allSatisfy(\.isNumber), ahead.i < b.count, b[ahead.i] == 82,
                   ahead.i + 1 >= b.count || Self.isSpace(b[ahead.i + 1]) || Self.isDelimiter(b[ahead.i + 1]) {
                    i = ahead.i + 1
                    return .reference(Int(number))
                }
            }
            return .number(number)
        }

        private static func unescapeName(_ raw: String) -> String {
            var out: [UInt8] = [], bytes = Array(raw.utf8)[...]
            while let c = bytes.popFirst() {
                if c == 35, bytes.count >= 2, let value = UInt8(String(decoding: bytes.prefix(2), as: UTF8.self), radix: 16) { out.append(value); bytes = bytes.dropFirst(2) } else { out.append(c) }
            }
            return String(decoding: out, as: UTF8.self)
        }

        private mutating func dictionary() -> Value {
            i += 2
            depth += 1
            defer { depth -= 1 }
            let object = Object()
            while depth < 60 {
                skip()
                guard i < b.count else { break }
                if b[i] == 62 { i += i + 1 < b.count && b[i + 1] == 62 ? 2 : 1; break }
                guard let key = next() else { break }
                guard case .name(let name) = key else { continue }
                guard let value = next() else { break }
                object.fields[name] = value
            }
            return .dictionary(object)
        }

        private mutating func literal() -> [UInt8] {
            i += 1
            var out: [UInt8] = [], level = 1
            while i < b.count {
                let c = b[i]
                i += 1
                if c == 40 { level += 1 } else if c == 41 { level -= 1; if level == 0 { break } } else if c == 92 {
                    guard i < b.count else { break }
                    let e = b[i]
                    i += 1
                    switch e {
                    case 110: out.append(10)
                    case 114: out.append(13)
                    case 116: out.append(9)
                    case 98: out.append(8)
                    case 102: out.append(12)
                    case 13: if i < b.count, b[i] == 10 { i += 1 }
                    case 10: break
                    case 48...55:
                        var value = Int(e - 48), digits = 1
                        while digits < 3, i < b.count, (48...55).contains(b[i]) { value = value * 8 + Int(b[i] - 48); i += 1; digits += 1 }
                        out.append(UInt8(value & 255))
                    default: out.append(e)
                    }
                    continue
                }
                out.append(c)
            }
            return out
        }

        mutating func hex() -> [UInt8] {
            i += 1
            var digits: [UInt8] = []
            while i < b.count, b[i] != 62 {
                if let value = Character(Unicode.Scalar(b[i])).hexDigitValue { digits.append(UInt8(value)) }
                i += 1
            }
            i += 1
            if digits.count % 2 == 1 { digits.append(0) }
            return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
        }
    }

    private let bytes: [UInt8]
    private let name: String
    private var objects: [Int: Value] = [:]

    init(bytes: [UInt8], name: String) { self.bytes = bytes; self.name = name }

    private func find(_ text: String, from start: Int, limit: Int? = nil) -> Int? {
        let want = Array(text.utf8)
        var i = start
        let end = min(bytes.count, limit ?? bytes.count) - want.count
        while i <= end {
            if bytes[i] == want[0], bytes[i..<(i + want.count)].elementsEqual(want) { return i }
            i += 1
        }
        return nil
    }

    private func get(_ value: Value?) -> Value {
        var current = value ?? .null, hops = 0
        while case .reference(let id) = current, hops < 20 { current = objects[id] ?? .null; hops += 1 }
        return current
    }
    private func dict(_ value: Value?) -> Object? { if case .dictionary(let object) = get(value) { return object }; return nil }
    private func number(_ value: Value?) -> Double? { if case .number(let number) = get(value) { return number }; return nil }
    private func list(_ value: Value?) -> [Value] { if case .array(let items) = get(value) { return items.map { get($0) } }; return [] }
    private func label(_ value: Value?) -> String { if case .name(let name) = get(value) { return name }; return "" }
    private func int(_ value: Double) -> Int { value.isFinite && abs(value) < 1e12 ? Int(value) : 0 }

    private func open() throws {
        guard find("%PDF-", from: 0, limit: 1024) != nil else { throw DocumentText.ReadError(message: "\(name) is not a PDF file.") }
        var i = 0
        while let found = find(" obj", from: i) {
            i = found + 4
            // Walk back over "12 0".
            var at = found - 1
            while at >= 0, (48...57).contains(bytes[at]) { at -= 1 }
            guard at >= 0, at < found - 1, Parser.isSpace(bytes[at]) else { continue }
            while at >= 0, Parser.isSpace(bytes[at]) { at -= 1 }
            let idEnd = at
            while at >= 0, (48...57).contains(bytes[at]) { at -= 1 }
            guard at < idEnd, let id = Int(String(decoding: bytes[(at + 1)...idEnd], as: UTF8.self)) else { continue }
            var parser = Parser(bytes, at: i)
            guard let value = parser.next() else { continue }
            if case .dictionary(let object) = value {
                parser.skip()
                if parser.at("stream") {
                    var start = parser.i + 6
                    if start < bytes.count, bytes[start] == 13 { start += 1 }
                    if start < bytes.count, bytes[start] == 10 { start += 1 }
                    var end: Int?
                    if case .number(let length)? = object.fields["Length"], length >= 0 {
                        let direct = start + int(length)
                        if direct <= bytes.count, find("endstream", from: direct, limit: direct + 24) != nil { end = direct }
                    }
                    let stop = max(start, end ?? find("endstream", from: start) ?? bytes.count)
                    if start <= bytes.count { object.stream = start..<stop }
                    i = stop
                }
            }
            objects[id] = value // later copies of an object replace earlier ones
        }
        if find("/Encrypt", from: 0) != nil, objects.values.contains(where: { if case .dictionary(let o) = $0 { return o.fields["Encrypt"] != nil }; return false }) || trailerIsEncrypted() {
            throw DocumentText.ReadError(message: "\(name) is protected, so its text cannot be read.")
        }
        for value in objects.values {
            guard case .dictionary(let object) = value, label(object.fields["Type"]) == "ObjStm", let data = try? stream(object) else { continue }
            let count = int(number(object.fields["N"]) ?? 0), first = int(number(object.fields["First"]) ?? 0)
            var header = Parser(data), index: [(Int, Int)] = []
            while index.count < min(count, 100_000), case .number(let id)? = header.next(), case .number(let offset)? = header.next() { index.append((int(id), int(offset))) }
            for (id, offset) in index where objects[id] == nil {
                var parser = Parser(data, at: first + offset)
                if let item = parser.next() { objects[id] = item }
            }
        }
    }

    private func trailerIsEncrypted() -> Bool {
        var at = 0
        while let found = find("trailer", from: at) {
            var parser = Parser(bytes, at: found + 7)
            if case .dictionary(let object)? = parser.next(), object.fields["Encrypt"] != nil { return true }
            at = found + 7
        }
        return false
    }

    private func stream(_ object: Object) throws -> [UInt8] {
        guard let range = object.stream else { return [] }
        var data = Array(bytes[range])
        let single = label(object.fields["Filter"])
        for filter in single.isEmpty ? list(object.fields["Filter"]).map({ label($0) }) : [single] {
            switch filter {
            case "FlateDecode", "Fl":
                data = try Inflate.zlib(data)
                let settings = dict(object.fields["DecodeParms"]) ?? dict(list(object.fields["DecodeParms"]).first)
                if let predictor = number(settings?.fields["Predictor"]), predictor >= 10 { data = Self.unpredict(data, columns: max(1, int(number(settings?.fields["Columns"]) ?? 1))) }
            case "ASCIIHexDecode", "AHx": var parser = Parser([60] + data); data = parser.hex()
            default: throw DocumentText.ReadError(message: "Unsupported PDF data.")
            }
        }
        return data
    }

    /// Undoes the PNG row filters some programs use for object streams.
    private static func unpredict(_ data: [UInt8], columns: Int) -> [UInt8] {
        var out: [UInt8] = [], previous = [UInt8](repeating: 0, count: columns), at = 0
        while at + 1 + columns <= data.count {
            let kind = data[at]
            var row = Array(data[(at + 1)..<(at + 1 + columns)])
            for x in 0..<columns {
                let left = x > 0 ? Int(row[x - 1]) : 0, up = Int(previous[x]), corner = x > 0 ? Int(previous[x - 1]) : 0
                let add: Int
                switch kind {
                case 1: add = left
                case 2: add = up
                case 3: add = (left + up) / 2
                case 4:
                    let p = left + up - corner, a = abs(p - left), b = abs(p - up), c = abs(p - corner)
                    add = a <= b && a <= c ? left : b <= c ? up : corner
                default: add = 0
                }
                row[x] = UInt8((Int(row[x]) + add) & 255)
            }
            out += row
            previous = row
            at += 1 + columns
        }
        return out
    }

    private func pages() -> [(Object, Object?)] {
        var out: [(Object, Object?)] = [], seen = Set<ObjectIdentifier>()
        func walk(_ value: Value?, _ inherited: Object?) {
            guard let node = dict(value), seen.insert(ObjectIdentifier(node)).inserted, out.count < 2000 else { return }
            let resources = dict(node.fields["Resources"]) ?? inherited
            if case .array(let kids) = get(node.fields["Kids"]) { kids.forEach { walk($0, resources) } } else if label(node.fields["Type"]) == "Page" { out.append((node, resources)) }
        }
        let all = objects.sorted { $0.key < $1.key }.compactMap { dict($0.value) }
        for object in all where label(object.fields["Type"]) == "Catalog" { walk(object.fields["Pages"], nil) }
        if out.isEmpty { out = all.filter { label($0.fields["Type"]) == "Page" }.map { ($0, dict($0.fields["Resources"])) } }
        return out
    }

    private func font(_ object: Object?) -> Font? {
        guard let object else { return nil }
        if let font = object.font { return font }
        let font = Font()
        object.font = font
        let wide = label(object.fields["Subtype"]) == "Type0"
        font.size = wide ? 2 : 1
        if let map = dict(object.fields["ToUnicode"]), map.stream != nil, let data = try? stream(map) { font.map = Self.characterMap(data) }
        if case .name(let encoding) = get(object.fields["Encoding"]) { font.macRoman = encoding == "MacRomanEncoding" }
        if !wide, let encoding = dict(object.fields["Encoding"]) {
            font.macRoman = label(encoding.fields["BaseEncoding"]) == "MacRomanEncoding"
            var code = 0
            for item in list(encoding.fields["Differences"]) {
                if case .number(let start) = item { code = int(start) } else if case .name(let glyph) = item { font.named[code] = Self.glyph(glyph); code += 1 }
            }
        }
        if wide {
            let child = dict(list(object.fields["DescendantFonts"]).first)
            font.fallback = number(child?.fields["DW"]) ?? 1000
            let table = list(child?.fields["W"]) // "first [w w w]" or "first last w"
            var i = 0
            while i + 1 < table.count, let first = number(table[i]).map(int) {
                if case .array(let widths) = table[i + 1] {
                    for (n, width) in widths.enumerated() { font.widths[first + n] = number(width) }
                    i += 2
                } else if i + 2 < table.count, let last = number(table[i + 1]).map(int), last >= first {
                    for code in first...min(last, first + 65_535) { font.widths[code] = number(table[i + 2]) }
                    i += 3
                } else { break }
            }
        } else {
            let first = int(number(object.fields["FirstChar"]) ?? 0)
            for (n, width) in list(object.fields["Widths"]).enumerated() { font.widths[first + n] = number(width) }
        }
        return font
    }

    /// The character behind a glyph name such as "fi", "quoteright" or "uni2019".
    private static func glyph(_ name: String) -> String? {
        let known = ["space": " ", "fi": "fi", "fl": "fl", "ff": "ff", "ffi": "ffi", "ffl": "ffl", "quoteright": "’", "quoteleft": "‘", "quotedblleft": "“", "quotedblright": "”", "quotesingle": "'", "quotedbl": "\"",
                     "endash": "–", "emdash": "—", "hyphen": "-", "minus": "−", "bullet": "•", "ellipsis": "…", "period": ".", "comma": ",", "colon": ":", "semicolon": ";", "parenleft": "(", "parenright": ")", "bracketleft": "[",
                     "bracketright": "]", "slash": "/", "question": "?", "exclam": "!", "percent": "%", "ampersand": "&", "equal": "=", "plus": "+", "asterisk": "*", "at": "@", "numbersign": "#", "dollar": "$", "underscore": "_",
                     "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "eacute": "é", "egrave": "è", "aacute": "á", "agrave": "à", "oacute": "ó",
                     "iacute": "í", "uacute": "ú", "ntilde": "ñ", "udieresis": "ü", "odieresis": "ö", "adieresis": "ä", "ccedilla": "ç", "degree": "°", "section": "§", "copyright": "©"]
        if let text = known[name] { return text }
        if name.count == 1 { return name }
        if name.hasPrefix("uni"), name.count >= 7, let value = UInt32(name.dropFirst(3).prefix(4), radix: 16), let scalar = Unicode.Scalar(value) { return String(Character(scalar)) }
        return nil
    }

    private static func characterMap(_ data: [UInt8]) -> [Int: String] {
        var map: [Int: String] = [:], parser = Parser(data), arguments: [Value] = []
        func code(_ bytes: [UInt8]) -> Int { bytes.prefix(4).reduce(0) { $0 << 8 | Int($1) } }
        func text(_ bytes: [UInt8]) -> String { String(decoding: stride(from: 0, to: bytes.count - 1, by: 2).map { UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]) }, as: UTF16.self) }
        func string(_ value: Value) -> [UInt8] { if case .string(let bytes) = value { return bytes }; return [] }
        while let value = parser.next() {
            guard case .word(let op) = value else { arguments.append(value); continue }
            if op == "endbfchar" {
                for i in stride(from: 0, to: arguments.count - 1, by: 2) { map[code(string(arguments[i]))] = text(string(arguments[i + 1])) }
            } else if op == "endbfrange" {
                for i in stride(from: 0, to: arguments.count - 2, by: 3) {
                    let low = code(string(arguments[i])), high = min(code(string(arguments[i + 1])), low + 65_535)
                    guard high >= low else { continue }
                    if case .array(let items) = arguments[i + 2] {
                        for (n, item) in items.enumerated() where low + n <= high { map[low + n] = text(string(item)) }
                    } else {
                        let target = string(arguments[i + 2])
                        guard target.count >= 2 else { continue }
                        let last = Int(target[target.count - 2]) << 8 | Int(target[target.count - 1])
                        for n in 0...(high - low) {
                            let sum = (last + n) & 0xFFFF
                            map[low + n] = text(Array(target.dropLast(2)) + [UInt8(sum >> 8), UInt8(sum & 255)])
                        }
                    }
                }
            }
            arguments = []
        }
        return map
    }

    private func content(_ data: [UInt8], _ resources: Object?, depth: Int = 0) -> String {
        let fonts = dict(resources?.fields["Font"]), forms = dict(resources?.fields["XObject"])
        var parser = Parser(data), arguments: [Value] = [], current: Font?, out = ""
        var size = 1.0, x = 0.0, y = 0.0, scaleX = 1.0, scaleY = 1.0, lineY: Double?, leading = 0.0
        var pen = 0.0 // where the last letter ended, to tell a word gap from letter spacing
        func lineBreak() { if !out.isEmpty, out.last != "\n" { out += "\n" } }
        func moved() {
            let em = max(0.01, abs(size * scaleX))
            if let lineY, abs(y - lineY) > em * 0.3 { lineBreak() } else if let last = out.last, !last.isWhitespace, x - pen > em * 0.15 || x < pen - em { out += " " }
            lineY = y
            pen = x
        }
        func show(_ bytes: [UInt8]) {
            let step = current?.size ?? 1
            var width = 0.0
            for i in stride(from: 0, to: bytes.count - step + 1, by: step) {
                let code = step == 2 ? Int(bytes[i]) << 8 | Int(bytes[i + 1]) : Int(bytes[i])
                width += current?.widths[code] ?? current?.fallback ?? 500
                if let mapped = current?.map?[code] { out += mapped } else if let named = current?.named[code] { out += named } else if step == 1, bytes[i] >= 32 || bytes[i] == 9 { out += String(data: Data([bytes[i]]), encoding: current?.macRoman == true ? .macOSRoman : .windowsCP1252) ?? "" }
            }
            pen += width / 1000 * size * scaleX
        }
        func value(_ i: Int) -> Double { i < arguments.count ? number(arguments[i]) ?? 0 : 0 }
        while let item = parser.next() {
            guard case .word(let op) = item else { arguments.append(item); if arguments.count > 200 { arguments.removeFirst() }; continue }
            switch op {
            case "BT": x = 0; y = 0; scaleX = 1; scaleY = 1
            case "Tf":
                current = font(dict(fonts?.fields[label(arguments.first)]))
                size = arguments.count > 1 && value(1) != 0 ? value(1) : 1
            case "TL": leading = value(0)
            case "Tj": if case .string(let text)? = arguments.first { show(text) }
            case "'", "\"": lineBreak(); if case .string(let text)? = arguments.last { show(text) }
            case "TJ":
                guard case .array(let parts)? = arguments.first else { break }
                for part in parts {
                    if case .string(let text) = part { show(text) } else if case .number(let gap) = part {
                        if gap < -180, let last = out.last, !last.isWhitespace { out += " " }
                        pen -= gap / 1000 * size * scaleX
                    }
                }
            case "Td", "TD":
                if op == "TD" { leading = -value(1) }
                x += value(0) * scaleX; y += value(1) * scaleY; moved()
            case "Tm": scaleX = value(0) == 0 ? 1 : value(0); scaleY = value(3) == 0 ? 1 : value(3); x = value(4); y = value(5); moved()
            case "T*": y -= leading * scaleY; lineY = y; pen = x; lineBreak()
            case "BI": // an inline picture: jump past its data
                while parser.i < data.count, !(data[parser.i] == 69 && parser.i + 1 < data.count && data[parser.i + 1] == 73 && parser.i > 0 && Parser.isSpace(data[parser.i - 1]) && (parser.i + 2 >= data.count || Parser.isSpace(data[parser.i + 2]))) { parser.i += 1 }
                parser.i += 2
            case "Do":
                if depth < 6, let form = dict(forms?.fields[label(arguments.first)]), label(form.fields["Subtype"]) == "Form", let inner = try? stream(form) {
                    lineBreak()
                    out += content(inner, dict(form.fields["Resources"]) ?? resources, depth: depth + 1)
                }
            default: break
            }
            arguments = []
        }
        return out
    }

    func text() throws -> String {
        try open()
        var out = "", found = false
        for (index, page) in pages().enumerated() where out.utf8.count < DocumentText.maxCharacters {
            var data: [UInt8] = []
            let contents = get(page.0.fields["Contents"])
            let parts: [Value]
            if case .array(let items) = contents { parts = items } else { parts = [contents] }
            for part in parts { if let object = dict(part), let piece = try? stream(object) { data += piece + [10] } }
            let text = content(data, page.1)
                .replacingOccurrences(of: "\u{FB01}", with: "fi").replacingOccurrences(of: "\u{FB02}", with: "fl").replacingOccurrences(of: "\u{FB00}", with: "ff")
                .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                .replacingOccurrences(of: " ?\\n ?", with: "\n", options: .regularExpression)
                .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { found = true }
            out += "\(out.isEmpty ? "" : "\n\n")--- Page \(index + 1) ---\n\(text)"
        }
        guard found else { throw DocumentText.ReadError(message: "\(name) has no readable text. It may be a scan.") }
        return out
    }
}
