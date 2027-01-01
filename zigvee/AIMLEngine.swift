// Copyright © 2026 Zigvee LLC — Brandon McClain (m3573rn3rd@gmail.com) — zigvee.com
// MIT License

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif

// MARK: - 100% Swift GGUF v3 Binary Kernel (Reader & Writer — No Python, No External Deps)

enum ZigveeGGUFKernel {
    static let magic: UInt32 = 0x46554747 // "GGUF" little-endian
    static let version: UInt32 = 3
    static let alignment: Int = 32

    enum ValueType: UInt32 {
        case uint8 = 0, int8 = 1, uint16 = 2, int16 = 3
        case uint32 = 4, int32 = 5, float32 = 6, bool = 7
        case string = 8, array = 9, uint64 = 10, int64 = 11, float64 = 12
    }

    enum TensorType: UInt32 {
        case f32 = 0
        case f16 = 1
    }

    static func alignUp(_ pos: Int) -> Int {
        ((pos + alignment - 1) / alignment) * alignment
    }

    /// IEEE-754 float32 -> float16 bit pattern (little-endian UInt16), 100% cross-platform Swift.
    static func float32ToFloat16Bits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        let frac = bits & 0x007F_FFFF
        if exp <= 0 {
            if exp < -10 { return sign }
            let shifted = (frac | 0x0080_0000) >> UInt32(14 - exp)
            return sign | UInt16((shifted + 1) >> 1)
        } else if exp >= 31 {
            if (bits & 0x7F80_0000) == 0x7F80_0000 && frac != 0 {
                return sign | 0x7E00 | UInt16(frac >> 13)
            }
            return sign | 0x7C00
        }
        let rounded = (frac + 0x0000_1000) >> 13
        if rounded == 0x400 {
            return sign | UInt16((exp + 1) << 10)
        }
        return sign | UInt16(exp << 10) | UInt16(rounded & 0x3FF)
    }

    /// IEEE-754 float16 bit pattern -> float32.
    static func float16BitsToFloat32(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exp = Int((h >> 10) & 0x1F)
        let frac = UInt32(h & 0x03FF)
        if exp == 0 {
            if frac == 0 { return Float(bitPattern: sign) }
            var f = frac
            var e = -14
            while (f & 0x0400) == 0 {
                f <<= 1
                e -= 1
            }
            f &= 0x03FF
            let outExp = UInt32(e + 127) << 23
            return Float(bitPattern: sign | outExp | (f << 13))
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F80_0000 | (frac << 13))
        }
        let outExp = UInt32(exp - 15 + 127) << 23
        return Float(bitPattern: sign | outExp | (frac << 13))
    }
}

enum ZigveeGGUFValue {
    case uint8(UInt8)
    case int8(Int8)
    case uint16(UInt16)
    case int16(Int16)
    case uint32(UInt32)
    case int32(Int32)
    case float32(Float)
    case bool(Bool)
    case string(String)
    case uint64(UInt64)
    case int64(Int64)
    case float64(Double)
    case stringArray([String])
    case int32Array([Int32])
    case float32Array([Float])
    case rawArray([ZigveeGGUFValue])
}

final class ZigveeGGUFWriter {
    private struct KVEntry {
        let key: String
        let value: ZigveeGGUFValue
    }

    private struct TensorEntry {
        let name: String
        let dims: [Int]
        let type: ZigveeGGUFKernel.TensorType
        let bytes: Data
    }

    private var kvs: [KVEntry] = []
    private var tensors: [TensorEntry] = []
    private var stubTensorName: String = "zigvee.aiml.stub"

    @discardableResult func addString(_ key: String, _ value: String) -> Self { kvs.append(.init(key: key, value: .string(value))); return self }
    @discardableResult func addUInt32(_ key: String, _ value: UInt32) -> Self { kvs.append(.init(key: key, value: .uint32(value))); return self }
    @discardableResult func addUInt64(_ key: String, _ value: UInt64) -> Self { kvs.append(.init(key: key, value: .uint64(value))); return self }
    @discardableResult func addFloat32(_ key: String, _ value: Float) -> Self { kvs.append(.init(key: key, value: .float32(value))); return self }
    @discardableResult func addStringArray(_ key: String, _ value: [String]) -> Self { kvs.append(.init(key: key, value: .stringArray(value))); return self }
    @discardableResult func addInt32Array(_ key: String, _ value: [Int32]) -> Self { kvs.append(.init(key: key, value: .int32Array(value))); return self }
    @discardableResult func addFloat32Array(_ key: String, _ value: [Float]) -> Self { kvs.append(.init(key: key, value: .float32Array(value))); return self }
    @discardableResult func stubTensorName(_ name: String) -> Self { stubTensorName = name; return self }

    @discardableResult
    func addTensorF32(name: String, dims: [Int], data: [Float]) throws -> Self {
        try validateDims(name: name, dims: dims, count: data.count)
        var raw = Data(capacity: data.count * 4)
        for v in data {
            var le = v.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { raw.append(contentsOf: $0) }
        }
        tensors.append(.init(name: name, dims: dims, type: .f32, bytes: raw))
        return self
    }

    @discardableResult
    func addTensorF16(name: String, dims: [Int], data: [Float]) throws -> Self {
        try validateDims(name: name, dims: dims, count: data.count)
        var raw = Data(capacity: data.count * 2)
        for v in data {
            var le = ZigveeGGUFKernel.float32ToFloat16Bits(v).littleEndian
            withUnsafeBytes(of: &le) { raw.append(contentsOf: $0) }
        }
        tensors.append(.init(name: name, dims: dims, type: .f16, bytes: raw))
        return self
    }

    private func validateDims(name: String, dims: [Int], count: Int) throws {
        guard !dims.isEmpty else {
            throw NSError(domain: "ZigveeGGUF", code: 1, userInfo: [NSLocalizedDescriptionKey: "Tensor \(name): empty dims"])
        }
        var prod = 1
        for d in dims {
            guard d > 0 else {
                throw NSError(domain: "ZigveeGGUF", code: 1, userInfo: [NSLocalizedDescriptionKey: "Tensor \(name): non-positive dim \(d)"])
            }
            prod *= d
        }
        guard prod == count else {
            throw NSError(domain: "ZigveeGGUF", code: 1, userInfo: [NSLocalizedDescriptionKey: "Tensor \(name): dims product \(prod) != data length \(count)"])
        }
    }

    private static func appendU32(_ buf: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
    }

    private static func appendI32(_ buf: inout Data, _ v: Int32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
    }

    private static func appendU64(_ buf: inout Data, _ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
    }

    private static func appendF32(_ buf: inout Data, _ v: Float) {
        appendU32(&buf, v.bitPattern)
    }

    private static func appendString(_ buf: inout Data, _ s: String) {
        let utf8 = Array(s.utf8)
        appendU64(&buf, UInt64(utf8.count))
        buf.append(contentsOf: utf8)
    }

