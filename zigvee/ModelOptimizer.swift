import Foundation

// MARK: - Quantization Formats & IEEE-754 Half / GGML Q8_0 Math

enum ModelQuantizationFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case f32 = "f32"
    case f16 = "f16"
    case q8_0 = "q8_0"
    case q5_k_m = "q5_k_m"
    case q4_k_m = "q4_k_m"
    case q3_k_m = "q3_k_m"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .f32: return "F32 (Full Precision • 1.0×)"
        case .f16: return "F16 (Half Precision • ~2.0× smaller, Pure Swift)"
        case .q8_0: return "Q8_0 (8-bit GGML • ~3.8× smaller, Pure Swift)"
        case .q5_k_m: return "Q5_K_M (5-bit K-Quant • ~5.5× smaller, llama-quantize)"
        case .q4_k_m: return "Q4_K_M (4-bit K-Quant • ~6.5× smaller, llama-quantize)"
        case .q3_k_m: return "Q3_K_M (3-bit K-Quant • ~8.5× smaller, llama-quantize)"
        }
    }

    var isPureSwiftSupported: Bool {
        self == .f32 || self == .f16 || self == .q8_0
    }

    var ggmlTypeID: UInt32 {
        switch self {
        case .f32: return 0
        case .f16: return 1
        case .q8_0: return 8
        case .q5_k_m: return 13
        case .q4_k_m: return 12
        case .q3_k_m: return 11
        }
    }

    var ggufFileType: UInt32 {
        switch self {
        case .f32: return 0
        case .f16: return 1
        case .q8_0: return 7
        case .q5_k_m: return 17
        case .q4_k_m: return 15
        case .q3_k_m: return 12
        }
    }

    var llamaQuantizeArg: String {
        rawValue.uppercased()
    }
}

enum GGMLQuantMath {
    /// Converts IEEE-754 float32 to IEEE-754 binary16 (`UInt16`) with round-to-nearest-even.
    static func floatToHalf(_ f: Float) -> UInt16 {
        let bits = f.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF)
        let frac = bits & 0x007FFFFF

        if exp == 0xFF {
            // Inf or NaN
            if frac == 0 { return sign | 0x7C00 }
            let nanPayload = UInt16(max(1, frac >> 13))
            return sign | 0x7C00 | nanPayload
        }

        let unbiased = exp - 127
        if unbiased > 15 {
            // Overflow to Inf
            return sign | 0x7C00
        }
        if unbiased < -24 {
            // Underflow to signed zero
            return sign
        }
        if unbiased < -14 {
            // Subnormal half
            let shift = UInt32(-14 - unbiased)
            let sig = (0x00800000 | frac) >> (shift + 13)
            return sign | UInt16(sig & 0x03FF)
        }

        let halfExp = UInt16((unbiased + 15) << 10)
        var halfFrac = UInt16(frac >> 13)
        // Round to nearest even
        let roundBit = frac & 0x1000
        let stickyBits = frac & 0x0FFF
        if roundBit != 0 && (stickyBits != 0 || (halfFrac & 1) != 0) {
            halfFrac &+= 1
            if halfFrac == 0x0400 {
                return sign | (halfExp &+ 0x0400)
            }
        }
        return sign | halfExp | halfFrac
    }

    /// Converts IEEE-754 binary16 (`UInt16`) back to IEEE-754 float32.
    static func halfToFloat(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exp = UInt32((h >> 10) & 0x1F)
        let frac = UInt32(h & 0x03FF)

        if exp == 0 {
            if frac == 0 { return Float(bitPattern: sign) }
            // Subnormal
            var m = frac
            var e: Int32 = -14
            while (m & 0x0400) == 0 {
                m <<= 1
                e -= 1
            }
            m &= 0x03FF
            let fExp = UInt32(e + 127) << 23
            return Float(bitPattern: sign | fExp | (m << 13))
        }
        if exp == 31 {
            if frac == 0 { return Float(bitPattern: sign | 0x7F800000) }
            return Float(bitPattern: sign | 0x7FC00000 | (frac << 13))
        }
        let fExp = (exp + (127 - 15)) << 23
        return Float(bitPattern: sign | fExp | (frac << 13))
    }

    /// Packs a float32 tensor into GGML `Q8_0` blocks (32 elements = 2-byte f16 scale + 32 Int8 quants = 34 bytes).
    static func quantizeQ8_0(_ input: [Float]) -> Data {
        let blockSize = 32
        let blockCount = (input.count + blockSize - 1) / blockSize
        var out = Data(capacity: blockCount * 34)
        for b in 0..<blockCount {
            let start = b * blockSize
            let end = min(start + blockSize, input.count)
            var maxAbs: Float = 0
            for i in start..<end {
                let v = input[i]
                if v.isFinite {
                    let a = abs(v)
                    if a > maxAbs { maxAbs = a }
                }
            }
            let d = maxAbs / 127.0
            let invD: Float = d > 0 ? (1.0 / d) : 0
            var halfScale = floatToHalf(d).littleEndian
            withUnsafeBytes(of: &halfScale) { out.append(contentsOf: $0) }
            for i in 0..<blockSize {
                let idx = start + i
                if idx < end {
                    let v = input[idx].isFinite ? input[idx] : 0
                    let q = Int(roundf(v * invD))
                    let clamped = Int8(max(-127, min(127, q)))
                    out.append(UInt8(bitPattern: clamped))
                } else {
                    out.append(0)
                }
            }
        }
        return out
    }

    /// Unpacks GGML `Q8_0` bytes back to `count` float32 elements.
    static func dequantizeQ8_0(_ data: Data, count: Int) -> [Float] {
        let blockSize = 32
        let bytes = [UInt8](data)
        var result = [Float](repeating: 0, count: count)
        let blockCount = (count + blockSize - 1) / blockSize
        for b in 0..<blockCount {
            let base = b * 34
            guard base + 34 <= bytes.count else { break }
            let rawHalf = UInt16(bytes[base]) | (UInt16(bytes[base + 1]) << 8)
            let d = halfToFloat(rawHalf)
            let start = b * blockSize
            let end = min(start + blockSize, count)
            for i in start..<end {
                let q = Int8(bitPattern: bytes[base + 2 + (i - start)])
                result[i] = Float(q) * d
            }
        }
        return result
    }

    /// Packs float32 values into IEEE-754 little-endian `F16` bytes.
    static func quantizeF16(_ input: [Float]) -> Data {
        var out = Data(capacity: input.count * 2)
        for v in input {
            var h = floatToHalf(v.isFinite ? v : 0).littleEndian
            withUnsafeBytes(of: &h) { out.append(contentsOf: $0) }
        }
        return out
    }

    /// Unpacks little-endian `F16` bytes back to float32.
    static func dequantizeF16(_ data: Data, count: Int) -> [Float] {
        let bytes = [UInt8](data)
        var result = [Float](repeating: 0, count: count)
        let n = min(count, bytes.count / 2)
        for i in 0..<n {
            let h = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
            result[i] = halfToFloat(h)
        }
        return result
    }

    /// Magnitude weight pruning: zeroes out the smallest `ratio` (clamped 0...0.5) of weights by |w|.
    @discardableResult
    static func pruneMagnitude(_ weights: inout [Float], ratio: Float) -> (zeroed: Int, threshold: Float) {
        let r = max(0, min(0.5, ratio))
        guard r > 0, !weights.isEmpty else { return (0, 0) }
        var mags = [Float]()
        mags.reserveCapacity(weights.count)
        for w in weights {
            mags.append(w.isFinite ? abs(w) : 0)
        }
        mags.sort()
        let cutoffIdx = min(mags.count - 1, max(0, Int(Float(mags.count) * r)))
        let threshold = mags[cutoffIdx]
        var zeroed = 0
        for i in 0..<weights.count {
            if !weights[i].isFinite || abs(weights[i]) <= threshold {
                if weights[i] != 0 {
                    weights[i] = 0
                }
                zeroed += 1
            }
        }
        return (zeroed, threshold)
    }
}