    func serialize() -> Data {
        let finalTensors: [TensorEntry] = tensors.isEmpty
            ? [.init(name: stubTensorName, dims: [1], type: .f32, bytes: Data(repeating: 0, count: 4))]
            : tensors

        var buf = Data()
        Self.appendU32(&buf, ZigveeGGUFKernel.magic)
        Self.appendU32(&buf, ZigveeGGUFKernel.version)
        Self.appendU64(&buf, UInt64(finalTensors.count))
        Self.appendU64(&buf, UInt64(kvs.count))

        for kv in kvs {
            Self.appendString(&buf, kv.key)
            switch kv.value {
            case .string(let s):
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.string.rawValue)
                Self.appendString(&buf, s)
            case .uint32(let u):
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.uint32.rawValue)
                Self.appendU32(&buf, u)
            case .uint64(let u):
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.uint64.rawValue)
                Self.appendU64(&buf, u)
            case .float32(let f):
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.float32.rawValue)
                Self.appendF32(&buf, f)
            case .stringArray(let arr):
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.array.rawValue)
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.string.rawValue)
                Self.appendU64(&buf, UInt64(arr.count))
                for s in arr { Self.appendString(&buf, s) }
            case .int32Array(let arr):
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.array.rawValue)
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.int32.rawValue)
                Self.appendU64(&buf, UInt64(arr.count))
                for v in arr { Self.appendI32(&buf, v) }
            case .float32Array(let arr):
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.array.rawValue)
                Self.appendU32(&buf, ZigveeGGUFKernel.ValueType.float32.rawValue)
                Self.appendU64(&buf, UInt64(arr.count))
                for v in arr { Self.appendF32(&buf, v) }
            default:
                break
            }
        }

        // Tensor info headers with aligned relative offsets
        var relOffset: UInt64 = 0
        for t in finalTensors {
            Self.appendString(&buf, t.name)
            Self.appendU32(&buf, UInt32(t.dims.count))
            for d in t.dims { Self.appendU64(&buf, UInt64(d)) }
            Self.appendU32(&buf, t.type.rawValue)
            Self.appendU64(&buf, relOffset)
            relOffset = UInt64(ZigveeGGUFKernel.alignUp(Int(relOffset) + t.bytes.count))
        }

        // Pad to alignment before tensor data section
        let padHeader = ZigveeGGUFKernel.alignUp(buf.count) - buf.count
        if padHeader > 0 { buf.append(Data(repeating: 0, count: padHeader)) }

        for t in finalTensors {
            buf.append(t.bytes)
            let pad = ZigveeGGUFKernel.alignUp(t.bytes.count) - t.bytes.count
            if pad > 0 { buf.append(Data(repeating: 0, count: pad)) }
        }
        return buf
    }

    func write(to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try serialize().write(to: url, options: .atomic)
    }
}

struct ZigveeGGUFTensorInfo {
    let name: String
    let dims: [Int]
    let type: UInt32
    let offset: UInt64
}

final class ZigveeGGUFReader {
    let fileVersion: UInt32
    let tensorCount: UInt64
    let metadata: [String: ZigveeGGUFValue]
    let tensors: [ZigveeGGUFTensorInfo]
    let tensorDataOffset: Int
    private let fileData: Data

    private init(
        fileVersion: UInt32,
        tensorCount: UInt64,
        metadata: [String: ZigveeGGUFValue],
        tensors: [ZigveeGGUFTensorInfo],
        tensorDataOffset: Int,
        fileData: Data
    ) {
        self.fileVersion = fileVersion
        self.tensorCount = tensorCount
        self.metadata = metadata
        self.tensors = tensors
        self.tensorDataOffset = tensorDataOffset
        self.fileData = fileData
    }

    static func load(from url: URL) throws -> ZigveeGGUFReader {
        let data = try Data(contentsOf: url)
        var pos = 0

        func ensure(_ n: Int) throws {
            guard pos + n <= data.count else {
                throw NSError(domain: "ZigveeGGUF", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unexpected EOF reading GGUF at offset \(pos)"])
            }
        }
        func readU8() throws -> UInt8 { try ensure(1); defer { pos += 1 }; return data[pos] }
        func readU16() throws -> UInt16 {
            try ensure(2)
            let v = UInt16(data[pos]) | (UInt16(data[pos + 1]) << 8)
            pos += 2
            return v
        }
        func readU32() throws -> UInt32 {
            try ensure(4)
            let v = UInt32(data[pos])
                | (UInt32(data[pos + 1]) << 8)
                | (UInt32(data[pos + 2]) << 16)
                | (UInt32(data[pos + 3]) << 24)
            pos += 4
            return v
        }
        func readU64() throws -> UInt64 {
            let lo = UInt64(try readU32())
            let hi = UInt64(try readU32())
            return lo | (hi << 32)
        }
        func readString() throws -> String {
            let len = Int(try readU64())
            guard len >= 0 else {
                throw NSError(domain: "ZigveeGGUF", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid GGUF string length"])
            }
            try ensure(len)
            let sub = data.subdata(in: pos..<(pos + len))
            pos += len
            return String(decoding: sub, as: UTF8.self)
        }
        func readValue(_ typeRaw: UInt32) throws -> ZigveeGGUFValue {
            guard let vt = ZigveeGGUFKernel.ValueType(rawValue: typeRaw) else {
                throw NSError(domain: "ZigveeGGUF", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unsupported GGUF value type \(typeRaw)"])
            }
            switch vt {
            case .uint8: return .uint8(try readU8())
            case .int8: return .int8(Int8(bitPattern: try readU8()))
            case .uint16: return .uint16(try readU16())
            case .int16: return .int16(Int16(bitPattern: try readU16()))
            case .uint32: return .uint32(try readU32())
            case .int32: return .int32(Int32(bitPattern: try readU32()))
            case .float32: return .float32(Float(bitPattern: try readU32()))
            case .bool: return .bool((try readU8()) != 0)
            case .string: return .string(try readString())
            case .uint64: return .uint64(try readU64())
            case .int64: return .int64(Int64(bitPattern: try readU64()))
            case .float64: return .float64(Double(bitPattern: try readU64()))
            case .array:
                let elemType = try readU32()
                let count = Int(try readU64())
                if elemType == ZigveeGGUFKernel.ValueType.string.rawValue {
                    var arr: [String] = []
                    arr.reserveCapacity(count)
                    for _ in 0..<count { arr.append(try readString()) }
                    return .stringArray(arr)
                } else if elemType == ZigveeGGUFKernel.ValueType.int32.rawValue {
                    var arr: [Int32] = []
                    arr.reserveCapacity(count)
                    for _ in 0..<count { arr.append(Int32(bitPattern: try readU32())) }
                    return .int32Array(arr)
                } else if elemType == ZigveeGGUFKernel.ValueType.float32.rawValue {
                    var arr: [Float] = []
                    arr.reserveCapacity(count)
                    for _ in 0..<count { arr.append(Float(bitPattern: try readU32())) }
                    return .float32Array(arr)
                } else {
                    var arr: [ZigveeGGUFValue] = []
                    arr.reserveCapacity(count)
                    for _ in 0..<count { arr.append(try readValue(elemType)) }
                    return .rawArray(arr)
                }
            }
        }

        let magic = try readU32()
        guard magic == ZigveeGGUFKernel.magic else {
            throw NSError(domain: "ZigveeGGUF", code: 5, userInfo: [NSLocalizedDescriptionKey: "Not a valid GGUF file (bad magic)"])
        }
        let version = try readU32()
        let tensorCount = try readU64()
        let kvCount = try readU64()

        var meta: [String: ZigveeGGUFValue] = [:]
        meta.reserveCapacity(Int(kvCount))
        for _ in 0..<Int(kvCount) {
            let key = try readString()
            let vt = try readU32()
            meta[key] = try readValue(vt)
        }

        var tensorInfos: [ZigveeGGUFTensorInfo] = []
        tensorInfos.reserveCapacity(Int(tensorCount))
        for _ in 0..<Int(tensorCount) {
            let name = try readString()
            let ndims = Int(try readU32())
            var dims: [Int] = []
            dims.reserveCapacity(ndims)
            for _ in 0..<ndims { dims.append(Int(try readU64())) }
            let ttype = try readU32()
            let off = try readU64()
            tensorInfos.append(.init(name: name, dims: dims, type: ttype, offset: off))
        }

        let dataOffset = ZigveeGGUFKernel.alignUp(pos)
        return ZigveeGGUFReader(
            fileVersion: version,
            tensorCount: tensorCount,
            metadata: meta,
            tensors: tensorInfos,
            tensorDataOffset: dataOffset,
            fileData: data
        )
    }

    func string(_ key: String) -> String? {
        if case .string(let s)? = metadata[key] { return s }
        return nil
    }

    func uint32(_ key: String) -> UInt32? {
        if case .uint32(let u)? = metadata[key] { return u }
        return nil
    }

    func uint64(_ key: String) -> UInt64? {
        if case .uint64(let u)? = metadata[key] { return u }
        return nil
    }

    func float32(_ key: String) -> Float? {
        if case .float32(let f)? = metadata[key] { return f }
        return nil
    }

    func stringArray(_ key: String) -> [String]? {
        if case .stringArray(let arr)? = metadata[key] { return arr }
        return nil
    }

    func readTensorAsFloats(named name: String) throws -> [Float] {
        guard let info = tensors.first(where: { $0.name == name }) else {
            throw NSError(domain: "ZigveeGGUF", code: 6, userInfo: [NSLocalizedDescriptionKey: "Missing tensor \(name)"])
        }
        let count = info.dims.reduce(1, *)
        let start = tensorDataOffset + Int(info.offset)
        if info.type == ZigveeGGUFKernel.TensorType.f32.rawValue {
            guard start + count * 4 <= fileData.count else {
                throw NSError(domain: "ZigveeGGUF", code: 7, userInfo: [NSLocalizedDescriptionKey: "Tensor \(name) out of bounds"])
            }
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let p = start + i * 4
                let bits = UInt32(fileData[p])
                    | (UInt32(fileData[p + 1]) << 8)
                    | (UInt32(fileData[p + 2]) << 16)
                    | (UInt32(fileData[p + 3]) << 24)
                out[i] = Float(bitPattern: bits)
            }
            return out
        } else if info.type == ZigveeGGUFKernel.TensorType.f16.rawValue {
            guard start + count * 2 <= fileData.count else {
                throw NSError(domain: "ZigveeGGUF", code: 7, userInfo: [NSLocalizedDescriptionKey: "Tensor \(name) out of bounds"])
            }
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let p = start + i * 2
                let bits = UInt16(fileData[p]) | (UInt16(fileData[p + 1]) << 8)
                out[i] = ZigveeGGUFKernel.float16BitsToFloat32(bits)
            }
            return out
        }
        throw NSError(domain: "ZigveeGGUF", code: 8, userInfo: [NSLocalizedDescriptionKey: "Unsupported tensor type \(info.type) for \(name)"])
    }
}

// MARK: - Cross-Platform Gzip Helpers (RFC 1952)

enum ZigveeGzip {
    static func compress(_ input: Data) throws -> Data {
        #if os(Windows)
        return try runPowerShellGzip(input, decompress: false)
        #else
        return try runPosixGzip(input, args: ["-c", "-n"])
        #endif
    }