// MARK: - GGUF v2/v3 Binary Header Inspector & Hardware Fit Analyzer

struct GGUFTensorSummary: Equatable, Sendable {
    let name: String
    let dims: [Int]
    let ggmlType: UInt32
    let ggmlTypeName: String
    let offset: UInt64
    let elementCount: Int
    let byteSize: Int64
}

struct GGUFInspectionReport: Equatable, Sendable {
    let path: String
    let fileName: String
    let fileSizeBytes: Int64
    let ggufVersion: UInt32
    let architecture: String
    let modelName: String
    let fileTypeLabel: String
    let alignment: Int
    let tensorCount: Int
    let metadataCount: Int
    let totalParameters: Int64
    let contextLength: Int
    let embeddingLength: Int
    let blockCount: Int
    let headCount: Int
    let headCountKV: Int
    let dataSectionOffset: Int64
    let dominantQuantType: String
    let tensors: [GGUFTensorSummary]
    let isPureF32OrF16: Bool

    // Hardware Fit & Auto-Tuning
    let hostRAMBytes: UInt64
    let hostCPUCores: Int
    let hostPlatform: String
    let estimatedModelRAMBytes: Int64
    let estimatedKVCache4KBytes: Int64
    let estimatedTotalRAMBytes: Int64
    let fitRating: String // "Optimal", "Tight", "Too Large"
    let recommendedCtxSize: Int
    let recommendedThreads: Int
    let recommendedGPULayers: Int
    let recommendationNote: String

    func toJSON() -> [String: Any] {
        [
            "path": path,
            "fileName": fileName,
            "fileSizeBytes": fileSizeBytes,
            "fileSizeMB": Double(fileSizeBytes) / (1024.0 * 1024.0),
            "ggufVersion": Int(ggufVersion),
            "architecture": architecture,
            "modelName": modelName,
            "fileType": fileTypeLabel,
            "tensorCount": tensorCount,
            "totalParameters": totalParameters,
            "contextLength": contextLength,
            "embeddingLength": embeddingLength,
            "blockCount": blockCount,
            "headCount": headCount,
            "headCountKV": headCountKV,
            "dominantQuantType": dominantQuantType,
            "isPureF32OrF16": isPureF32OrF16,
            "hostRAMGB": Double(hostRAMBytes) / (1024.0 * 1024.0 * 1024.0),
            "hostCPUCores": hostCPUCores,
            "hostPlatform": hostPlatform,
            "estimatedTotalRAMMB": Double(estimatedTotalRAMBytes) / (1024.0 * 1024.0),
            "estimatedKVCache4KMB": Double(estimatedKVCache4KBytes) / (1024.0 * 1024.0),
            "fitRating": fitRating,
            "recommendedCtxSize": recommendedCtxSize,
            "recommendedThreads": recommendedThreads,
            "recommendedGPULayers": recommendedGPULayers,
            "recommendationNote": recommendationNote
        ]
    }
}

enum GGUFInspectorError: LocalizedError {
    case unreadableFile(String)
    case invalidMagic
    case unsupportedVersion(UInt32)
    case malformedHeader(String)
    case unsupportedQuantization(String)