    static func decompress(_ input: Data) throws -> Data {
        #if os(Windows)
        return try runPowerShellGzip(input, decompress: true)
        #else
        return try runPosixGzip(input, args: ["-d", "-c"])
        #endif
    }

    #if !os(Windows)
    private static func runPosixGzip(_ input: Data, args: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["gzip"] + args
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()

        let box = DataBox()
        let grp = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: grp) {
            box.data = outPipe.fileHandleForReading.readDataToEndOfFile()
        }
        inPipe.fileHandleForWriting.write(input)
        try? inPipe.fileHandleForWriting.close()
        proc.waitUntilExit()
        grp.wait()
        guard proc.terminationStatus == 0 else {
            let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw NSError(domain: "ZigveeGzip", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "gzip failed: \(err)"])
        }
        return box.data
    }
    #else
    private static func runPowerShellGzip(_ input: Data, decompress: Bool) throws -> Data {
        let tmpIn = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-\(UUID().uuidString).in")
        let tmpOut = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-\(UUID().uuidString).out")
        defer {
            try? FileManager.default.removeItem(at: tmpIn)
            try? FileManager.default.removeItem(at: tmpOut)
        }
        try input.write(to: tmpIn)
        let script = decompress
            ? "$i=[IO.File]::OpenRead('\(tmpIn.path)');$g=New-Object IO.Compression.GZipStream($i,[IO.Compression.CompressionMode]::Decompress);$o=[IO.File]::Create('\(tmpOut.path)');$g.CopyTo($o);$o.Close();$g.Close();$i.Close()"
            : "$i=[IO.File]::OpenRead('\(tmpIn.path)');$o=[IO.File]::Create('\(tmpOut.path)');$g=New-Object IO.Compression.GZipStream($o,[IO.Compression.CompressionMode]::Compress);$i.CopyTo($g);$g.Close();$o.Close();$i.Close()"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "powershell.exe")
        proc.arguments = ["-NoProfile", "-Command", script]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "ZigveeGzip", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "PowerShell GZipStream failed"])
        }
        return try Data(contentsOf: tmpOut)
    }
    #endif

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }
}

// MARK: - 100% Swift AIML Engine (Categories, Wildcards, Predicates, Tags)

struct AIMLCategory: Codable, Equatable, Sendable {
    var pattern: String
    var that: String
    var topic: String
    var path: String
    var templateXml: String
    var source: String

    enum CodingKeys: String, CodingKey {
        case pattern, that, topic, path
        case templateXml = "template_xml"
        case source
    }
}

enum AIMLXMLHelper {
    static func normalizePattern(_ raw: String) -> String {
        let noTags = raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let decoded = decodeEntities(noTags)
        let cleaned = decoded.uppercased().replacingOccurrences(of: #"[^A-Z0-9*_ ]+"#, with: " ", options: .regularExpression)
        return cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func normalizeInput(_ raw: String) -> String {
        let cleaned = raw.uppercased().replacingOccurrences(of: #"[^A-Z0-9 ]+"#, with: " ", options: .regularExpression)
        return cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&rsquo;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&") // last, so "&amp;lt;" becomes "&lt;" and not "<"
    }

    static func escapeXMLText(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Parses `<category>` elements (including optional enclosing `<topic name="...">`) from raw AIML XML.
    static func parseCategories(from xml: String, source: String) -> [AIMLCategory] {
        // Strip XML comments
        let stripped = xml.replacingOccurrences(of: #"<!--[\s\S]*?-->"#, with: "", options: .regularExpression)
        var out: [AIMLCategory] = []

        // Parse top-level or topic-wrapped categories
        guard let catRe = try? NSRegularExpression(pattern: #"<category\b[^>]*>([\s\S]*?)</category>"#, options: [.caseInsensitive]),
              let patRe = try? NSRegularExpression(pattern: #"<pattern\b[^>]*>([\s\S]*?)</pattern>"#, options: [.caseInsensitive]),
              let thatRe = try? NSRegularExpression(pattern: #"<that\b[^>]*>([\s\S]*?)</that>"#, options: [.caseInsensitive]),
              let tmplRe = try? NSRegularExpression(pattern: #"<template\b[^>]*>([\s\S]*?)</template>"#, options: [.caseInsensitive]),
              let topicRe = try? NSRegularExpression(pattern: #"<topic\b[^>]*\bname\s*=\s*["']([^"']+)["'][^>]*>([\s\S]*?)</topic>"#, options: [.caseInsensitive]) else {
            return []
        }

        // Map topic ranges so categories inside <topic> inherit their topic name
        let ns = stripped as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var topicRanges: [(NSRange, String)] = []
        for tm in topicRe.matches(in: stripped, range: fullRange) where tm.numberOfRanges >= 3 {
            let tName = normalizePattern(ns.substring(with: tm.range(at: 1)))
            topicRanges.append((tm.range(at: 2), tName.isEmpty ? "*" : tName))
        }

        func topicForLocation(_ loc: Int) -> String {
            for (r, name) in topicRanges where loc >= r.location && loc < r.location + r.length {
                return name
            }
            return "*"
        }

        for m in catRe.matches(in: stripped, range: fullRange) where m.numberOfRanges >= 2 {
            let body = ns.substring(with: m.range(at: 1))
            let bns = body as NSString
            let br = NSRange(location: 0, length: bns.length)
            guard let pm = patRe.firstMatch(in: body, range: br), pm.numberOfRanges >= 2,
                  let tm = tmplRe.firstMatch(in: body, range: br), tm.numberOfRanges >= 2 else { continue }
            let pattern = normalizePattern(bns.substring(with: pm.range(at: 1)))
            guard !pattern.isEmpty else { continue }
            var that = "*"
            if let thm = thatRe.firstMatch(in: body, range: br), thm.numberOfRanges >= 2 {
                let parsedThat = normalizePattern(bns.substring(with: thm.range(at: 1)))
                if !parsedThat.isEmpty { that = parsedThat }
            }
            let topic = topicForLocation(m.range.location)
            let tmplXML = bns.substring(with: tm.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(AIMLCategory(
                pattern: pattern,
                that: that,
                topic: topic,
                path: "\(pattern) <that> \(that) <topic> \(topic)",
                templateXml: tmplXML,
                source: source
            ))
        }
        return out
    }

    static func parseSettingsXML(at url: URL) -> [String: String] {
        guard let xml = try? String(contentsOf: url, encoding: .utf8),
              let re = try? NSRegularExpression(pattern: #"<item\s+name="([^"]+)"\s+value="([^"]*)"\s*/?>"#, options: [.caseInsensitive]) else {
            return [:]
        }
        var dict: [String: String] = [:]
        let ns = xml as NSString
        for m in re.matches(in: xml, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges >= 3 {
            dict[ns.substring(with: m.range(at: 1)).lowercased()] = decodeEntities(ns.substring(with: m.range(at: 2)))
        }
        return dict
    }
}

final class AIMLBotEngine {
    private final class TrieNode {
        var children: [String: TrieNode] = [:]
        var category: AIMLCategory? = nil
    }

    private let root = TrieNode()
    private(set) var categoryCount: Int = 0
    var botProperties: [String: String] = [
        "name": "Zigvee",
        "botmaster": "Brandon McClain",
        "master": "Brandon McClain",
        "author": "Zigvee LLC",
        "version": "1.0",
        "website": "https://zigvee.com",
        "personality": "witty and a little sarcastic, but reliable",
        "honesty": "90",
        "humor": "70",
        "discretion": "80",
        "trust": "75"
    ]
    var predicates: [String: String] = [
        "name": "friend",
        "topic": "*",
        "honesty": "90",
        "humor": "70",
        "discretion": "80",
        "trust": "75"
    ]
    private var lastBotOutput: String = "*"

    func loadConfig(from configDir: URL) {
        let settings = AIMLXMLHelper.parseSettingsXML(at: configDir.appendingPathComponent("Settings.xml"))
        for (k, v) in settings { botProperties[k] = v }
        let defaults = AIMLXMLHelper.parseSettingsXML(at: configDir.appendingPathComponent("DefaultPredicates.xml"))
        for (k, v) in defaults { predicates[k] = v }
        for dial in ["honesty", "humor", "discretion", "trust"] {
            if predicates[dial] == nil, let v = botProperties[dial] { predicates[dial] = v }
        }
    }

    func addCategories(_ categories: [AIMLCategory]) {
        for cat in categories {
            let tokens = cat.pattern.split(separator: " ").map(String.init)
            guard !tokens.isEmpty else { continue }
            var node = root
            for tok in tokens {
                if let next = node.children[tok] {
                    node = next
                } else {
                    let created = TrieNode()
                    node.children[tok] = created
                    node = created
                }
            }
            if node.category == nil { categoryCount += 1 }
            node.category = cat // later files override earlier duplicates (e.g. zigvee.aiml wins!)
        }
    }

    func loadDirectory(_ aimlDir: URL) throws -> Int {
        let files = (try FileManager.default.contentsOfDirectory(at: aimlDir, includingPropertiesForKeys: nil))
            .filter { $0.pathExtension.lowercased() == "aiml" }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
        var loadedFiles = 0
        var personaFile: URL? = nil
        for f in files {
            if f.lastPathComponent.lowercased() == "zigvee.aiml" {
                personaFile = f
                continue
            }
            if let xml = try? String(contentsOf: f, encoding: .utf8) {
                addCategories(AIMLXMLHelper.parseCategories(from: xml, source: f.lastPathComponent))
                loadedFiles += 1
            }
        }
        // Load zigvee.aiml LAST so Zigvee's persona always wins over generic ALICE patterns
        if let pf = personaFile, let xml = try? String(contentsOf: pf, encoding: .utf8) {
            addCategories(AIMLXMLHelper.parseCategories(from: xml, source: pf.lastPathComponent))
            loadedFiles += 1
        }
        return loadedFiles
    }

    func respond(to input: String) -> String {
        let reply = evaluateInput(input, depth: 0)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalReply = reply.isEmpty ? "I don't have an answer for that yet." : reply
        lastBotOutput = AIMLXMLHelper.normalizeInput(finalReply)
        return finalReply
    }

    private func evaluateInput(_ raw: String, depth: Int) -> String {
        guard depth < 12 else { return "" }
        let norm = AIMLXMLHelper.normalizeInput(raw)
        let words = norm.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return "" }

        var stars: [String] = []
        guard let cat = matchTrie(node: root, words: words, index: 0, stars: &stars) else {
            return "I'm listening, though I don't have a pattern for that yet."
        }
        return renderTemplate(cat.templateXml, stars: stars, depth: depth)
    }

    /// AIML precedence: `_` (highest) -> exact word -> `*` (lowest).
    private func matchTrie(node: TrieNode, words: [String], index: Int, stars: inout [String]) -> AIMLCategory? {
        if index == words.count {
            return node.category
        }
        let word = words[index]

        // 1. High-priority `_` wildcard (matches 1+ words)
        if let under = node.children["_"] {
            for endIdx in stride(from: words.count, through: index + 1, by: -1) {
                var subStars = stars
                subStars.append(words[index..<endIdx].joined(separator: " "))
                if let hit = matchTrie(node: under, words: words, index: endIdx, stars: &subStars) {
                    stars = subStars
                    return hit
                }
            }
        }

        // 2. Exact word match
        if let exact = node.children[word] {
            var subStars = stars
            if let hit = matchTrie(node: exact, words: words, index: index + 1, stars: &subStars) {
                stars = subStars
                return hit
            }
        }

        // 3. Standard `*` wildcard (matches 1+ words)
        if let wild = node.children["*"] {
            for endIdx in stride(from: words.count, through: index + 1, by: -1) {
                var subStars = stars
                subStars.append(words[index..<endIdx].joined(separator: " "))
                if let hit = matchTrie(node: wild, words: words, index: endIdx, stars: &subStars) {
                    stars = subStars
                    return hit
                }
            }
        }

        return nil
    }

    private func renderTemplate(_ tmpl: String, stars: [String], depth: Int) -> String {
        var s = tmpl

        // 1. Resolve <random><li>...</li></random> first so we don't evaluate unchosen branches
        if let randRe = try? NSRegularExpression(pattern: #"<random\b[^>]*>([\s\S]*?)</random>"#, options: [.caseInsensitive]),
           let liRe = try? NSRegularExpression(pattern: #"<li\b[^>]*>([\s\S]*?)</li>"#, options: [.caseInsensitive]) {
            while let m = randRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                let inner = ns.substring(with: m.range(at: 1))
                let ins = inner as NSString
                let items = liRe.matches(in: inner, range: NSRange(location: 0, length: ins.length))
                    .map { ins.substring(with: $0.range(at: 1)) }
                let chosen = items.isEmpty ? "" : items[Int.random(in: 0..<items.count)]
                s = ns.replacingCharacters(in: m.range, with: chosen)
            }
        }

        // 2. <star/> and <star index="N"/>
        if let starRe = try? NSRegularExpression(pattern: #"<star(?:\s+index="(\d+)")?\s*/?>"#, options: [.caseInsensitive]) {
            while let m = starRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                let idx = (m.numberOfRanges >= 2 && m.range(at: 1).location != NSNotFound)
                    ? max(1, Int(ns.substring(with: m.range(at: 1))) ?? 1)
                    : 1
                let val = (idx - 1 < stars.count) ? stars[idx - 1].lowercased() : ""
                s = ns.replacingCharacters(in: m.range, with: val)
            }
        }

        // 3. <sr/> shorthand for <srai><star/></srai>
        if s.range(of: "<sr/>", options: .caseInsensitive) != nil {
            let star0 = stars.first ?? ""
            let sub = evaluateInput(star0, depth: depth + 1)
            s = s.replacingOccurrences(of: #"<sr\s*/?>"#, with: sub, options: [.regularExpression, .caseInsensitive])
        }

        // 4. <bot name="..."/>
        if let botRe = try? NSRegularExpression(pattern: #"<bot\s+name="([^"]+)"\s*/?>"#, options: [.caseInsensitive]) {
            while let m = botRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                let key = ns.substring(with: m.range(at: 1)).lowercased()
                let val = botProperties[key] ?? ""
                s = ns.replacingCharacters(in: m.range, with: val)
            }
        }

        // 5. <think>...</think> — evaluate inner <set> side-effects, output empty string
        if let thinkRe = try? NSRegularExpression(pattern: #"<think\b[^>]*>([\s\S]*?)</think>"#, options: [.caseInsensitive]) {
            while let m = thinkRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                _ = renderTemplate(ns.substring(with: m.range(at: 1)), stars: stars, depth: depth + 1)
                s = ns.replacingCharacters(in: m.range, with: "")
            }
        }

        // 6. <set name="...">value</set>
        if let setRe = try? NSRegularExpression(pattern: #"<set\s+name="([^"]+)">([\s\S]*?)</set>"#, options: [.caseInsensitive]) {
            while let m = setRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                let key = ns.substring(with: m.range(at: 1)).lowercased()
                let val = renderTemplate(ns.substring(with: m.range(at: 2)), stars: stars, depth: depth + 1)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                predicates[key] = val
                s = ns.replacingCharacters(in: m.range, with: val)
            }
        }

        // 7. <get name="..."/>
        if let getRe = try? NSRegularExpression(pattern: #"<get\s+name="([^"]+)"\s*/?>"#, options: [.caseInsensitive]) {
            while let m = getRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                let key = ns.substring(with: m.range(at: 1)).lowercased()
                let val = predicates[key] ?? botProperties[key] ?? "unknown"
                s = ns.replacingCharacters(in: m.range, with: val)
            }
        }

        // 8. <srai>...</srai>
        if let sraiRe = try? NSRegularExpression(pattern: #"<srai\b[^>]*>([\s\S]*?)</srai>"#, options: [.caseInsensitive]) {
            while let m = sraiRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                let inner = renderTemplate(ns.substring(with: m.range(at: 1)), stars: stars, depth: depth + 1)
                let sub = evaluateInput(inner, depth: depth + 1)
                s = ns.replacingCharacters(in: m.range, with: sub)
            }
        }

        // 9. Simple formatting & utility tags
        if let upRe = try? NSRegularExpression(pattern: #"<uppercase>([\s\S]*?)</uppercase>"#, options: [.caseInsensitive]) {
            while let m = upRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                s = ns.replacingCharacters(in: m.range, with: ns.substring(with: m.range(at: 1)).uppercased())
            }
        }
        if let loRe = try? NSRegularExpression(pattern: #"<lowercase>([\s\S]*?)</lowercase>"#, options: [.caseInsensitive]) {
            while let m = loRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                s = ns.replacingCharacters(in: m.range, with: ns.substring(with: m.range(at: 1)).lowercased())
            }
        }
        if let fmRe = try? NSRegularExpression(pattern: #"<formal>([\s\S]*?)</formal>"#, options: [.caseInsensitive]) {
            while let m = fmRe.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                s = ns.replacingCharacters(in: m.range, with: ns.substring(with: m.range(at: 1)).capitalized)
            }
        }
        let nowFmt = DateFormatter()
        nowFmt.dateStyle = .medium
        nowFmt.timeStyle = .short
        s = s.replacingOccurrences(of: #"<date\s*/?>"#, with: nowFmt.string(from: Date()), options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"<version\s*/?>"#, with: AppMetadata.version, options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"<size\s*/?>"#, with: "\(categoryCount)", options: [.regularExpression, .caseInsensitive])

        // Strip any remaining unimplemented XML tags while preserving their inner text
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return AIMLXMLHelper.decodeEntities(s)
    }
}

// MARK: - AIML GGUF Knowledge Packs (`zigvee -aiml -pack|-unpack|-info|-wtest`)

enum ZigveeAIMLPack {
    static let payloadFormat = "json+gzip+base64"
    static let chunkSize = 120_000
    static let defaultModelName = "zigvee-aiml-knowledgepack"

    struct Payload: Codable {
        var formatVersion: Int = 1
        var createdUtc: String
        var sourceAimlDir: String
        var sourceFileCount: Int
        var categoryCount: Int
        var parseWarningCount: Int
        var parseWarnings: [String]
        var categories: [AIMLCategory]

        enum CodingKeys: String, CodingKey {
            case formatVersion = "format_version"
            case createdUtc = "created_utc"
            case sourceAimlDir = "source_aiml_dir"
            case sourceFileCount = "source_file_count"
            case categoryCount = "category_count"
            case parseWarningCount = "parse_warning_count"
            case parseWarnings = "parse_warnings"
            case categories
        }
    }

    static func defaultBaseDirectory() -> URL {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        if FileManager.default.fileExists(atPath: cwd.appendingPathComponent("aiml").path) {
            return cwd
        }
        let exeDir = URL(fileURLWithPath: CommandLine.arguments.first ?? ".").deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: exeDir.appendingPathComponent("aiml").path) {
            return exeDir
        }
        return cwd
    }

    static func isAIMLPack(at url: URL) -> Bool {
        guard let r = try? ZigveeGGUFReader.load(from: url) else { return false }
        return r.string("zigvee.aiml.payload.format") != nil || r.string("sambot.aiml.payload.format") != nil
    }

    static func pack(aimlDir: URL, outURL: URL, modelName: String = defaultModelName) throws -> (files: Int, categories: Int, rawBytes: Int, gzBytes: Int, chunks: Int, sha256: String, ggufBytes: Int) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: aimlDir.path) else {
            throw NSError(domain: "ZigveeAIMLPack", code: 2, userInfo: [NSLocalizedDescriptionKey: "AIML directory not found: \(aimlDir.path)"])
        }
        let files = (try fm.contentsOfDirectory(at: aimlDir, includingPropertiesForKeys: nil))
            .filter { $0.pathExtension.lowercased() == "aiml" }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
        guard !files.isEmpty else {
            throw NSError(domain: "ZigveeAIMLPack", code: 2, userInfo: [NSLocalizedDescriptionKey: "No .aiml files found under \(aimlDir.path)"])
        }

        var categories: [AIMLCategory] = []
        var warnings: [String] = []
        for f in files {
            guard let xml = try? String(contentsOf: f, encoding: .utf8) else {
                warnings.append("Unreadable file: \(f.lastPathComponent)")
                continue
            }
            let parsed = AIMLXMLHelper.parseCategories(from: xml, source: f.lastPathComponent)
            if parsed.isEmpty { warnings.append("No categories in \(f.lastPathComponent)") }
            categories.append(contentsOf: parsed)
        }
        guard !categories.isEmpty else {
            throw NSError(domain: "ZigveeAIMLPack", code: 1, userInfo: [NSLocalizedDescriptionKey: "No AIML categories extracted from \(aimlDir.path)"])
        }

        let iso = ISO8601DateFormatter()
        let payload = Payload(
            createdUtc: iso.string(from: Date()),
            sourceAimlDir: aimlDir.path,
            sourceFileCount: files.count,
            categoryCount: categories.count,
            parseWarningCount: warnings.count,
            parseWarnings: Array(warnings.prefix(100)),
            categories: categories
        )
        let enc = JSONEncoder()
        let raw = try enc.encode(payload)
        let gz = try ZigveeGzip.compress(raw)
        let b64 = gz.base64EncodedString()
        var chunks: [String] = []
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let next = b64.index(idx, offsetBy: chunkSize, limitedBy: b64.endIndex) ?? b64.endIndex
            chunks.append(String(b64[idx..<next]))
            idx = next
        }
        let sha = ZigveeCrypto.toHex(ZigveeCrypto.sha256(Array(raw))).lowercased()