    var errorDescription: String? {
        switch self {
        case .unreadableFile(let p): return "Cannot read GGUF file: \(p)"
        case .invalidMagic: return "Not a valid GGUF file (missing 'GGUF' header)."
        case .unsupportedVersion(let v): return "Unsupported GGUF version: \(v)"
        case .malformedHeader(let msg): return "Malformed GGUF header: \(msg)"
        case .unsupportedQuantization(let msg): return msg
        }
    }
}

enum GGUFInspector {
    static func ggmlTypeName(_ type: UInt32) -> String {
        switch type {
        case 0: return "F32"
        case 1: return "F16"
        case 2: return "Q4_0"
        case 3: return "Q4_1"
        case 6: return "Q5_0"
        case 7: return "Q5_1"
        case 8: return "Q8_0"
        case 9: return "Q8_1"
        case 10: return "Q2_K"
        case 11: return "Q3_K"
        case 12: return "Q4_K"
        case 13: return "Q5_K"
        case 14: return "Q6_K"
        case 15: return "Q8_K"
        case 16: return "IQ2_XXS"
        case 17: return "IQ2_XS"
        case 18: return "IQ3_XXS"
        case 19: return "IQ1_S"
        case 20: return "IQ4_NL"
        case 21: return "IQ3_S"
        case 22: return "IQ2_S"
        case 23: return "IQ4_XS"
        case 24: return "I8"
        case 25: return "I16"
        case 26: return "I32"
        case 27: return "I64"
        case 28: return "F64"
        case 29: return "IQ1_M"
        case 30: return "BF16"
        case 34: return "TQ1_0"
        case 35: return "TQ2_0"
        case 39: return "MXFP4"
        default: return "TYPE_\(type)"
        }
    }

    static func fileTypeLabel(_ ftype: UInt32) -> String {
        switch ftype {
        case 0: return "ALL_F32"
        case 1: return "MOSTLY_F16"
        case 2: return "MOSTLY_Q4_0"
        case 3: return "MOSTLY_Q4_1"
        case 7: return "MOSTLY_Q8_0"
        case 8: return "MOSTLY_Q5_0"
        case 9: return "MOSTLY_Q5_1"
        case 10: return "MOSTLY_Q2_K"
        case 11: return "MOSTLY_Q3_K_S"
        case 12: return "MOSTLY_Q3_K_M"
        case 13: return "MOSTLY_Q3_K_L"
        case 14: return "MOSTLY_Q4_K_S"
        case 15: return "MOSTLY_Q4_K_M"
        case 16: return "MOSTLY_Q5_K_S"
        case 17: return "MOSTLY_Q5_K_M"
        case 18: return "MOSTLY_Q6_K"
        case 19: return "MOSTLY_IQ2_XXS"
        case 20: return "MOSTLY_IQ2_XS"
        case 21: return "MOSTLY_IQ3_XXS"
        case 22: return "MOSTLY_IQ1_S"
        case 23: return "MOSTLY_IQ4_NL"
        case 24: return "MOSTLY_IQ3_S"
        case 25: return "MOSTLY_IQ3_M"
        case 26: return "MOSTLY_IQ2_S"
        case 27: return "MOSTLY_IQ2_M"
        case 28: return "MOSTLY_IQ4_XS"
        case 29: return "MOSTLY_IQ1_M"
        case 30, 32: return "MOSTLY_BF16"
        default: return "FTYPE_\(ftype)"
        }
    }