        let w = ZigveeGGUFWriter()
            .stubTensorName("zigvee.aiml.stub")
            .addString("general.architecture", "llama")
            .addString("general.type", "adapter")
            .addString("general.name", modelName)
            .addString("general.author", "Zigvee LLC")
            .addString("general.description", "AIML knowledge pack exported by Zigvee.")
            .addString("zigvee.aiml.source_dir", aimlDir.path)
            .addUInt32("zigvee.aiml.file_count", UInt32(files.count))
            .addUInt32("zigvee.aiml.category_count", UInt32(categories.count))
            .addUInt32("zigvee.aiml.parse_warning_count", UInt32(warnings.count))
            .addString("zigvee.aiml.payload.format", payloadFormat)
            .addUInt64("zigvee.aiml.payload.raw_bytes", UInt64(raw.count))
            .addUInt64("zigvee.aiml.payload.compressed_bytes", UInt64(gz.count))
            .addUInt32("zigvee.aiml.payload.chunk_count", UInt32(chunks.count))
            .addString("zigvee.aiml.payload.sha256", sha)

        for (i, c) in chunks.enumerated() {
            w.addString(String(format: "zigvee.aiml.payload.chunk.%04d", i), c)
        }
        w.addString("tokenizer.ggml.model", "none")
            .addString("tokenizer.ggml.pre", "none")
            .addStringArray("tokenizer.ggml.tokens", ["<unk>"])
            .addInt32Array("tokenizer.ggml.token_type", [2])
            .addFloat32Array("tokenizer.ggml.scores", [0.0])