    static func formatByteCount(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(max(0, bytes)) B"
        } else if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024.0)
        } else if bytes < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        } else if bytes < 1024 * 1024 * 1024 * 1024 {
            return String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
        } else if bytes < 1024 * 1024 * 1024 * 1024 * 1024 {
            return String(format: "%.2f TB", Double(bytes) / (1024.0 * 1024.0 * 1024.0 * 1024.0))
        } else {
            return String(format: "%.2f PB", Double(bytes) / (1024.0 * 1024.0 * 1024.0 * 1024.0 * 1024.0))
        }
    }

    /// Bytes per GGML block and block element count for byte size estimates.
    static func blockLayout(for type: UInt32) -> (blockElems: Int, blockBytes: Int) {
        switch type {
        case 0: return (1, 4)     // F32
        case 1, 30: return (1, 2) // F16, BF16
        case 2: return (32, 18)   // Q4_0
        case 3: return (32, 20)   // Q4_1
        case 6: return (32, 22)   // Q5_0
        case 7: return (32, 24)   // Q5_1
        case 8: return (32, 34)   // Q8_0
        case 9: return (32, 36)   // Q8_1
        case 10: return (256, 84) // Q2_K
        case 11: return (256, 110)// Q3_K
        case 12: return (256, 144)// Q4_K
        case 13: return (256, 176)// Q5_K
        case 14: return (256, 210)// Q6_K
        case 15: return (256, 292)// Q8_K
        default: return (1, 2)
        }
    }

    static func tensorByteSize(elements: Int, type: UInt32) -> Int64 {
        let (be, bb) = blockLayout(for: type)
        let blocks = (elements + be - 1) / max(1, be)
        return Int64(blocks) * Int64(bb)
    }

    /// Fast streaming header inspection (reads only the GGUF metadata + tensor table, never loads multi-GB weights).
    static func inspect(url: URL) throws -> GGUFInspectionReport {
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            throw GGUFInspectorError.unreadableFile(url.path)
        }
        defer { try? fh.close() }

        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        // Read up to 16 MB header chunk (even huge 150K-vocab models have < 8 MB header)
        let headerCap = Int(min(fileSize, 16 * 1024 * 1024))
        let headerData = fh.readData(ofLength: headerCap)
        let bytes = [UInt8](headerData)
        var at = 0

        func ensure(_ n: Int) throws {
            guard n >= 0, at + n <= bytes.count else {
                throw GGUFInspectorError.malformedHeader("Unexpected EOF at offset \(at) (needed \(n) bytes)")
            }
        }
        func readU8() throws -> UInt8 { try ensure(1); defer { at += 1 }; return bytes[at] }
        func readU16() throws -> UInt16 {
            try ensure(2); defer { at += 2 }
            return UInt16(bytes[at]) | (UInt16(bytes[at + 1]) << 8)
        }
        func readU32() throws -> UInt32 {
            try ensure(4); defer { at += 4 }
            return UInt32(bytes[at])
                | (UInt32(bytes[at + 1]) << 8)
                | (UInt32(bytes[at + 2]) << 16)
                | (UInt32(bytes[at + 3]) << 24)
        }
        func readU64() throws -> UInt64 {
            try ensure(8); defer { at += 8 }
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(bytes[at + i]) << UInt64(8 * i) }
            return v
        }
        func readString() throws -> String {
            let len = Int(try readU64())
            guard len >= 0, len <= 64 * 1024 * 1024 else {
                throw GGUFInspectorError.malformedHeader("Unreasonable string length \(len)")
            }
            try ensure(len)
            defer { at += len }
            return String(decoding: bytes[at..<(at + len)], as: UTF8.self)
        }
        func skipValue(_ vtype: UInt32) throws {
            switch vtype {
            case 0, 1, 7: try ensure(1); at += 1
            case 2, 3: try ensure(2); at += 2
            case 4, 5, 6: try ensure(4); at += 4
            case 10, 11, 12: try ensure(8); at += 8
            case 8: _ = try readString()
            case 9:
                let elemType = try readU32()
                let arrLen = Int(try readU64())
                switch elemType {
                case 0, 1, 7: try ensure(arrLen); at += arrLen
                case 2, 3: try ensure(arrLen * 2); at += arrLen * 2
                case 4, 5, 6: try ensure(arrLen * 4); at += arrLen * 4
                case 10, 11, 12: try ensure(arrLen * 8); at += arrLen * 8
                case 8:
                    for _ in 0..<arrLen { _ = try readString() }
                default:
                    throw GGUFInspectorError.malformedHeader("Unknown GGUF array element type \(elemType)")
                }
            default:
                throw GGUFInspectorError.malformedHeader("Unknown GGUF value type \(vtype)")
            }
        }

        try ensure(4)
        guard bytes[0] == 0x47, bytes[1] == 0x47, bytes[2] == 0x55, bytes[3] == 0x46 else {
            throw GGUFInspectorError.invalidMagic
        }
        at = 4

        let version = try readU32()
        guard version == 2 || version == 3 else {
            throw GGUFInspectorError.unsupportedVersion(version)
        }
        let tensorCount = Int(try readU64())
        let metadataCount = Int(try readU64())
        guard tensorCount <= 50_000, metadataCount <= 50_000 else {
            throw GGUFInspectorError.malformedHeader("Excessive tensor/metadata counts")
        }

        var strMeta: [String: String] = [:]
        var intMeta: [String: Int] = [:]
        var alignment = 32

        for _ in 0..<metadataCount {
            let key = try readString()
            let vtype = try readU32()
            let interested = key == "general.architecture"
                || key == "general.name"
                || key == "general.file_type"
                || key == "general.alignment"
                || key.hasSuffix(".context_length")
                || key.hasSuffix(".embedding_length")
                || key.hasSuffix(".block_count")
                || key.hasSuffix(".attention.head_count")
                || key.hasSuffix(".attention.head_count_kv")

            if interested {
                switch vtype {
                case 8:
                    strMeta[key] = try readString()
                case 4:
                    let v = Int(try readU32())
                    intMeta[key] = v
                    if key == "general.alignment" { alignment = max(1, v) }
                case 5:
                    let v = Int(Int32(bitPattern: try readU32()))
                    intMeta[key] = v
                case 10:
                    intMeta[key] = Int(min(UInt64(Int.max), try readU64()))
                case 0:
                    intMeta[key] = Int(try readU8())
                case 2:
                    intMeta[key] = Int(try readU16())
                default:
                    try skipValue(vtype)
                }
            } else {
                try skipValue(vtype)
            }
        }

        var tensors: [GGUFTensorSummary] = []
        tensors.reserveCapacity(tensorCount)
        var totalParams: Int64 = 0
        var typeCounts: [String: Int64] = [:]
        var allF32OrF16 = true

        for _ in 0..<tensorCount {
            let name = try readString()
            let nDims = Int(try readU32())
            guard nDims >= 1 && nDims <= 4 else {
                throw GGUFInspectorError.malformedHeader("Invalid dims \(nDims) for \(name)")
            }
            var dims: [Int] = []
            var elems = 1
            for _ in 0..<nDims {
                let d = Int(try readU64())
                dims.append(d)
                elems = elems.multipliedReportingOverflow(by: d).partialValue
            }
            let gtype = try readU32()
            let offset = try readU64()
            let tName = ggmlTypeName(gtype)
            let bSize = tensorByteSize(elements: elems, type: gtype)
            if gtype != 0 && gtype != 1 { allF32OrF16 = false }
            totalParams += Int64(elems)
            typeCounts[tName, default: 0] += Int64(elems)
            tensors.append(GGUFTensorSummary(
                name: name,
                dims: dims,
                ggmlType: gtype,
                ggmlTypeName: tName,
                offset: offset,
                elementCount: elems,
                byteSize: bSize
            ))
        }

        let dataOffset = Int64((at + alignment - 1) / alignment * alignment)
        let arch = strMeta["general.architecture"] ?? "unknown"
        let modelName = strMeta["general.name"] ?? url.deletingPathExtension().lastPathComponent
        let ftype = UInt32(max(0, intMeta["general.file_type"] ?? 0))
        let ctxLen = intMeta["\(arch).context_length"] ?? 4096
        let embdLen = intMeta["\(arch).embedding_length"] ?? 0
        let blocks = intMeta["\(arch).block_count"] ?? 0
        let heads = intMeta["\(arch).attention.head_count"] ?? 0
        let headsKV = intMeta["\(arch).attention.head_count_kv"] ?? heads
        let dominantQuant = typeCounts.max(by: { $0.value < $1.value })?.key ?? fileTypeLabel(ftype)

        // Hardware fit & auto-tuning computation
        let hostRAM = ProcessInfo.processInfo.physicalMemory
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        #if os(macOS)
        let platform = "macOS (Apple Silicon Metal)"
        let gpuLayers = 99
        #elseif os(Windows)
        let platform = "Windows (x64)"
        let gpuLayers = 0
        #else
        let platform = "Linux (\(MemoryLayout<Int>.size == 8 ? "64-bit" : "32-bit"))"
        let gpuLayers = 0
        #endif

        // KV cache estimate (F16 K + V = 2 * 2 bytes * n_layers * n_embd_kv * ctx)
        let headDim = heads > 0 ? max(1, embdLen / heads) : 64
        let kvDim = max(64, headsKV * headDim)
        let layersForKV = max(1, blocks)
        let kv4K = Int64(4) * Int64(layersForKV) * Int64(kvDim) * Int64(min(ctxLen, 4096))
        let runtimeOverhead: Int64 = 384 * 1024 * 1024
        let totalEst = fileSize + kv4K + runtimeOverhead

        let usableRAM = Int64(Double(hostRAM) * 0.78)
        let comfortableRAM = Int64(Double(hostRAM) * 0.60)
        let fitRating: String
        let recCtx: Int
        let recNote: String

        if totalEst <= comfortableRAM {
            fitRating = "Optimal"
            recCtx = min(ctxLen, totalEst + kv4K <= comfortableRAM ? 8192 : 4096)
            recNote = "Fits comfortably in RAM with room for fast KV cache."
        } else if totalEst <= usableRAM {
            fitRating = "Tight"
            recCtx = min(ctxLen, 2048)
            recNote = "Fits in RAM, but keep context ≤ 2048 or quantize to Q4_K_M / Q8_0 for extra headroom."
        } else {
            fitRating = "Too Large"
            recCtx = min(ctxLen, 1024)
            recNote = "Exceeds safe host RAM budget. Quantize to a smaller format (Q4_K_M / Q3_K_M) before running."
        }

        let recThreads = max(1, min(cores, cores >= 6 ? cores - 2 : cores))

        return GGUFInspectionReport(
            path: url.path,
            fileName: url.lastPathComponent,
            fileSizeBytes: fileSize,
            ggufVersion: version,
            architecture: arch,
            modelName: modelName,
            fileTypeLabel: fileTypeLabel(ftype),
            alignment: alignment,
            tensorCount: tensorCount,
            metadataCount: metadataCount,
            totalParameters: totalParams,
            contextLength: ctxLen,
            embeddingLength: embdLen,
            blockCount: blocks,
            headCount: heads,
            headCountKV: headsKV,
            dataSectionOffset: dataOffset,
            dominantQuantType: dominantQuant,
            tensors: tensors,
            isPureF32OrF16: allF32OrF16,
            hostRAMBytes: hostRAM,
            hostCPUCores: cores,
            hostPlatform: platform,
            estimatedModelRAMBytes: fileSize,
            estimatedKVCache4KBytes: kv4K,
            estimatedTotalRAMBytes: totalEst,
            fitRating: fitRating,
            recommendedCtxSize: recCtx,
            recommendedThreads: recThreads,
            recommendedGPULayers: gpuLayers,
            recommendationNote: recNote
        )
    }
}