        try w.write(to: outURL)
        let sz = (try? fm.attributesOfItem(atPath: outURL.path)[.size] as? Int) ?? 0
        return (files.count, categories.count, raw.count, gz.count, chunks.count, sha, sz)
    }

    static func readCategories(from ggufURL: URL) throws -> (reader: ZigveeGGUFReader, categories: [AIMLCategory], sha256: String, prefix: String) {
        let r = try ZigveeGGUFReader.load(from: ggufURL)
        let prefix = r.string("zigvee.aiml.payload.format") != nil ? "zigvee.aiml" : "sambot.aiml"
        guard let chunkCount = r.uint32("\(prefix).payload.chunk_count"), chunkCount > 0 else {
            throw NSError(domain: "ZigveeAIMLPack", code: 3, userInfo: [NSLocalizedDescriptionKey: "Not a valid Zigvee AIML GGUF pack (missing payload chunks)"])
        }
        var b64 = ""
        for i in 0..<Int(chunkCount) {
            let key = String(format: "\(prefix).payload.chunk.%04d", i)
            guard let part = r.string(key) else {
                throw NSError(domain: "ZigveeAIMLPack", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing payload chunk \(key)"])
            }
            b64.append(part)
        }
        guard let gz = Data(base64Encoded: b64) else {
            throw NSError(domain: "ZigveeAIMLPack", code: 5, userInfo: [NSLocalizedDescriptionKey: "Corrupt base64 payload in AIML GGUF pack"])
        }
        let raw = try ZigveeGzip.decompress(gz)
        let actualSha = ZigveeCrypto.toHex(ZigveeCrypto.sha256(Array(raw))).lowercased()
        if let expected = r.string("\(prefix).payload.sha256")?.lowercased(), !expected.isEmpty, expected != actualSha {
            throw NSError(domain: "ZigveeAIMLPack", code: 6, userInfo: [NSLocalizedDescriptionKey: "SHA-256 mismatch: expected \(expected), got \(actualSha)"])
        }
        let payload = try JSONDecoder().decode(Payload.self, from: raw)
        return (r, payload.categories, actualSha, prefix)
    }

    static func unpack(ggufURL: URL, outDir: URL) throws -> (files: Int, categories: Int) {
        let (_, categories, _, _) = try readCategories(from: ggufURL)
        let fm = FileManager.default
        if fm.fileExists(atPath: outDir.path) { try fm.removeItem(at: outDir) }
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        var grouped: [String: [AIMLCategory]] = [:]
        for c in categories {
            let fname = c.source.isEmpty ? "unpacked.aiml" : URL(fileURLWithPath: c.source).lastPathComponent
            grouped[fname, default: []].append(c)
        }
        for (fname, cats) in grouped.sorted(by: { $0.key < $1.key }) {
            var lines: [String] = [
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                "<aiml version=\"1.0.1\">"
            ]
            for c in cats {
                let thatPart = (c.that != "*" && !c.that.isEmpty) ? "<that>\(AIMLXMLHelper.escapeXMLText(c.that))</that>" : ""
                lines.append("  <category><pattern>\(AIMLXMLHelper.escapeXMLText(c.pattern))</pattern>\(thatPart)<template>\(c.templateXml)</template></category>")
            }
            lines.append("</aiml>\n")
            try lines.joined(separator: "\n").write(to: outDir.appendingPathComponent(fname), atomically: true, encoding: .utf8)
        }
        return (grouped.count, categories.count)
    }

    static func runWeightTest(outURL: URL) throws -> Int {
        var emb = [Float](repeating: 0, count: 6 * 4)
        for i in 0..<emb.count { emb[i] = Float(i - emb.count / 2) * 0.01 }
        var norm = [Float](repeating: 0, count: 4)
        for i in 0..<norm.count { norm[i] = 1.0 + Float(i) * 0.1 }

        let w = ZigveeGGUFWriter()
            .addString("general.architecture", "llama")
            .addString("general.name", "zigvee-weight-test")
            .addUInt32("llama.embedding_length", 4)
            .addUInt32("llama.block_count", 0)
        try w.addTensorF16(name: "token_embd.weight", dims: [4, 6], data: emb)
        try w.addTensorF32(name: "output_norm.weight", dims: [4], data: norm)
        try w.write(to: outURL)
        return (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int) ?? 0
    }

    static func runCLI(_ args: [String]) -> Int32 {
        func has(_ names: String...) -> Bool {
            args.contains { a in names.contains { $0.caseInsensitiveCompare(a) == .orderedSame } }
        }
        func opt(_ name: String) -> String? {
            for i in 0..<max(0, args.count - 1) where args[i].caseInsensitiveCompare(name) == .orderedSame {
                return args[i + 1]
            }
            return nil
        }

        let base = defaultBaseDirectory()
        do {
            if has("-pack", "--pack", "-train", "--train") {
                let dir = opt("--dir").map(expandPath) ?? base.appendingPathComponent("aiml")
                let out = opt("--out").map(expandPath) ?? base.appendingPathComponent("zigvee.gguf")
                let name = opt("--name") ?? defaultModelName
                let r = try pack(aimlDir: dir, outURL: out, modelName: name)
                TerminalIO.writeOut("""
                  zigvee AIML pack -> \(out.path)
                  source dir   : \(dir.path)
                  aiml files   : \(r.files)
                  categories   : \(r.categories)
                  payload      : \(r.rawBytes) raw -> \(r.gzBytes) gz (\(r.chunks) chunk(s))
                  sha256(raw)  : \(r.sha256)
                  gguf size    : \(r.ggufBytes) bytes\n
                """)
                return 0
            }
            if has("-unpack", "--unpack", "-extract", "--extract") {
                guard let g = opt("--gguf") else {
                    TerminalIO.writeErr("aiml -unpack: --gguf <file> is required\n")
                    return 2
                }
                let outDir = opt("--out").map(expandPath) ?? base.appendingPathComponent("aiml_unpacked")
                let r = try unpack(ggufURL: expandPath(g), outDir: outDir)
                TerminalIO.writeOut("  unpacked \(r.categories) categories into \(r.files) file(s)\n  output dir: \(outDir.path)\n")
                return 0
            }
            if has("-info", "--info") {
                guard let g = opt("--gguf") else {
                    TerminalIO.writeErr("aiml -info: --gguf <file> is required\n")
                    return 2
                }
                let ggufURL = expandPath(g)
                let (r, cats, sha, prefix) = try readCategories(from: ggufURL)
                let sz = (try? FileManager.default.attributesOfItem(atPath: ggufURL.path)[.size] as? Int) ?? 0
                TerminalIO.writeOut("""
                  file        : \(ggufURL.path) (\(sz) bytes)
                  gguf version: \(r.fileVersion)  tensors: \(r.tensorCount)  kv: \(r.metadata.count)
                  name        : \(r.string("general.name") ?? "(n/a)")
                  source dir  : \(r.string("\(prefix).source_dir") ?? "(n/a)")
                  files       : \(r.uint32("\(prefix).file_count") ?? 0)
                  categories  : \(r.uint32("\(prefix).category_count") ?? UInt32(cats.count))
                  format      : \(r.string("\(prefix).payload.format") ?? "(n/a)")
                  raw bytes   : \(r.uint64("\(prefix).payload.raw_bytes") ?? 0)
                  chunks      : \(r.uint32("\(prefix).payload.chunk_count") ?? 0)
                  sha256(raw) : \(sha)
                  verify      : OK - payload decoded, \(cats.count) categories, sha256 matches\n
                """)
                return 0
            }
            if has("-wtest", "--weight-test") {
                let out = opt("--out").map(expandPath) ?? base.appendingPathComponent("weight_test.gguf")
                let sz = try runWeightTest(outURL: out)
                TerminalIO.writeOut("  wrote weighted GGUF: \(out.path) (\(sz) bytes)\n  tensors: token_embd.weight F16 [4,6], output_norm.weight F32 [4]\n")
                return 0
            }
        } catch {
            TerminalIO.writeErr("aiml error: \(error.localizedDescription)\n")
            return 1
        }

        TerminalIO.writeErr("""
        usage:
          zigvee -aiml -pack   [--dir DIR] [--out FILE] [--name NAME]   # build an AIML GGUF pack
          zigvee -aiml -unpack --gguf FILE [--out DIR]                  # extract AIML back out
          zigvee -aiml -info   --gguf FILE                              # show pack metadata & verify SHA-256
          zigvee -aiml -wtest  [--out FILE]                             # dev self-test weighted GGUF writer\n
        """)
        return 2
    }
}

// MARK: - Built-In Cross-Platform OS Shell Escape (`osdrop` / `osexit`)

enum ZigveeOSShell {
    static func run() {
        #if os(Windows)
        let osName = "Windows"
        let nativeHint = "cmd.exe"
        #elseif os(macOS)
        let osName = "macOS"
        let nativeHint = "/bin/sh"
        #else
        let osName = "Linux/Unix"
        let nativeHint = "/bin/sh"
        #endif

        var cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
        TerminalIO.writeOut("\n  -- osdrop: \(osName) shell. Built-ins (cd, pwd, ls/dir, cp, mv, mkdir, cat) work\n")
        TerminalIO.writeOut("     the same on every OS; anything else runs in \(nativeHint). Type 'osexit' to return.\n\n")

        while true {
            TerminalIO.writeOut("os:\(cwd.path)> ")
            guard let raw = readLine() else { TerminalIO.writeOut("\n"); break }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.caseInsensitiveCompare("osexit") == .orderedSame {
                TerminalIO.writeOut("  -- back to chat --\n\n")
                break
            }
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let verb = parts[0].lowercased()
            let fm = FileManager.default

            func resolve(_ p: String) -> URL {
                let clean = p.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if clean.hasPrefix("/") || clean.hasPrefix("~") { return expandPath(clean).standardizedFileURL }
                return cwd.appendingPathComponent(clean).standardizedFileURL
            }

            do {
                switch verb {
                case "pwd":
                    TerminalIO.writeOut("\(cwd.path)\n")
                case "cd":
                    let target = parts.count > 1 ? resolve(parts[1]) : FileManager.default.homeDirectoryForCurrentUser
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: target.path, isDirectory: &isDir), isDir.boolValue {
                        cwd = target
                    } else {
                        TerminalIO.writeOut("  cd: no such directory: \(target.path)\n")
                    }
                case "ls", "dir":
                    let target = parts.count > 1 ? resolve(parts[1]) : cwd
                    let items = (try fm.contentsOfDirectory(atPath: target.path)).sorted()
                    for it in items { TerminalIO.writeOut("  \(it)\n") }
                case "cp", "copy":
                    guard parts.count >= 3 else { TerminalIO.writeOut("  usage: cp <source> <dest>\n"); continue }
                    try fm.copyItem(at: resolve(parts[1]), to: resolve(parts[2]))
                case "mv", "move":
                    guard parts.count >= 3 else { TerminalIO.writeOut("  usage: mv <source> <dest>\n"); continue }
                    try fm.moveItem(at: resolve(parts[1]), to: resolve(parts[2]))
                case "mkdir":
                    guard parts.count >= 2 else { TerminalIO.writeOut("  usage: mkdir <dir>\n"); continue }
                    try fm.createDirectory(at: resolve(parts[1]), withIntermediateDirectories: true)
                case "cat", "type":
                    guard parts.count >= 2 else { TerminalIO.writeOut("  usage: cat <file>\n"); continue }
                    let text = try String(contentsOf: resolve(parts[1]), encoding: .utf8)
                    TerminalIO.writeOut(text + (text.hasSuffix("\n") ? "" : "\n"))
                default:
                    let proc = Process()
                    proc.currentDirectoryURL = cwd
                    #if os(Windows)
                    proc.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\cmd.exe")
                    proc.arguments = ["/c", line]
                    #else
                    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                    proc.arguments = ["-c", line]
                    #endif
                    let pipe = Pipe()
                    proc.standardOutput = pipe
                    proc.standardError = pipe
                    try proc.run()
                    let out = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    if !out.isEmpty { TerminalIO.writeOut(String(decoding: out, as: UTF8.self)) }
                }
            } catch {
                TerminalIO.writeOut("  \(verb): \(error.localizedDescription)\n")
            }
        }
    }
}