// MARK: - Pure-Swift GGUF Optimizer (F16 / Q8_0 Quantization + Magnitude Pruning + llama-quantize Bridge)

struct ModelOptimizationResult: Equatable, Sendable {
    let inputPath: String
    let outputPath: String
    let targetFormat: String
    let pruneRatio: Float
    let originalBytes: Int64
    let optimizedBytes: Int64
    let compressionRatio: Double
    let totalWeightsProcessed: Int64
    let weightsPruned: Int64
    let elapsedSeconds: Double
    let engineUsed: String

    func toJSON() -> [String: Any] {
        [
            "inputPath": inputPath,
            "outputPath": outputPath,
            "targetFormat": targetFormat,
            "pruneRatio": Double(pruneRatio),
            "originalBytes": originalBytes,
            "optimizedBytes": optimizedBytes,
            "originalMB": Double(originalBytes) / (1024.0 * 1024.0),
            "optimizedMB": Double(optimizedBytes) / (1024.0 * 1024.0),
            "compressionRatio": compressionRatio,
            "savingsPercent": originalBytes > 0 ? (1.0 - Double(optimizedBytes) / Double(originalBytes)) * 100.0 : 0.0,
            "totalWeightsProcessed": totalWeightsProcessed,
            "weightsPruned": weightsPruned,
            "elapsedSeconds": elapsedSeconds,
            "engineUsed": engineUsed
        ]
    }
}

enum GGUFOptimizer {
    /// Locates `llama-quantize` if installed on the host (for K-quants like Q4_K_M / Q5_K_M / Q3_K_M).
    static func findLlamaQuantizeBinary() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/llama-quantize",
            "/usr/local/bin/llama-quantize",
            "/usr/bin/llama-quantize",
            expandPath("~/llama.cpp/build/bin/llama-quantize").path,
            expandPath("~/Downloads/source/llama.cpp/build/bin/llama-quantize").path
        ]
        for p in candidates where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    static func defaultOutputURL(for input: URL, format: ModelQuantizationFormat, pruneRatio: Float) -> URL {
        let stem = input.deletingPathExtension().lastPathComponent
        let pruneTag = pruneRatio > 0 ? "-pruned\(Int((pruneRatio * 100).rounded()))" : ""
        let name = "\(stem)\(pruneTag)-\(format.rawValue.uppercased()).gguf"
        return input.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// Optimizes a GGUF file via pure-Swift F16/Q8_0 quantizer + optional magnitude pruning,
    /// or delegates K-quants (`Q4_K_M`, `Q5_K_M`, `Q3_K_M`) to `llama-quantize` when installed.
    static func optimize(
        inputURL: URL,
        outputURL: URL? = nil,
        format: ModelQuantizationFormat,
        pruneRatio: Float = 0.0,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> ModelOptimizationResult {
        let t0 = Date()
        let report = try GGUFInspector.inspect(url: inputURL)
        let destURL = outputURL ?? defaultOutputURL(for: inputURL, format: format, pruneRatio: pruneRatio)
        try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        // If user requested K-quant (Q4_K_M / Q5_K_M / Q3_K_M), use llama-quantize
        if !format.isPureSwiftSupported {
            guard let bin = findLlamaQuantizeBinary() else {
                throw GGUFInspectorError.unsupportedQuantization(
                    "\(format.llamaQuantizeArg) requires `llama-quantize` (install via `brew install llama.cpp`). Pure-Swift `F16` and `Q8_0` work with zero external tools!"
                )
            }
            onProgress?(0.15, "Running llama-quantize (\(format.llamaQuantizeArg))…")
            let proc = Process()
            proc.executableURL = bin
            proc.arguments = [inputURL.path, destURL.path, format.llamaQuantizeArg]
            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = Pipe()
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "exit \(proc.terminationStatus)"
                throw GGUFInspectorError.unsupportedQuantization("llama-quantize failed: \(errText.prefix(300))")
            }
            let outAttrs = try FileManager.default.attributesOfItem(atPath: destURL.path)
            let outSize = (outAttrs[.size] as? NSNumber)?.int64Value ?? 0
            onProgress?(1.0, "Quantization complete")
            return ModelOptimizationResult(
                inputPath: inputURL.path,
                outputPath: destURL.path,
                targetFormat: format.llamaQuantizeArg,
                pruneRatio: 0,
                originalBytes: report.fileSizeBytes,
                optimizedBytes: outSize,
                compressionRatio: outSize > 0 ? Double(report.fileSizeBytes) / Double(outSize) : 1.0,
                totalWeightsProcessed: report.totalParameters,
                weightsPruned: 0,
                elapsedSeconds: Date().timeIntervalSince(t0),
                engineUsed: "llama-quantize"
            )
        }

        // Pure-Swift GGUF v2/v3 re-writer for F32 / F16 / Q8_0 (+ optional magnitude pruning)
        guard report.isPureF32OrF16 else {
            // If already quantized (e.g. Q4_K_M) and user wants another quant, try llama-quantize
            if let bin = findLlamaQuantizeBinary(), pruneRatio <= 0 {
                onProgress?(0.15, "Re-quantizing via llama-quantize (\(format.llamaQuantizeArg))…")
                let proc = Process()
                proc.executableURL = bin
                proc.arguments = [inputURL.path, destURL.path, format.llamaQuantizeArg]
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    let outSize = ((try? FileManager.default.attributesOfItem(atPath: destURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
                    onProgress?(1.0, "Re-quantization complete")
                    return ModelOptimizationResult(
                        inputPath: inputURL.path,
                        outputPath: destURL.path,
                        targetFormat: format.llamaQuantizeArg,
                        pruneRatio: 0,
                        originalBytes: report.fileSizeBytes,
                        optimizedBytes: outSize,
                        compressionRatio: outSize > 0 ? Double(report.fileSizeBytes) / Double(outSize) : 1.0,
                        totalWeightsProcessed: report.totalParameters,
                        weightsPruned: 0,
                        elapsedSeconds: Date().timeIntervalSince(t0),
                        engineUsed: "llama-quantize"
                    )
                }
            }
            throw GGUFInspectorError.unsupportedQuantization(
                "Pure-Swift re-quantizer & pruner operates on F32/F16 GGUF models (this file is \(report.dominantQuantType)). Install `llama-quantize` for already-quantized models."
            )
        }

        onProgress?(0.05, "Reading GGUF header & metadata…")
        let sourceData = try Data(contentsOf: inputURL)
        let bytes = [UInt8](sourceData)
        let alignment = max(1, report.alignment)

        // Locate end of KV metadata section so we preserve ALL metadata entries losslessly
        var at = 24 // magic(4) + ver(4) + tensorCount(8) + kvCount(8)
        func rU32() -> UInt32 {
            defer { at += 4 }
            return UInt32(bytes[at]) | (UInt32(bytes[at + 1]) << 8) | (UInt32(bytes[at + 2]) << 16) | (UInt32(bytes[at + 3]) << 24)
        }
        func rU64() -> UInt64 {
            defer { at += 8 }
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(bytes[at + i]) << UInt64(8 * i) }
            return v
        }
        func skipStr() { let l = Int(rU64()); at += l }
        func skipVal(_ t: UInt32) {
            switch t {
            case 0, 1, 7: at += 1
            case 2, 3: at += 2
            case 4, 5, 6: at += 4
            case 10, 11, 12: at += 8
            case 8: skipStr()
            case 9:
                let et = rU32(); let n = Int(rU64())
                switch et {
                case 0, 1, 7: at += n
                case 2, 3: at += n * 2
                case 4, 5, 6: at += n * 4
                case 10, 11, 12: at += n * 8
                case 8: for _ in 0..<n { skipStr() }
                default: break
                }
            default: break
            }
        }
        var fileTypeValueOffset: Int? = nil
        for _ in 0..<report.metadataCount {
            let keyLen = Int(rU64())
            let key = String(decoding: bytes[at..<(at + keyLen)], as: UTF8.self)
            at += keyLen
            let vt = rU32()
            if key == "general.file_type", vt == 4 {
                fileTypeValueOffset = at
            }
            skipVal(vt)
        }
        let kvEndOffset = at

        // Copy header + KV metadata verbatim, patching general.file_type if present
        var headerAndKV = Data(bytes[0..<kvEndOffset])
        if let fOff = fileTypeValueOffset {
            var ftLE = format.ggufFileType.littleEndian
            withUnsafeBytes(of: &ftLE) { raw in
                headerAndKV.replaceSubrange(fOff..<(fOff + 4), with: raw)
            }
        }

        func pad(_ n: Int) -> Int { (alignment - (n % alignment)) % alignment }
        func le<T: FixedWidthInteger>(_ v: T) -> Data {
            var x = v.littleEndian
            return withUnsafeBytes(of: &x) { Data($0) }
        }

        var encodedTensors: [(summary: GGUFTensorSummary, newType: UInt32, payload: Data)] = []
        encodedTensors.reserveCapacity(report.tensors.count)
        var totalProcessed: Int64 = 0
        var totalPruned: Int64 = 0
        let dataStart = Int(report.dataSectionOffset)

        for (idx, tensor) in report.tensors.enumerated() {
            let tOff = dataStart + Int(tensor.offset)
            let rawSlice = sourceData[tOff..<(tOff + Int(tensor.byteSize))]

            // Load as float32
            var floats: [Float]
            if tensor.ggmlType == 0 {
                floats = rawSlice.withUnsafeBytes { raw in
                    (0..<tensor.elementCount).map {
                        Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)))
                    }
                }
            } else {
                floats = GGMLQuantMath.dequantizeF16(Data(rawSlice), count: tensor.elementCount)
            }
            totalProcessed += Int64(floats.count)

            // Keep 1D norm/bias tensors in F32 for maximum numerical accuracy (llama.cpp standard!)
            let is2DWeight = tensor.dims.count >= 2 && !tensor.name.contains("norm")
            let isEmbedding = tensor.name.contains("token_embd") || tensor.name == "output.weight"

            if pruneRatio > 0 && is2DWeight && !isEmbedding {
                let (zeroed, _) = GGMLQuantMath.pruneMagnitude(&floats, ratio: pruneRatio)
                totalPruned += Int64(zeroed)
            }

            let targetType: UInt32
            let payload: Data
            if !is2DWeight || format == .f32 {
                targetType = 0
                var buf = Data(capacity: floats.count * 4)
                for v in floats {
                    var bits = v.bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { buf.append(contentsOf: $0) }
                }
                payload = buf
            } else if format == .f16 {
                targetType = 1
                payload = GGMLQuantMath.quantizeF16(floats)
            } else {
                // Q8_0 (requires ne0 % 32 == 0; fall back to F16 if a micro tensor has ne0 not divisible by 32)
                if (tensor.dims.first ?? 0) % 32 == 0 {
                    targetType = 8
                    payload = GGMLQuantMath.quantizeQ8_0(floats)
                } else {
                    targetType = 1
                    payload = GGMLQuantMath.quantizeF16(floats)
                }
            }

            encodedTensors.append((tensor, targetType, payload))
            if idx % max(1, report.tensors.count / 12) == 0 {
                let frac = 0.1 + 0.8 * Double(idx + 1) / Double(max(1, report.tensors.count))
                onProgress?(frac, "Optimizing tensor \(idx + 1)/\(report.tensors.count): \(tensor.name)")
            }
        }

        // Write updated tensor info table + aligned tensor payloads
        var out = headerAndKV
        var relOffset: UInt64 = 0
        for item in encodedTensors {
            let nameBytes = Data(item.summary.name.utf8)
            out += le(UInt64(nameBytes.count)) + nameBytes
            out += le(UInt32(item.summary.dims.count))
            for d in item.summary.dims { out += le(UInt64(d)) }
            out += le(item.newType)
            out += le(relOffset)
            relOffset += UInt64(item.payload.count + pad(item.payload.count))
        }
        out += Data(count: pad(out.count))
        for item in encodedTensors {
            out += item.payload
            out += Data(count: pad(item.payload.count))
        }

        onProgress?(0.95, "Writing \(destURL.lastPathComponent)…")
        try out.write(to: destURL, options: .atomic)
        onProgress?(1.0, "Optimization complete")

        let outBytes = Int64(out.count)
        return ModelOptimizationResult(
            inputPath: inputURL.path,
            outputPath: destURL.path,
            targetFormat: format.llamaQuantizeArg,
            pruneRatio: pruneRatio,
            originalBytes: report.fileSizeBytes,
            optimizedBytes: outBytes,
            compressionRatio: outBytes > 0 ? Double(report.fileSizeBytes) / Double(outBytes) : 1.0,
            totalWeightsProcessed: totalProcessed,
            weightsPruned: totalPruned,
            elapsedSeconds: Date().timeIntervalSince(t0),
            engineUsed: "Pure Swift GGUF Optimizer"
        )
    }
}