// MARK: - Interactive AIML Chat Console (`zigvee -chat [--gguf FILE]` / `zigvee -chat -llm ...`)

enum ZigveeAIMLChatConsole {
    static func run(_ args: [String]) async -> Int32 {
        func opt(_ names: String...) -> String? {
            for i in 0..<max(0, args.count - 1) {
                if names.contains(where: { $0.caseInsensitiveCompare(args[i]) == .orderedSame }) {
                    return args[i + 1]
                }
            }
            return nil
        }

        // Route `zigvee -chat -llm [--model FILE] [--gpu N] [--ctx N]` into native GGUF LLM chat
        if args.contains(where: { $0.caseInsensitiveCompare("-llm") == .orderedSame || $0.caseInsensitiveCompare("--llm") == .orderedSame }) {
            return await runLLMChat(args: args)
        }

        let base = ZigveeAIMLPack.defaultBaseDirectory()
        let aimlDir = base.appendingPathComponent("aiml")
        let configDir = base.appendingPathComponent("config")
        var ggufPath = opt("--gguf", "-gguf").map(expandPath)

        if ggufPath == nil {
            let defaultPack = base.appendingPathComponent("zigvee.gguf")
            if FileManager.default.fileExists(atPath: defaultPack.path), ZigveeAIMLPack.isAIMLPack(at: defaultPack) {
                ggufPath = defaultPack
            }
        }

        let bot = AIMLBotEngine()
        if FileManager.default.fileExists(atPath: configDir.path) {
            bot.loadConfig(from: configDir)
        }

        do {
            if let packURL = ggufPath {
                let (_, cats, _, _) = try ZigveeAIMLPack.readCategories(from: packURL)
                let persona = cats.filter { $0.source.lowercased() == "zigvee.aiml" }
                let others = cats.filter { $0.source.lowercased() != "zigvee.aiml" }
                bot.addCategories(others)
                bot.addCategories(persona)
                TerminalIO.writeOut("  loaded AIML pack \(packURL.lastPathComponent) (\(bot.categoryCount) categories).\n")
            } else {
                guard FileManager.default.fileExists(atPath: aimlDir.path) else {
                    TerminalIO.writeErr("chat: no AIML directory at \(aimlDir.path) (pass --gguf <pack> or run from Zigvee repo root)\n")
                    return 2
                }
                let fileCount = try bot.loadDirectory(aimlDir)
                TerminalIO.writeOut("  loaded \(fileCount) AIML file(s) from \(aimlDir.path) (\(bot.categoryCount) patterns).\n")
            }
        } catch {
            TerminalIO.writeErr("chat: failed loading AIML: \(error.localizedDescription)\n")
            return 1
        }

        TerminalIO.writeOut(ANSI.style(ANSI.cyan, "  Zigvee AIML chat — \(bot.categoryCount) patterns loaded (100% Swift, offline).\n"))
        TerminalIO.writeOut("  commands: 'status' (personality dials), 'set humor 80', 'osdrop' (OS shell), 'bye' to quit.\n\n")

        while true {
            TerminalIO.writeOut("you> ")
            guard let raw = readLine() else { TerminalIO.writeOut("\n"); break }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let lower = line.lowercased()
            if lower == "bye" || lower == "quit" || lower == "exit" {
                TerminalIO.writeOut("zigvee> goodbye.\n")
                break
            }
            if lower == "osdrop" {
                ZigveeOSShell.run()
                continue
            }

            var reply = bot.respond(to: line)
            let isHumor = reply.lowercased().hasPrefix("[humor]")
            if isHumor {
                reply = String(reply.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let badge = isHumor ? ANSI.style(ANSI.yellow, "zigvee [humor]>") : ANSI.style(ANSI.green, "zigvee>")
            TerminalIO.writeOut("\(badge) \(reply)\n\n")
        }
        return 0
    }

    private static func runLLMChat(args: [String]) async -> Int32 {
        func opt(_ names: String...) -> String? {
            for i in 0..<max(0, args.count - 1) {
                if names.contains(where: { $0.caseInsensitiveCompare(args[i]) == .orderedSame }) {
                    return args[i + 1]
                }
            }
            return nil
        }

        let modelArg = opt("--model", "--gguf")
            ?? ProcessInfo.processInfo.environment["ZIGVEE_LLM_MODEL"]
        let gpuLayers = Int(opt("--gpu") ?? ProcessInfo.processInfo.environment["LLAMA_GPU_LAYERS"] ?? "99") ?? 99
        let ctx = Int(opt("--ctx", "--ctx-size") ?? "4096") ?? 4096
        let defaultDir = CLIOptions().modelsDir
        let modelURL: URL
        if let m = modelArg {
            let expanded = expandPath(m)
            modelURL = FileManager.default.fileExists(atPath: expanded.path) ? expanded : defaultDir.appendingPathComponent(m)
        } else {
            modelURL = ModelStore.listGGUFModels(in: defaultDir).first ?? defaultDir.appendingPathComponent(CLIOptions.defaultModelName)
        }

        #if canImport(llama)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            TerminalIO.writeErr("chat -llm: GGUF model not found at \(modelURL.path) (pass --model <file>)\n")
            return 2
        }
        TerminalIO.writeOut("  loading model: \(modelURL.path) (gpu-layers=\(gpuLayers), ctx=\(ctx))\n")
        let actor: NativeLlamaActor
        do {
            actor = try NativeLlamaActor(modelPath: modelURL, ctxSize: ctx, gpuLayers: Int32(gpuLayers), verbose: false)
        } catch {
            TerminalIO.writeErr("chat -llm: failed loading model: \(error.localizedDescription)\n")
            return 1
        }
        defer { actor.releaseResourcesSync() }

        let systemPrompt = "You are Zigvee, a 100% Swift cross-platform local AI assistant. Be concise, practical, and technically accurate."
        var messages: [[String: Any]] = [["role": "system", "content": systemPrompt]]
        TerminalIO.writeOut(ANSI.style(ANSI.cyan, "  Zigvee LLM chat — \(modelURL.lastPathComponent) via embedded llama.cpp.\n"))
        TerminalIO.writeOut("  commands: /reset, or 'bye' to quit.\n\n")

        while true {
            TerminalIO.writeOut("you> ")
            guard let raw = readLine() else { TerminalIO.writeOut("\n"); break }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let lower = line.lowercased()
            if lower == "bye" || lower == "quit" || lower == "exit" {
                TerminalIO.writeOut("zigvee> goodbye.\n")
                break
            }
            if lower == "/reset" {
                messages = [["role": "system", "content": systemPrompt]]
                TerminalIO.writeOut("  history cleared.\n\n")
                continue
            }
            messages.append(["role": "user", "content": line])
            TerminalIO.writeOut("zigvee> ")
            do {
                let res = try await actor.generate(
                    messages: messages,
                    tools: nil,
                    temperature: 0.7,
                    maxTokens: 512,
                    enableThinking: false,
                    callbacks: StreamCallbacks(onContent: { tok in TerminalIO.writeOut(tok) })
                )
                TerminalIO.writeOut("\n\n")
                let reply = res.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !reply.isEmpty { messages.append(["role": "assistant", "content": reply]) }
                else { _ = messages.popLast() }
            } catch {
                TerminalIO.writeOut("\n  (llm error: \(error.localizedDescription))\n\n")
                _ = messages.popLast()
            }
        }
        return 0
        #else
        TerminalIO.writeErr("chat -llm: in-process llama.cpp is not linked on this platform; use `zigvee --url http://127.0.0.1:11434 -m <model>` instead.\n")
        return 2
        #endif
    }
}