// MARK: - Model Benchmark Runner & zigvee.db Persistence

struct ModelBenchmarkRecord: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let modelName: String
    let modelPath: String
    let quantType: String
    let fileSizeBytes: Int64
    let ctxSize: Int
    let promptTokens: Int
    let generatedTokens: Int
    let promptTokPerSec: Double
    let genTokPerSec: Double
    let ttftMs: Double
    let elapsedSeconds: Double
    let hostPlatform: String
    let createdAt: String

    func toJSON() -> [String: Any] {
        [
            "id": id,
            "modelName": modelName,
            "modelPath": modelPath,
            "quantType": quantType,
            "fileSizeBytes": fileSizeBytes,
            "fileSizeMB": Double(fileSizeBytes) / (1024.0 * 1024.0),
            "ctxSize": ctxSize,
            "promptTokens": promptTokens,
            "generatedTokens": generatedTokens,
            "promptTokPerSec": promptTokPerSec,
            "genTokPerSec": genTokPerSec,
            "ttftMs": ttftMs,
            "elapsedSeconds": elapsedSeconds,
            "hostPlatform": hostPlatform,
            "createdAt": createdAt
        ]
    }
}

private final class BenchmarkMetricsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var firstDate: Date? = nil
    private var chars = 0

    func record(_ n: Int) {
        lock.lock()
        if firstDate == nil { firstDate = Date() }
        chars += n
        lock.unlock()
    }

    func snapshot() -> (Date?, Int) {
        lock.lock()
        defer { lock.unlock() }
        return (firstDate, chars)
    }
}

enum ModelBenchmarker {
    static let standardPrompt = "Explain in three concise bullet points how SQLite WAL mode improves concurrency for desktop applications."

    /// Runs a standardized local inference benchmark via `NativeLlamaActor`, saves the record in `zigvee.db`, and returns it.
    static func runLocalBenchmark(
        modelURL: URL,
        ctxSize: Int? = nil,
        maxTokens: Int = 64,
        database: ZigveeDatabase? = try? ZigveeDatabase.shared()
    ) async throws -> ModelBenchmarkRecord {
        let report = try GGUFInspector.inspect(url: modelURL)
        let effectiveCtx = ctxSize ?? min(report.recommendedCtxSize, 4096)

        #if canImport(llama)
        let actor = try NativeLlamaActor(
            modelPath: modelURL,
            ctxSize: effectiveCtx,
            gpuLayers: Int32(report.recommendedGPULayers),
            verbose: false
        )
        defer { actor.releaseResourcesSync() }

        let tStart = Date()
        let box = BenchmarkMetricsBox()
        let callbacks = StreamCallbacks(
            onContent: { tok in
                box.record(tok.count)
            }
        )

        let result = try await actor.generate(
            messages: [
                ["role": "system", "content": "You are a concise technical assistant."],
                ["role": "user", "content": standardPrompt]
            ],
            tools: nil,
            temperature: 0.2,
            maxTokens: maxTokens,
            enableThinking: false,
            callbacks: callbacks
        )

        let totalElapsed = max(0.001, Date().timeIntervalSince(tStart))
        let (firstTokenDate, generatedChars) = box.snapshot()
        let ttftMs = (firstTokenDate?.timeIntervalSince(tStart) ?? totalElapsed) * 1000.0
        let promptToks = (result.timings["prompt_n"] as? Int) ?? 32
        let genToks = (result.timings["predicted_n"] as? Int) ?? max(1, generatedChars / 4)
        let promptTPS = (result.timings["prompt_per_second"] as? Double) ?? (Double(promptToks) / max(0.001, ttftMs / 1000.0))
        let genTPS = (result.timings["predicted_per_second"] as? Double) ?? (Double(genToks) / totalElapsed)

        let record = ModelBenchmarkRecord(
            id: "bench-\(UUID().uuidString.prefix(8).lowercased())",
            modelName: report.modelName,
            modelPath: modelURL.path,
            quantType: report.dominantQuantType,
            fileSizeBytes: report.fileSizeBytes,
            ctxSize: effectiveCtx,
            promptTokens: promptToks,
            generatedTokens: genToks,
            promptTokPerSec: promptTPS,
            genTokPerSec: genTPS,
            ttftMs: ttftMs,
            elapsedSeconds: totalElapsed,
            hostPlatform: report.hostPlatform,
            createdAt: ISO8601DateFormatter().string(from: Date())
        )
        try? database?.insertModelBenchmark(record)
        return record
        #else
        throw GGUFInspectorError.unsupportedQuantization(
            "In-process llama.cpp benchmarking is not linked on this platform; inspect & quantize work natively, or benchmark via a local Ollama/llama-server endpoint."
        )
        #endif
    }
}

extension ModelBenchmarker {
    static func calculateAverage(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0.0 }
        let sum = values.reduce(0.0, +)
        return sum / Float(values.count)
    }
}

extension ModelBenchmarker {
    static func calculateMaxLatency(_ results: [Float]) -> Float {
        guard !results.isEmpty else { return 0.0 }
        return results.max() ?? 0.0
    }
}

extension ModelBenchmarker {
    static func calculateAverageLatency(_ results: [Float]) -> Float {
        guard !results.isEmpty else { return 0.0 }
        let sum = results.reduce(0.0, +)
        return sum / Float(results.count)
    }
}
