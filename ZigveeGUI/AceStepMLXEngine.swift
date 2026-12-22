import AVFoundation
import Compression
import Foundation
import MLX
import MLXFast
import MLXNN
import MLXRandom

// MARK: - Public Request, Progress & Result Types

enum AceStepAudioFormat: String, CaseIterable, Identifiable, Codable {
    case m4a = "m4a"
    case wav = "wav"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .m4a: return "M4A (AAC + Cover Art)"
        case .wav: return "WAV (Lossless 48 kHz)"
        }
    }
}

enum AceStepSamplerMode: String, CaseIterable, Identifiable, Codable {
    case euler = "euler"
    case heun = "heun"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .euler: return "Euler (Fastest)"
        case .heun: return "Heun (Higher Detail)"
        }
    }
}

struct AceStepMusicRequest: Sendable {
    var caption: String
    var lyrics: String = ""
    var instrumental: Bool = false
    var vocalGender: String = ""       // "", "male", "female", "duet", "choir"
    var vocalLanguage: String = "en"   // "en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "hi", "unknown"
    var bpm: Int = 120
    var durationSeconds: Double = 30.0 // 10...300
    var keyScale: String = ""          // e.g. "A Minor", "C Major", or ""
    var timeSignature: String = "4/4"  // "4/4", "3/4", "2/4", "6/8", or ""
    var inferenceSteps: Int = 8        // Turbo default 8; Base/SFT default 32
    var guidanceScale: Float = 1.0     // 1.0 for Turbo; ~7.0 for Base/SFT CFG
    var shift: Float = 3.0
    var variantSubdirectory: String = "acestep-v15-turbo"
    var samplerMode: AceStepSamplerMode = .euler
    var seed: UInt64? = nil
    var fadeInSeconds: Double = 0.0
    var fadeOutSeconds: Double = 0.0
    var audioFormat: AceStepAudioFormat = .m4a
    var outputName: String = ""
    var coverArtURL: URL? = nil
    var modelsRootDirectory: URL
    var outputDirectory: URL
}

struct AceStepMusicProgress: Sendable {
    var stage: String
    var fraction: Double
    var detail: String
}

struct AceStepMusicResult: Sendable {
    var outputURL: URL
    var durationSeconds: Double
    var sampleRate: Int
    var seedUsed: UInt64
    var elapsedSeconds: Double
    var effectiveCaption: String
}

// MARK: - Prompt Formatting (1:1 parity with ACE-Step v1.5 conditioning_text & metadata_utils)

enum AceStepPromptBuilder {
    static let defaultDiTInstruction = "Fill the audio semantic mask based on the given conditions:"

    static func normalizedTimeSignature(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "2", "2/4": return "2"
        case "3", "3/4": return "3"
        case "4", "4/4": return "4"
        case "6", "6/8": return "6"
        default: return "N/A"
        }
    }

    static func buildEffectiveCaption(
        caption: String,
        instrumental: Bool,
        vocalGender: String,
        singerStyleHint: String = ""
    ) -> String {
        var result = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let style = singerStyleHint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !style.isEmpty && !result.localizedCaseInsensitiveContains(style) {
            result = "\(style), \(result)"
        }
        let gender = vocalGender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func replaceRegex(_ text: String, pattern: String, with replacement: String) -> String {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return text
            }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return rx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
        }

        if instrumental {
            result = replaceRegex(result, pattern: #"\b(confident\s+)?(solo\s+)?(male|female|duet|choir)\s+(lead\s+)?(vocals?|vocalist|voice|singer)\b,?\s*"#, with: "")
            result = replaceRegex(result, pattern: #"\s*,\s*,+"#, with: ", ").trimmingCharacters(in: CharacterSet(charactersIn: ", "))
            return result
        }

        if !gender.isEmpty && gender != "unknown" && gender != "auto" {
            switch gender {
            case "female":
                result = replaceRegex(result, pattern: #"\b(male|man|boy|baritone|tenor)\s+(lead\s+)?(vocals?|vocalist|voice|singer)\b"#, with: "female $2$3")
                result = replaceRegex(result, pattern: #"\bmale\b"#, with: "female")
                if !result.localizedCaseInsensitiveContains("female vocalist") {
                    result = "female vocalist, solo female lead vocals, clear female singing voice, \(result)"
                }
            case "male":
                result = replaceRegex(result, pattern: #"\b(female|woman|girl|soprano|alto)\s+(lead\s+)?(vocals?|vocalist|voice|singer)\b"#, with: "male $2$3")
                result = replaceRegex(result, pattern: #"\bfemale\b"#, with: "male")
                if !result.localizedCaseInsensitiveContains("male vocalist") {
                    result = "male vocalist, solo male lead vocals, clear male singing voice, \(result)"
                }
            case "duet":
                result = replaceRegex(result, pattern: #"\b(solo\s+)?(male|female)\s+(lead\s+)?(vocals?|vocalist)\b"#, with: "male and female duet $3$4")
                if !result.localizedCaseInsensitiveContains("duet") {
                    result = "male and female vocal duet, \(result)"
                }
            case "choir":
                result = replaceRegex(result, pattern: #"\b(solo\s+)?(male|female)\s+(lead\s+)?(vocals?|vocalist)\b"#, with: "choir $3$4")
                if !result.localizedCaseInsensitiveContains("choir") {
                    result = "harmonized choir vocals, \(result)"
                }
            default:
                let tag = "\(gender) vocalist"
                if !result.localizedCaseInsensitiveContains(tag) {
                    result = "\(tag), \(result)"
                }
            }
        }
        return result
    }

    static func buildTextPrompt(
        caption: String,
        bpm: Int,
        durationSeconds: Double,
        keyScale: String,
        timeSignature: String
    ) -> String {
        let bpmStr = bpm > 0 ? "\(bpm)" : "N/A"
        let keyStr = keyScale.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "N/A" : keyScale.trimmingCharacters(in: .whitespacesAndNewlines)
        let tsStr = normalizedTimeSignature(timeSignature)
        let durStr = "\(Int(round(durationSeconds))) seconds"
        let metas = """
        - bpm: \(bpmStr)
        - timesignature: \(tsStr)
        - keyscale: \(keyStr)
        - duration: \(durStr)
        """
        return """
        # Instruction
        \(defaultDiTInstruction)

        # Caption
        \(caption)

        # Metas
        \(metas)<|endoftext|>
        """
    }

    static func buildLyricsPrompt(
        lyrics: String,
        instrumental: Bool,
        vocalLanguage: String
    ) -> String {
        if instrumental {
            return "# Languages\nunknown\n\n# Lyric\n[Instrumental]<|endoftext|>"
        }
        let cleanLyrics = lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = cleanLyrics.isEmpty ? "[Instrumental]" : cleanLyrics
        let lang = vocalLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "en" : vocalLanguage.lowercased()
        return "# Languages\n\(lang)\n\n# Lyric\n\(body)<|endoftext|>"
    }

    static func timestepSchedule(shift: Float = 3.0, steps: Int = 8) -> [Float] {
        let shiftTable: [Float: [Float]] = [
            1.0: [1.0, 0.875, 0.75, 0.625, 0.5, 0.375, 0.25, 0.125],
            2.0: [1.0, 0.9333333333, 0.8571428571, 0.7692307692, 0.6666666667, 0.5454545455, 0.4, 0.2222222222],
            3.0: [1.0, 0.9545454545, 0.9, 0.8333333333, 0.75, 0.6428571429, 0.5, 0.3]
        ]
        if steps == 8, let preset = shiftTable[shift] {
            return preset
        }
        let n = max(1, min(120, steps))
        var raw = (0..<n).map { Float(1.0 - Double($0) / Double(n)) }
        if shift != 1.0 {
            raw = raw.map { t in (shift * t) / (1.0 + (shift - 1.0) * t) }
        }
        return raw
    }
}

// MARK: - Pure-Swift PyTorch ZIP Loader for silence_latent.pt

enum SilenceLatentLoader {
    /// Extracts raw float32 `[1, 64, 15000]` tensor from `silence_latent.pt` (PyTorch ZIP archive)
    /// and returns `[1, 15000, 64]` MLXArray (`NLC`), matching `torch.load(...).transpose(1, 2)`.
    static func load(from url: URL, dtype: DType = .bfloat16) throws -> MLXArray {
        let rawBytes = try extractZipEntry(archiveURL: url, suffix: "/data/0")
        let expectedFloats = 64 * 15_000
        let expectedBytes = expectedFloats * MemoryLayout<Float>.size
        guard rawBytes.count >= expectedBytes else {
            throw NSError(
                domain: "SilenceLatentLoader",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected silence_latent.pt payload size (\(rawBytes.count) bytes, expected \(expectedBytes))."]
            )
        }
        let floats: [Float] = rawBytes.withUnsafeBytes { buf in
            let ptr = buf.bindMemory(to: Float.self)
            return Array(ptr.prefix(expectedFloats))
        }
        // Stored as [1, 64, 15000] -> transpose(0, 2, 1) -> [1, 15000, 64]
        let arr = MLXArray(floats, [1, 64, 15_000]).transposed(0, 2, 1)
        return arr.asType(dtype)
    }

    /// Minimal ZIP local-file-header scanner supporting stored (method 0) and raw-deflate (method 8) entries.
    private static func extractZipEntry(archiveURL: URL, suffix: String) throws -> Data {
        let data = try Data(contentsOf: archiveURL)
        let bytes = [UInt8](data)
        var offset = 0

        func readUInt16(_ i: Int) -> Int {
            Int(bytes[i]) | (Int(bytes[i + 1]) << 8)
        }
        func readUInt32(_ i: Int) -> Int {
            Int(bytes[i]) | (Int(bytes[i + 1]) << 8) | (Int(bytes[i + 2]) << 16) | (Int(bytes[i + 3]) << 24)
        }

        // Locate End of Central Directory (EOCD) signature 0x06054b50 from tail for reliable compressed/uncompressed sizes
        var eocdOffset = -1
        let searchStart = max(0, bytes.count - 65_557)
        if bytes.count >= 22 {
            var i = bytes.count - 22
            while i >= searchStart {
                if bytes[i] == 0x50 && bytes[i + 1] == 0x4b && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                    eocdOffset = i
                    break
                }
                i -= 1
            }
        }
        guard eocdOffset >= 0 else {
            throw NSError(domain: "SilenceLatentLoader", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid ZIP archive: \(archiveURL.lastPathComponent)"])
        }

        let cdEntries = readUInt16(eocdOffset + 10)
        offset = readUInt32(eocdOffset + 16)

        for _ in 0..<cdEntries {
            guard offset + 46 <= bytes.count,
                  bytes[offset] == 0x50, bytes[offset + 1] == 0x4b, bytes[offset + 2] == 0x01, bytes[offset + 3] == 0x02 else {
                break
            }
            let method = readUInt16(offset + 10)
            let compSize = readUInt32(offset + 20)
            let uncompSize = readUInt32(offset + 24)
            let nameLen = readUInt16(offset + 28)
            let extraLen = readUInt16(offset + 30)
            let commentLen = readUInt16(offset + 32)
            let localHeaderOffset = readUInt32(offset + 42)
            let nameData = data.subdata(in: (offset + 46)..<(offset + 46 + nameLen))
            let name = String(data: nameData, encoding: .utf8) ?? ""

            if name.hasSuffix(suffix) {
                let lhNameLen = readUInt16(localHeaderOffset + 26)
                let lhExtraLen = readUInt16(localHeaderOffset + 28)
                let payloadStart = localHeaderOffset + 30 + lhNameLen + lhExtraLen
                let payload = data.subdata(in: payloadStart..<(payloadStart + compSize))
                if method == 0 {
                    return payload
                } else if method == 8 {
                    var dst = Data(count: uncompSize)
                    let decodedCount = dst.withUnsafeMutableBytes { dstPtr in
                        payload.withUnsafeBytes { srcPtr in
                            compression_decode_buffer(
                                dstPtr.bindMemory(to: UInt8.self).baseAddress!,
                                uncompSize,
                                srcPtr.bindMemory(to: UInt8.self).baseAddress!,
                                compSize,
                                nil,
                                COMPRESSION_ZLIB
                            )
                        }
                    }
                    guard decodedCount == uncompSize else {
                        throw NSError(domain: "SilenceLatentLoader", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to inflate \(name)"])
                    }
                    return dst
                }
            }
            offset += 46 + nameLen + extraLen + commentLen
        }
        throw NSError(domain: "SilenceLatentLoader", code: 5, userInfo: [NSLocalizedDescriptionKey: "Entry matching \(suffix) not found in \(archiveURL.lastPathComponent)"])
    }
}

// MARK: - Shared MLX Helpers (RoPE & Sliding Window Mask)

private func rotateHalf(_ x: MLXArray) -> MLXArray {
    let half = x.dim(-1) / 2
    let x1 = x[.ellipsis, 0..<half]
    let x2 = x[.ellipsis, half..<(half * 2)]
    return concatenated([-x2, x1], axis: -1)
}

private func applyRoPE(_ q: MLXArray, _ k: MLXArray, cos: MLXArray, sin: MLXArray) -> (MLXArray, MLXArray) {
    let qEmbed = (q * cos) + (rotateHalf(q) * sin)
    let kEmbed = (k * cos) + (rotateHalf(k) * sin)
    return (qEmbed, kEmbed)
}

func makeRoPETables(seqLen: Int, headDim: Int, theta: Float = 1_000_000.0, dtype: DType) -> (cos: MLXArray, sin: MLXArray) {
    let arangeEven = MLXArray(stride(from: Float(0), to: Float(headDim), by: 2))
    let invFreq = MLXArray(1.0 as Float) / pow(MLXArray(theta), arangeEven / Float(headDim))
    let positions = MLXArray(0..<seqLen).asType(.float32)
    let freqs = positions.expandedDimensions(axis: 1) * invFreq.expandedDimensions(axis: 0) // [L, headDim/2]
    let emb = concatenated([freqs, freqs], axis: -1) // [L, headDim]
    let c = cos(emb).asType(dtype).reshaped([1, 1, seqLen, headDim])
    let s = sin(emb).asType(dtype).reshaped([1, 1, seqLen, headDim])
    return (c, s)
}

private func makeSlidingWindowMask(seqLen: Int, windowSize: Int, dtype: DType) -> MLXArray {
    let idx = MLXArray(0..<seqLen)
    let diff = abs(idx.expandedDimensions(axis: 1) - idx.expandedDimensions(axis: 0))
    let zeros = MLXArray.zeros(diff.shape, dtype: dtype)
    let negInf = MLXArray.full(diff.shape, values: MLXArray(Float(-1e9)).asType(dtype))
    let mask = which(diff .<= MLXArray(windowSize), zeros, negInf)
    return mask.reshaped([1, 1, seqLen, seqLen])
}

// MARK: - Stage 1: Qwen3-Embedding-0.6B (Text & Lyric Encoder)

private final class Qwen3SwiGLUMLP: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(hiddenSize: Int, intermediateSize: Int) {
        self._gateProj.wrappedValue = Linear(hiddenSize, intermediateSize, bias: false)
        self._upProj.wrappedValue = Linear(hiddenSize, intermediateSize, bias: false)
        self._downProj.wrappedValue = Linear(intermediateSize, hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

private final class Qwen3Attention: Module {
    let numHeads: Int
    let numKVHeads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    init(hiddenSize: Int, numHeads: Int, numKVHeads: Int, headDim: Int, rmsNormEps: Float) {
        self.numHeads = numHeads
        self.numKVHeads = numKVHeads
        self.headDim = headDim
        self.scale = 1.0 / sqrt(Float(headDim))

        self._qProj.wrappedValue = Linear(hiddenSize, numHeads * headDim, bias: false)
        self._kProj.wrappedValue = Linear(hiddenSize, numKVHeads * headDim, bias: false)
        self._vProj.wrappedValue = Linear(hiddenSize, numKVHeads * headDim, bias: false)
        self._oProj.wrappedValue = Linear(numHeads * headDim, hiddenSize, bias: false)
        self._qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: rmsNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: rmsNormEps)
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode) -> MLXArray {
        let B = x.dim(0)
        let L = x.dim(1)
        var q = qNorm(qProj(x).reshaped([B, L, numHeads, headDim])).transposed(0, 2, 1, 3)
        var k = kNorm(kProj(x).reshaped([B, L, numKVHeads, headDim])).transposed(0, 2, 1, 3)
        let v = vProj(x).reshaped([B, L, numKVHeads, headDim]).transposed(0, 2, 1, 3)
        (q, k) = applyRoPE(q, k, cos: cos, sin: sin)

        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: mask)
        return oProj(out.transposed(0, 2, 1, 3).reshaped([B, L, numHeads * headDim]))
    }
}

private final class Qwen3Layer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen3Attention
    @ModuleInfo(key: "mlp") var mlp: Qwen3SwiGLUMLP
    @ModuleInfo(key: "input_layernorm") var inputLayerNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayerNorm: RMSNorm

    init(hiddenSize: Int, intermediateSize: Int, numHeads: Int, numKVHeads: Int, headDim: Int, rmsNormEps: Float) {
        self._selfAttn.wrappedValue = Qwen3Attention(
            hiddenSize: hiddenSize, numHeads: numHeads, numKVHeads: numKVHeads, headDim: headDim, rmsNormEps: rmsNormEps
        )
        self._mlp.wrappedValue = Qwen3SwiGLUMLP(hiddenSize: hiddenSize, intermediateSize: intermediateSize)
        self._inputLayerNorm.wrappedValue = RMSNorm(dimensions: hiddenSize, eps: rmsNormEps)
        self._postAttentionLayerNorm.wrappedValue = RMSNorm(dimensions: hiddenSize, eps: rmsNormEps)
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode) -> MLXArray {
        var h = x + selfAttn(inputLayerNorm(x), cos: cos, sin: sin, mask: mask)
        h = h + mlp(postAttentionLayerNorm(h))
        return h
    }
}

private final class Qwen3EmbeddingModel: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [Qwen3Layer]
    @ModuleInfo(key: "norm") var norm: RMSNorm

    init(
        vocabSize: Int = 151_669,
        hiddenSize: Int = 1024,
        intermediateSize: Int = 3072,
        numLayers: Int = 28,
        numHeads: Int = 16,
        numKVHeads: Int = 8,
        headDim: Int = 128,
        rmsNormEps: Float = 1e-6
    ) {
        self._embedTokens.wrappedValue = Embedding(embeddingCount: vocabSize, dimensions: hiddenSize)
        self._layers.wrappedValue = (0..<numLayers).map { _ in
            Qwen3Layer(
                hiddenSize: hiddenSize, intermediateSize: intermediateSize,
                numHeads: numHeads, numKVHeads: numKVHeads, headDim: headDim, rmsNormEps: rmsNormEps
            )
        }
        self._norm.wrappedValue = RMSNorm(dimensions: hiddenSize, eps: rmsNormEps)
    }

    func forwardText(_ inputIDs: MLXArray) -> MLXArray {
        var h = embedTokens(inputIDs) // [1, L, 1024]
        let L = h.dim(1)
        let (c, s) = makeRoPETables(seqLen: L, headDim: 128, theta: 1_000_000.0, dtype: h.dtype)
        let mask: MLXFast.ScaledDotProductAttentionMaskMode = L > 1 ? .causal : .none
        for layer in layers {
            h = layer(h, cos: c, sin: s, mask: mask)
        }
        return norm(h)
    }

    func lookupLyricEmbeddings(_ lyricIDs: MLXArray) -> MLXArray {
        embedTokens(lyricIDs)
    }
}

// MARK: - Stage 2A: AceStepConditionEncoder (Text Projector + Lyric Encoder + Timbre Encoder)

private final class AceStepBiEncoder: Module {
    let isTimbre: Bool
    @ModuleInfo(key: "embed_tokens") var embedTokens: Linear
    @ModuleInfo(key: "layers") var layers: [Qwen3Layer]
    @ModuleInfo(key: "norm") var norm: RMSNorm
    var layerTypes: [String]

    init(inputDim: Int, hiddenSize: Int, intermediateSize: Int, numLayers: Int, isTimbre: Bool) {
        self.isTimbre = isTimbre
        self._embedTokens.wrappedValue = Linear(inputDim, hiddenSize, bias: true)
        self._layers.wrappedValue = (0..<numLayers).map { _ in
            Qwen3Layer(
                hiddenSize: hiddenSize, intermediateSize: intermediateSize,
                numHeads: 16, numKVHeads: 8, headDim: 128, rmsNormEps: 1e-6
            )
        }
        self._norm.wrappedValue = RMSNorm(dimensions: hiddenSize, eps: 1e-6)
        self.layerTypes = (0..<numLayers).map { ($0 % 2 == 0) ? "sliding_attention" : "full_attention" }
    }

    func callAsFunction(_ inputsEmbeds: MLXArray) -> MLXArray {
        var h = embedTokens(inputsEmbeds)
        let L = h.dim(1)
        let (c, s) = makeRoPETables(seqLen: L, headDim: 128, theta: 1_000_000.0, dtype: h.dtype)
        let slidingMask = makeSlidingWindowMask(seqLen: L, windowSize: 128, dtype: h.dtype)
        for (idx, layer) in layers.enumerated() {
            let mode: MLXFast.ScaledDotProductAttentionMaskMode = (layerTypes[idx] == "sliding_attention") ? .array(slidingMask) : .none
            h = layer(h, cos: c, sin: s, mask: mode)
        }
        h = norm(h)
        if isTimbre {
            // Timbre encoder takes first position [1, 1, hiddenSize]
            return h[0..., 0..<1, 0...]
        }
        return h
    }
}

private final class AceStepConditionEncoderModel: Module {
    @ModuleInfo(key: "text_projector") var textProjector: Linear
    @ModuleInfo(key: "lyric_encoder") var lyricEncoder: AceStepBiEncoder
    @ModuleInfo(key: "timbre_encoder") var timbreEncoder: AceStepBiEncoder

    override init() {
        self._textProjector.wrappedValue = Linear(1024, 2048, bias: false)
        self._lyricEncoder.wrappedValue = AceStepBiEncoder(
            inputDim: 1024, hiddenSize: 2048, intermediateSize: 6144, numLayers: 8, isTimbre: false
        )
        self._timbreEncoder.wrappedValue = AceStepBiEncoder(
            inputDim: 64, hiddenSize: 2048, intermediateSize: 6144, numLayers: 4, isTimbre: true
        )
    }

    func encode(textHidden: MLXArray, lyricHidden: MLXArray, referLatent: MLXArray) -> MLXArray {
        let textProj = textProjector(textHidden)          // [1, L_txt, 2048]
        let lyricOut = lyricEncoder(lyricHidden)          // [1, L_lyr, 2048]
        let timbreOut = timbreEncoder(referLatent)        // [1, 1, 2048]
        // Exact order from AceStepConditionEncoder.forward:
        // pack(lyric, timbre) then pack(result, text) -> [lyric, timbre, text]
        return concatenated([lyricOut, timbreOut, textProj], axis: 1)
    }
}

// MARK: - Stage 2B: AceStepDiTDecoder (24-Layer Turbo Flow-Matching DiT)

private final class CrossAttentionCache {
    var keys: [Int: MLXArray] = [:]
    var values: [Int: MLXArray] = [:]
}

private final class DiTAttention: Module {
    let numHeads: Int
    let numKVHeads: Int
    let headDim: Int
    let scale: Float
    let layerIdx: Int
    let isCrossAttention: Bool

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    init(hiddenSize: Int, numHeads: Int, numKVHeads: Int, headDim: Int, rmsNormEps: Float, layerIdx: Int, isCrossAttention: Bool) {
        self.numHeads = numHeads
        self.numKVHeads = numKVHeads
        self.headDim = headDim
        self.scale = 1.0 / sqrt(Float(headDim))
        self.layerIdx = layerIdx
        self.isCrossAttention = isCrossAttention

        self._qProj.wrappedValue = Linear(hiddenSize, numHeads * headDim, bias: false)
        self._kProj.wrappedValue = Linear(hiddenSize, numKVHeads * headDim, bias: false)
        self._vProj.wrappedValue = Linear(hiddenSize, numKVHeads * headDim, bias: false)
        self._oProj.wrappedValue = Linear(numHeads * headDim, hiddenSize, bias: false)
        self._qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: rmsNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: rmsNormEps)
    }

    func callAsFunction(
        _ x: MLXArray,
        cos: MLXArray? = nil,
        sin: MLXArray? = nil,
        mask: MLXFast.ScaledDotProductAttentionMaskMode = .none,
        encoderHidden: MLXArray? = nil,
        cache: CrossAttentionCache? = nil
    ) -> MLXArray {
        let B = x.dim(0)
        let L = x.dim(1)
        var q = qNorm(qProj(x).reshaped([B, L, numHeads, headDim])).transposed(0, 2, 1, 3)

        let k: MLXArray
        let v: MLXArray
        if isCrossAttention, let enc = encoderHidden {
            if let cache, let ck = cache.keys[layerIdx], let cv = cache.values[layerIdx] {
                k = ck
                v = cv
            } else {
                let encL = enc.dim(1)
                let ck = kNorm(kProj(enc).reshaped([B, encL, numKVHeads, headDim])).transposed(0, 2, 1, 3)
                let cv = vProj(enc).reshaped([B, encL, numKVHeads, headDim]).transposed(0, 2, 1, 3)
                cache?.keys[layerIdx] = ck
                cache?.values[layerIdx] = cv
                k = ck
                v = cv
            }
        } else {
            var sk = kNorm(kProj(x).reshaped([B, L, numKVHeads, headDim])).transposed(0, 2, 1, 3)
            let sv = vProj(x).reshaped([B, L, numKVHeads, headDim]).transposed(0, 2, 1, 3)
            if let cos, let sin {
                (q, sk) = applyRoPE(q, sk, cos: cos, sin: sin)
            }
            k = sk
            v = sv
        }

        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: mask)
        return oProj(out.transposed(0, 2, 1, 3).reshaped([B, L, numHeads * headDim]))
    }
}

private final class DiTLayer: Module {
    let layerType: String
    @ModuleInfo(key: "self_attn_norm") var selfAttnNorm: RMSNorm
    @ModuleInfo(key: "self_attn") var selfAttn: DiTAttention
    @ModuleInfo(key: "cross_attn_norm") var crossAttnNorm: RMSNorm
    @ModuleInfo(key: "cross_attn") var crossAttn: DiTAttention
    @ModuleInfo(key: "mlp_norm") var mlpNorm: RMSNorm
    @ModuleInfo(key: "mlp") var mlp: Qwen3SwiGLUMLP
    @ParameterInfo(key: "scale_shift_table") var scaleShiftTable: MLXArray

    init(hiddenSize: Int, intermediateSize: Int, numHeads: Int, numKVHeads: Int, headDim: Int, rmsNormEps: Float, layerIdx: Int, layerType: String) {
        self.layerType = layerType
        self._selfAttnNorm.wrappedValue = RMSNorm(dimensions: hiddenSize, eps: rmsNormEps)
        self._selfAttn.wrappedValue = DiTAttention(
            hiddenSize: hiddenSize, numHeads: numHeads, numKVHeads: numKVHeads,
            headDim: headDim, rmsNormEps: rmsNormEps, layerIdx: layerIdx, isCrossAttention: false
        )
        self._crossAttnNorm.wrappedValue = RMSNorm(dimensions: hiddenSize, eps: rmsNormEps)
        self._crossAttn.wrappedValue = DiTAttention(
            hiddenSize: hiddenSize, numHeads: numHeads, numKVHeads: numKVHeads,
            headDim: headDim, rmsNormEps: rmsNormEps, layerIdx: layerIdx, isCrossAttention: true
        )
        self._mlpNorm.wrappedValue = RMSNorm(dimensions: hiddenSize, eps: rmsNormEps)
        self._mlp.wrappedValue = Qwen3SwiGLUMLP(hiddenSize: hiddenSize, intermediateSize: intermediateSize)
        self._scaleShiftTable.wrappedValue = MLXArray.zeros([1, 6, hiddenSize])
    }

    func callAsFunction(
        _ x: MLXArray,
        cos: MLXArray,
        sin: MLXArray,
        temb: MLXArray,
        selfMask: MLXFast.ScaledDotProductAttentionMaskMode,
        encoderHidden: MLXArray,
        cache: CrossAttentionCache
    ) -> MLXArray {
        let modulation = scaleShiftTable + temb // [B, 6, D]
        let parts = split(modulation, parts: 6, axis: 1)
        let shiftMSA = parts[0], scaleMSA = parts[1], gateMSA = parts[2]
        let cShift = parts[3], cScale = parts[4], cGate = parts[5]

        let one = MLXArray(Float(1.0)).asType(x.dtype)
        var h = x
        let n1 = selfAttnNorm(h) * (one + scaleMSA) + shiftMSA
        h = h + selfAttn(n1, cos: cos, sin: sin, mask: selfMask) * gateMSA

        let n2 = crossAttnNorm(h)
        h = h + crossAttn(n2, mask: .none, encoderHidden: encoderHidden, cache: cache)

        let n3 = mlpNorm(h) * (one + cScale) + cShift
        h = h + mlp(n3) * cGate
        return h
    }
}

private final class TimestepEmbedder: Module {
    let inChannels: Int = 256
    let scale: Float = 1000.0
    @ModuleInfo(key: "linear_1") var linear1: Linear
    @ModuleInfo(key: "linear_2") var linear2: Linear
    @ModuleInfo(key: "time_proj") var timeProj: Linear

    init(timeEmbedDim: Int = 2048) {
        self._linear1.wrappedValue = Linear(256, timeEmbedDim, bias: true)
        self._linear2.wrappedValue = Linear(timeEmbedDim, timeEmbedDim, bias: true)
        self._timeProj.wrappedValue = Linear(timeEmbedDim, timeEmbedDim * 6, bias: true)
    }

    func callAsFunction(_ t: MLXArray, dtype: DType) -> (temb: MLXArray, proj: MLXArray) {
        let half = inChannels / 2
        let scaledT = t.asType(.float32) * scale
        let freqs = exp(-log(Float(10_000.0)) * MLXArray(0..<half).asType(.float32) / Float(half))
        let args = scaledT.expandedDimensions(axis: 1) * freqs.expandedDimensions(axis: 0)
        let tFreq = concatenated([cos(args), sin(args)], axis: -1).asType(dtype)
        let temb = linear2(silu(linear1(tFreq)))
        let proj = timeProj(silu(temb)).reshaped([t.dim(0), 6, -1])
        return (temb, proj)
    }
}

private final class AceStepDiTDecoderModel: Module {
    let patchSize: Int = 2
    let slidingWindow: Int = 128

    @ModuleInfo(key: "proj_in") var projIn: Conv1d
    @ModuleInfo(key: "time_embed") var timeEmbed: TimestepEmbedder
    @ModuleInfo(key: "time_embed_r") var timeEmbedR: TimestepEmbedder
    @ModuleInfo(key: "condition_embedder") var conditionEmbedder: Linear
    @ModuleInfo(key: "layers") var layers: [DiTLayer]
    @ModuleInfo(key: "norm_out") var normOut: RMSNorm
    @ModuleInfo(key: "proj_out") var projOut: ConvTransposed1d
    @ParameterInfo(key: "scale_shift_table") var scaleShiftTable: MLXArray

    init(numLayers: Int = 24, hiddenSize: Int = 2048, intermediateSize: Int = 6144) {
        self._projIn.wrappedValue = Conv1d(inputChannels: 192, outputChannels: hiddenSize, kernelSize: 2, stride: 2, padding: 0, bias: true)
        self._timeEmbed.wrappedValue = TimestepEmbedder(timeEmbedDim: hiddenSize)
        self._timeEmbedR.wrappedValue = TimestepEmbedder(timeEmbedDim: hiddenSize)
        self._conditionEmbedder.wrappedValue = Linear(hiddenSize, hiddenSize, bias: true)
        self._layers.wrappedValue = (0..<numLayers).map { idx in
            let lt = ((idx + 1) % 2 == 1) ? "sliding_attention" : "full_attention"
            return DiTLayer(
                hiddenSize: hiddenSize, intermediateSize: intermediateSize,
                numHeads: 16, numKVHeads: 8, headDim: 128, rmsNormEps: 1e-6,
                layerIdx: idx, layerType: lt
            )
        }
        self._normOut.wrappedValue = RMSNorm(dimensions: hiddenSize, eps: 1e-6)
        self._projOut.wrappedValue = ConvTransposed1d(inputChannels: hiddenSize, outputChannels: 64, kernelSize: 2, stride: 2, padding: 0, bias: true)
        self._scaleShiftTable.wrappedValue = MLXArray.zeros([1, 2, hiddenSize])
    }

    func projectCondition(_ encoderHidden: MLXArray) -> MLXArray {
        conditionEmbedder(encoderHidden)
    }

    func callAsFunction(
        xt: MLXArray,
        timestep: MLXArray,
        projectedEncoderHidden: MLXArray,
        contextLatents: MLXArray,
        cos: MLXArray,
        sin: MLXArray,
        slidingMask: MLXArray,
        cache: CrossAttentionCache
    ) -> MLXArray {
        let dtype = xt.dtype
        let (tembT, projT) = timeEmbed(timestep, dtype: dtype)
        let zeroDelta = MLXArray.zeros(timestep.shape, dtype: dtype)
        let (tembR, projR) = timeEmbedR(zeroDelta, dtype: dtype)
        let temb = tembT + tembR
        let timestepProj = projT + projR

        var h = concatenated([contextLatents, xt], axis: -1) // [B, T, 192]
        let originalLen = h.dim(1)
        if originalLen % patchSize != 0 {
            let padLen = patchSize - (originalLen % patchSize)
            let pad = MLXArray.zeros([h.dim(0), padLen, h.dim(2)], dtype: dtype)
            h = concatenated([h, pad], axis: 1)
        }

        h = projIn(h) // [B, T/2, 2048]

        for layer in layers {
            let mode: MLXFast.ScaledDotProductAttentionMaskMode = (layer.layerType == "sliding_attention") ? .array(slidingMask) : .none
            h = layer(h, cos: cos, sin: sin, temb: timestepProj, selfMask: mode, encoderHidden: projectedEncoderHidden, cache: cache)
        }

        let parts = split(scaleShiftTable + temb.expandedDimensions(axis: 1), parts: 2, axis: 1)
        let shift = parts[0], scale = parts[1]
        let one = MLXArray(Float(1.0)).asType(dtype)
        h = normOut(h) * (one + scale) + shift
        h = projOut(h) // [B, T_padded, 64]
        return h[0..., 0..<originalLen, 0...]
    }
}

// MARK: - Stage 3: AutoencoderOobleck Decoder (64-ch 25 Hz Latents -> 48 kHz Stereo Audio)

final class OobleckSnake1d: Module {
    @ParameterInfo(key: "alpha") var alpha: MLXArray
    @ParameterInfo(key: "beta") var beta: MLXArray

    init(channels: Int) {
        self._alpha.wrappedValue = MLXArray.zeros([channels])
        self._beta.wrappedValue = MLXArray.zeros([channels])
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        // Compute in Float32 to prevent exp() overflow in Float16
        let x32 = x.asType(.float32)
        let a = exp(alpha.asType(.float32))
        let b = exp(beta.asType(.float32))
        let s = sin(a * x32)
        let out = x32 + (s * s) / (b + Float(1e-9))
        return out.asType(x.dtype)
    }
}

final class OobleckResidualUnit: Module {
    @ModuleInfo(key: "snake1") var snake1: OobleckSnake1d
    @ModuleInfo(key: "conv1") var conv1: Conv1d
    @ModuleInfo(key: "snake2") var snake2: OobleckSnake1d
    @ModuleInfo(key: "conv2") var conv2: Conv1d

    init(channels: Int, dilation: Int) {
        let pad = ((7 - 1) * dilation) / 2
        self._snake1.wrappedValue = OobleckSnake1d(channels: channels)
        self._conv1.wrappedValue = Conv1d(inputChannels: channels, outputChannels: channels, kernelSize: 7, padding: pad, dilation: dilation, bias: true)
        self._snake2.wrappedValue = OobleckSnake1d(channels: channels)
        self._conv2.wrappedValue = Conv1d(inputChannels: channels, outputChannels: channels, kernelSize: 1, bias: true)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let out = conv2(snake2(conv1(snake1(x))))
        let diff = (x.dim(1) - out.dim(1)) / 2
        if diff > 0 {
            return x[0..., diff..<(x.dim(1) - diff), 0...] + out
        }
        return x + out
    }
}

final class OobleckDecoderBlock: Module {
    @ModuleInfo(key: "snake1") var snake1: OobleckSnake1d
    @ModuleInfo(key: "conv_t1") var convT1: ConvTransposed1d
    @ModuleInfo(key: "res_unit1") var resUnit1: OobleckResidualUnit
    @ModuleInfo(key: "res_unit2") var resUnit2: OobleckResidualUnit
    @ModuleInfo(key: "res_unit3") var resUnit3: OobleckResidualUnit

    init(inputDim: Int, outputDim: Int, stride: Int) {
        let pad = Int(ceil(Double(stride) / 2.0))
        self._snake1.wrappedValue = OobleckSnake1d(channels: inputDim)
        self._convT1.wrappedValue = ConvTransposed1d(
            inputChannels: inputDim, outputChannels: outputDim,
            kernelSize: 2 * stride, stride: stride, padding: pad, bias: true
        )
        self._resUnit1.wrappedValue = OobleckResidualUnit(channels: outputDim, dilation: 1)
        self._resUnit2.wrappedValue = OobleckResidualUnit(channels: outputDim, dilation: 3)
        self._resUnit3.wrappedValue = OobleckResidualUnit(channels: outputDim, dilation: 9)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = convT1(snake1(x))
        h = resUnit1(h)
        h = resUnit2(h)
        h = resUnit3(h)
        return h
    }
}

final class OobleckAudioDecoderModel: Module {
    @ModuleInfo(key: "conv1") var conv1: Conv1d
    @ModuleInfo(key: "block") var block: [OobleckDecoderBlock]
    @ModuleInfo(key: "snake1") var snake1: OobleckSnake1d
    @ModuleInfo(key: "conv2") var conv2: Conv1d

    init(
        channels: Int = 128,
        inputChannels: Int = 64,
        audioChannels: Int = 2,
        downsamplingRatios: [Int] = [2, 4, 4, 6, 10],
        channelMultiples: [Int] = [1, 2, 4, 8, 16]
    ) {
        let strides = Array(downsamplingRatios.reversed()) // [10, 6, 4, 4, 2]
        let cm = [1] + channelMultiples                     // [1, 1, 2, 4, 8, 16]
        self._conv1.wrappedValue = Conv1d(inputChannels: inputChannels, outputChannels: channels * cm.last!, kernelSize: 7, padding: 3, bias: true)
        self._block.wrappedValue = strides.enumerated().map { idx, stride in
            OobleckDecoderBlock(
                inputDim: channels * cm[strides.count - idx],
                outputDim: channels * cm[strides.count - idx - 1],
                stride: stride
            )
        }
        self._snake1.wrappedValue = OobleckSnake1d(channels: channels)
        self._conv2.wrappedValue = Conv1d(inputChannels: channels, outputChannels: audioChannels, kernelSize: 7, padding: 3, bias: false)
    }

    func callAsFunction(_ zNLC: MLXArray) -> MLXArray {
        var h = conv1(zNLC)
        for blk in block {
            h = blk(h)
        }
        return conv2(snake1(h))
    }
}

// MARK: - Complete Sequential 4-Stage ACE-Step v1.5 Turbo Engine

enum AceStepMLXEngine {
    static func defaultModelsDirectory() -> URL {
        let base = StorageLocations.directory(for: .llmModels)
        return base.appendingPathComponent("acestep-v15")
    }

    static func modelsStatus(in root: URL, variantSubdirectory: String = "acestep-v15-turbo") -> (ready: Bool, missing: [String]) {
        let fm = FileManager.default
        let required = [
            "Qwen3-Embedding-0.6B/model.safetensors",
            "Qwen3-Embedding-0.6B/tokenizer.json",
            "\(variantSubdirectory)/model.safetensors",
            "\(variantSubdirectory)/silence_latent.pt",
            "vae/diffusion_pytorch_model.safetensors"
        ]
        let missing = required.filter { !fm.fileExists(atPath: root.appendingPathComponent($0).path) }
        return (missing.isEmpty, missing)
    }

    static func generateSong(
        request: AceStepMusicRequest,
        singerStyleHint: String = "",
        onProgress: @escaping @Sendable (AceStepMusicProgress) -> Void
    ) async throws -> AceStepMusicResult {
        try await Task.detached(priority: .userInitiated) {
            let startTime = Date()
            let root = request.modelsRootDirectory
            let variant = request.variantSubdirectory
            let status = modelsStatus(in: root, variantSubdirectory: variant)
            guard status.ready else {
                throw NSError(
                    domain: "AceStepMLXEngine",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "Missing model files in \(root.path): \(status.missing.joined(separator: ", "))"]
                )
            }

            let effectiveCaption = AceStepPromptBuilder.buildEffectiveCaption(
                caption: request.caption,
                instrumental: request.instrumental,
                vocalGender: request.vocalGender,
                singerStyleHint: singerStyleHint
            )
            let textPrompt = AceStepPromptBuilder.buildTextPrompt(
                caption: effectiveCaption,
                bpm: request.bpm,
                durationSeconds: request.durationSeconds,
                keyScale: request.keyScale,
                timeSignature: request.timeSignature
            )
            let lyricsPrompt = AceStepPromptBuilder.buildLyricsPrompt(
                lyrics: request.lyrics,
                instrumental: request.instrumental,
                vocalLanguage: request.vocalLanguage
            )

            // Cap MLX Metal cache so 8 GB unified memory stays rock solid
            let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
            let use4BitDiT = physicalGB <= 12.0
            Memory.cacheLimit = use4BitDiT ? (512 * 1024 * 1024) : (2 * 1024 * 1024 * 1024)

            // MARK: Stage 1 — Tokenize & Qwen3-Embedding-0.6B
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 1/4: Encoding Style & Lyrics", fraction: 0.05, detail: "Loading Qwen3-Embedding-0.6B…"))

            let tokenizer = try AceStepTokenizer(tokenizerJSONURL: root.appendingPathComponent("Qwen3-Embedding-0.6B/tokenizer.json"))
            let textIDs = tokenizer.encode(textPrompt, maxLength: 256)
            let lyricIDs = tokenizer.encode(lyricsPrompt, maxLength: 2048)

            let textHidden: MLXArray
            let lyricHidden: MLXArray
            do {
                let qwenWeights = try loadArrays(url: root.appendingPathComponent("Qwen3-Embedding-0.6B/model.safetensors"))
                let qwen = Qwen3EmbeddingModel()
                let mapped = qwenWeights.mapValues { $0.asType(.bfloat16) }
                try qwen.update(parameters: ModuleParameters.unflattened(mapped), verify: [.noUnusedKeys, .shapeMismatch])
                if use4BitDiT {
                    quantize(model: qwen, groupSize: 64, bits: 4)
                }
                eval(qwen.parameters())

                let tArr = MLXArray(textIDs).reshaped([1, textIDs.count])
                let lArr = MLXArray(lyricIDs).reshaped([1, lyricIDs.count])
                textHidden = qwen.forwardText(tArr).asType(.bfloat16)
                lyricHidden = qwen.lookupLyricEmbeddings(lArr).asType(.bfloat16)
                eval(textHidden, lyricHidden)
            }
            Memory.clearCache()

            // MARK: Stage 2A — AceStepConditionEncoder + Silence Latent
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 2/4: Building Song Conditioning", fraction: 0.16, detail: "Running Lyric & Timbre Encoders…"))

            let silenceLatent = try SilenceLatentLoader.load(
                from: root.appendingPathComponent("\(variant)/silence_latent.pt"),
                dtype: .bfloat16
            )
            let latentFrames = max(50, min(15_000, Int(round(request.durationSeconds * 25.0))))
            let srcLatents = silenceLatent[0..., 0..<latentFrames, 0...]
            let chunkMasks = MLXArray.ones([1, latentFrames, 64], dtype: .bfloat16)
            let contextLatents = concatenated([srcLatents, chunkMasks], axis: -1) // [1, T, 128]
            let referLatent = silenceLatent[0..., 0..<750, 0...]                  // [1, 750, 64]

            // Load weights once, run ConditionEncoder, build & quantize DiT, then immediately release raw bf16 dictionary!
            let encoderHidden: MLXArray
            let nullConditionEmb: MLXArray?
            var dit: AceStepDiTDecoderModel?
            let bitsLabel = use4BitDiT ? "4-bit Metal" : "8-bit Metal"
            do {
                let aceAllWeights = try loadArrays(url: root.appendingPathComponent("\(variant)/model.safetensors"))
                nullConditionEmb = aceAllWeights["null_condition_emb"]?.asType(.bfloat16)

                do {
                    var encDict: [String: MLXArray] = [:]
                    for (k, v) in aceAllWeights where k.hasPrefix("encoder.") {
                        let stripped = String(k.dropFirst("encoder.".count))
                        if stripped.contains("rotary_emb") || stripped == "timbre_encoder.special_token" {
                            continue
                        }
                        encDict[stripped] = v.asType(.bfloat16)
                    }
                    let condEncoder = AceStepConditionEncoderModel()
                    try condEncoder.update(parameters: ModuleParameters.unflattened(encDict), verify: [.noUnusedKeys, .shapeMismatch])
                    eval(condEncoder.parameters())
                    encoderHidden = condEncoder.encode(textHidden: textHidden, lyricHidden: lyricHidden, referLatent: referLatent)
                    eval(encoderHidden)
                }
                Memory.clearCache()

                // MARK: Stage 2B — Build & Quantize 24-Layer DiT (before releasing raw BF16 weights)
                try Task.checkCancellation()
                onProgress(AceStepMusicProgress(stage: "Stage 3/4: Composing Audio (\(bitsLabel))", fraction: 0.24, detail: "Loading & quantizing \(variant) DiT…"))

                var decDict: [String: MLXArray] = [:]
                for (k, v) in aceAllWeights where k.hasPrefix("decoder.") {
                    var nk = String(k.dropFirst("decoder.".count))
                    if nk.contains("rotary_emb") { continue }
                    var arr = v.asType(.bfloat16)
                    if nk.hasPrefix("proj_in.1.") {
                        nk = nk.replacingOccurrences(of: "proj_in.1.", with: "proj_in.")
                        if nk.hasSuffix(".weight") {
                            // PT Conv1d [out, in, K] -> MLX [out, K, in]
                            arr = arr.swappedAxes(1, 2)
                        }
                    } else if nk.hasPrefix("proj_out.1.") {
                        nk = nk.replacingOccurrences(of: "proj_out.1.", with: "proj_out.")
                        if nk.hasSuffix(".weight") {
                            // PT ConvTranspose1d [in, out, K] -> MLX [out, K, in]
                            arr = arr.transposed(1, 2, 0)
                        }
                    }
                    decDict[nk] = arr
                }

                let loadedDiT = AceStepDiTDecoderModel()
                try loadedDiT.update(parameters: ModuleParameters.unflattened(decDict), verify: [.noUnusedKeys, .shapeMismatch])
                if use4BitDiT {
                    quantize(model: loadedDiT, groupSize: 64, bits: 4)
                } else {
                    quantize(model: loadedDiT, groupSize: 64, bits: 8)
                }
                eval(loadedDiT.parameters())
                dit = loadedDiT
            }
            // Raw 4.5 GB aceAllWeights + decDict are now out of scope and released!
            Memory.clearCache()

            let seedUsed = request.seed ?? UInt64.random(in: 1...UInt64(Int32.max))
            MLXRandom.seed(seedUsed)

            let targetLatents: MLXArray
            do {
                guard let activeDiT = dit else {
                    throw NSError(domain: "AceStepMLXEngine", code: 500, userInfo: [NSLocalizedDescriptionKey: "DiT model not loaded."])
                }
                let projectedEnc = activeDiT.projectCondition(encoderHidden)
                eval(projectedEnc)

                let useCFG = request.guidanceScale > 1.01 && nullConditionEmb != nil
                let projectedUncond: MLXArray?
                if useCFG, let nullEmb = nullConditionEmb {
                    let expandedNull = broadcast(nullEmb, to: encoderHidden.shape)
                    let pU = activeDiT.projectCondition(expandedNull)
                    eval(pU)
                    projectedUncond = pU
                } else {
                    projectedUncond = nil
                }

                let paddedLen = (latentFrames % 2 == 0) ? latentFrames : (latentFrames + 1)
                let patchSeqLen = paddedLen / 2
                let (ropeCos, ropeSin) = makeRoPETables(seqLen: patchSeqLen, headDim: 128, theta: 1_000_000.0, dtype: .bfloat16)
                let slidingMask = makeSlidingWindowMask(seqLen: patchSeqLen, windowSize: 128, dtype: .bfloat16)
                eval(ropeCos, ropeSin, slidingMask)

                let schedule = AceStepPromptBuilder.timestepSchedule(shift: request.shift, steps: request.inferenceSteps)
                let numSteps = schedule.count
                let cache = CrossAttentionCache()
                let uncondCache = CrossAttentionCache()

                func evalVelocity(_ xIn: MLXArray, _ tIn: MLXArray) -> MLXArray {
                    let vCond = activeDiT(
                        xt: xIn,
                        timestep: tIn,
                        projectedEncoderHidden: projectedEnc,
                        contextLatents: contextLatents,
                        cos: ropeCos,
                        sin: ropeSin,
                        slidingMask: slidingMask,
                        cache: cache
                    )
                    if let pUncond = projectedUncond {
                        eval(vCond)
                        let vUncond = activeDiT(
                            xt: xIn,
                            timestep: tIn,
                            projectedEncoderHidden: pUncond,
                            contextLatents: contextLatents,
                            cos: ropeCos,
                            sin: ropeSin,
                            slidingMask: slidingMask,
                            cache: uncondCache
                        )
                        let gs = MLXArray(request.guidanceScale).asType(.bfloat16)
                        return vUncond + gs * (vCond - vUncond)
                    }
                    return vCond
                }

                var xt = MLXRandom.normal([1, latentFrames, 64]).asType(.bfloat16)
                eval(xt)

                for stepIdx in 0..<numSteps {
                    try Task.checkCancellation()
                    let tCurr = schedule[stepIdx]
                    let frac = 0.26 + (0.54 * Double(stepIdx) / Double(max(1, numSteps)))
                    let modeTag = useCFG ? "CFG \(String(format: "%.1f", request.guidanceScale))" : "Turbo"
                    onProgress(AceStepMusicProgress(
                        stage: "Stage 3/4: Composing Audio (\(bitsLabel))",
                        fraction: frac,
                        detail: "\(modeTag) step \(stepIdx + 1) of \(numSteps) (t=\(String(format: "%.2f", tCurr)))…"
                    ))

                    let tArr = MLXArray([tCurr]).asType(.bfloat16)
                    let vt = evalVelocity(xt, tArr)
                    eval(vt)

                    if stepIdx == numSteps - 1 {
                        xt = xt - vt * MLXArray(tCurr).asType(.bfloat16)
                        eval(xt)
                    } else {
                        let tNext = schedule[stepIdx + 1]
                        let dt = tCurr - tNext
                        if request.samplerMode == .heun {
                            let xtPred = xt - vt * MLXArray(dt).asType(.bfloat16)
                            eval(xtPred)
                            let tNextArr = MLXArray([tNext]).asType(.bfloat16)
                            let vt2 = evalVelocity(xtPred, tNextArr)
                            eval(vt2)
                            let vtAvg = (vt + vt2) * MLXArray(Float(0.5)).asType(.bfloat16)
                            xt = xt - vtAvg * MLXArray(dt).asType(.bfloat16)
                        } else {
                            xt = xt - vt * MLXArray(dt).asType(.bfloat16)
                        }
                        eval(xt)
                    }
                }
                targetLatents = xt.asType(.float32)
                eval(targetLatents)
            }
            // Free quantized DiT completely before loading AutoencoderOobleck VAE
            dit = nil
            Memory.clearCache()

            // MARK: Stage 3 — AutoencoderOobleck VAE Decode (Overlap-Discard Chunking)
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 4/4: Decoding 48 kHz Stereo Audio", fraction: 0.84, detail: "Loading AutoencoderOobleck VAE…"))

            let stereoSamples: (left: [Float], right: [Float])
            do {
                let rawVAE = try loadArrays(url: root.appendingPathComponent("vae/diffusion_pytorch_model.safetensors"))
                let vaeDict = convertOobleckDecoderWeights(rawVAE)
                let vae = OobleckAudioDecoderModel()
                try vae.update(parameters: ModuleParameters.unflattened(vaeDict), verify: [.noUnusedKeys, .shapeMismatch])
                eval(vae.parameters())

                let chunkSize = 512
                let overlap = 64
                let upsampleFactor = 1920 // 2 * 4 * 4 * 6 * 10

                var leftAll: [Float] = []
                var rightAll: [Float] = []
                leftAll.reserveCapacity(latentFrames * upsampleFactor)
                rightAll.reserveCapacity(latentFrames * upsampleFactor)

                if latentFrames <= chunkSize {
                    let decoded = vae(targetLatents.asType(.float32)).asType(.float32) // [1, N, 2]
                    eval(decoded)
                    appendStereo(from: decoded, left: &leftAll, right: &rightAll)
                } else {
                    let stride = chunkSize - 2 * overlap
                    let totalChunks = Int(ceil(Double(latentFrames) / Double(stride)))
                    for idx in 0..<totalChunks {
                        try Task.checkCancellation()
                        let coreStart = idx * stride
                        let coreEnd = min(coreStart + stride, latentFrames)
                        let winStart = max(0, coreStart - overlap)
                        let winEnd = min(latentFrames, coreEnd + overlap)

                        let subLatent = targetLatents[0..., winStart..<winEnd, 0...].asType(.float32)
                        let audioChunk = vae(subLatent).asType(.float32) // [1, samples, 2]
                        eval(audioChunk)

                        let trimStart = (coreStart - winStart) * upsampleFactor
                        let trimEnd = (winEnd - coreEnd) * upsampleFactor
                        let totalSamples = audioChunk.dim(1)
                        let endIdx = max(trimStart, totalSamples - trimEnd)
                        let trimmed = audioChunk[0..., trimStart..<endIdx, 0...]
                        eval(trimmed)
                        appendStereo(from: trimmed, left: &leftAll, right: &rightAll)

                        let frac = 0.85 + 0.11 * Double(idx + 1) / Double(max(1, totalChunks))
                        onProgress(AceStepMusicProgress(
                            stage: "Stage 4/4: Decoding 48 kHz Stereo Audio",
                            fraction: frac,
                            detail: "Decoded chunk \(idx + 1) of \(totalChunks)…"
                        ))
                        if (idx + 1) % 3 == 0 {
                            Memory.clearCache()
                        }
                    }
                }
                stereoSamples = (leftAll, rightAll)
            }
            Memory.clearCache()

            // MARK: Stage 4 — Fade-In / Fade-Out, Normalize & Native AVFoundation Export
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 4/4: Exporting Audio File", fraction: 0.97, detail: "Writing 48 kHz \(request.audioFormat.rawValue.uppercased())…"))

            var left = stereoSamples.left
            var right = stereoSamples.right
            let sampleRate = 48_000
            let targetSampleCount = min(left.count, Int(round(request.durationSeconds * Double(sampleRate))))
            if targetSampleCount > 0 && targetSampleCount < left.count {
                left = Array(left.prefix(targetSampleCount))
                right = Array(right.prefix(targetSampleCount))
            }

            applyFadesAndNormalize(
                left: &left,
                right: &right,
                sampleRate: sampleRate,
                fadeInSeconds: request.fadeInSeconds,
                fadeOutSeconds: request.fadeOutSeconds
            )

            try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
            let baseName = sanitizeOutputName(request.outputName)
            let finalURL = uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: request.audioFormat.rawValue)

            if request.audioFormat == .wav {
                try writeWAV(left: left, right: right, sampleRate: sampleRate, to: finalURL)
            } else {
                let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-music-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: tmpWav) }
                try writeWAV(left: left, right: right, sampleRate: sampleRate, to: tmpWav)
                try await exportM4AWithMetadata(
                    sourceWAV: tmpWav,
                    destinationM4A: finalURL,
                    title: baseName,
                    coverArtURL: request.coverArtURL
                )
            }

            let elapsed = Date().timeIntervalSince(startTime)
            onProgress(AceStepMusicProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
            return AceStepMusicResult(
                outputURL: finalURL,
                durationSeconds: Double(left.count) / Double(sampleRate),
                sampleRate: sampleRate,
                seedUsed: seedUsed,
                elapsedSeconds: elapsed,
                effectiveCaption: effectiveCaption
            )
        }.value
    }

    // MARK: - Weight Conversion & Audio Post-Processing Helpers

    /// Converts PyTorch `AutoencoderOobleck` decoder weights (`weight_g` + `weight_v` -> fused `weight`,
    /// axis swaps for Conv1d & ConvTranspose1d, Snake1d squeeze).
    static func convertOobleckDecoderWeights(_ raw: [String: MLXArray]) -> [String: MLXArray] {
        var out: [String: MLXArray] = [:]
        var handled: Set<String> = []
        let keys = raw.keys.filter { $0.hasPrefix("decoder.") }.sorted()

        for key in keys {
            if handled.contains(key) { continue }
            let stripped = String(key.dropFirst("decoder.".count))

            if stripped.hasSuffix(".weight_g") {
                let base = String(stripped.dropLast(".weight_g".count))
                let vKey = "decoder.\(base).weight_v"
                guard let gArr = raw[key]?.asType(.float32),
                      let vArr = raw[vKey]?.asType(.float32) else {
                    handled.insert(key)
                    continue
                }
                // w = g * v / (||v||_dim1..N + 1e-9)
                let vFlat = vArr.reshaped([vArr.dim(0), -1])
                let norm = sqrt((vFlat * vFlat).sum(axis: 1)).reshaped(gArr.shape)
                var w = gArr * vArr / (norm + Float(1e-9))
                if base.contains("conv_t1") {
                    // PT ConvTranspose1d [in, out, K] -> MLX [out, K, in]
                    w = w.transposed(1, 2, 0)
                } else {
                    // PT Conv1d [out, in, K] -> MLX [out, K, in]
                    w = w.swappedAxes(1, 2)
                }
                out["\(base).weight"] = w
                handled.insert(key)
                handled.insert(vKey)
            } else if stripped.hasSuffix(".weight_v") {
                continue
            } else if stripped.hasSuffix(".alpha") || stripped.hasSuffix(".beta") {
                if let val = raw[key]?.asType(.float32) {
                    out[stripped] = val.squeezed()
                }
                handled.insert(key)
            } else {
                if let val = raw[key]?.asType(.float32) {
                    out[stripped] = val
                }
                handled.insert(key)
            }
        }
        return out
    }

    static func appendStereo(from arrayNLC: MLXArray, left: inout [Float], right: inout [Float]) {
        let count = arrayNLC.dim(1)
        let flat = arrayNLC.asType(.float32).asArray(Float.self)
        guard flat.count >= count * 2 else { return }
        for i in 0..<count {
            left.append(flat[i * 2])
            right.append(flat[i * 2 + 1])
        }
    }

    static func applyFadesAndNormalize(
        left: inout [Float],
        right: inout [Float],
        sampleRate: Int,
        fadeInSeconds: Double,
        fadeOutSeconds: Double
    ) {
        let count = min(left.count, right.count)
        guard count > 0 else { return }

        // Remove NaNs/Infs and find peak
        var peak: Float = 0.0
        for i in 0..<count {
            if !left[i].isFinite { left[i] = 0 }
            if !right[i].isFinite { right[i] = 0 }
            peak = max(peak, abs(left[i]), abs(right[i]))
        }
        if peak > 0.0001 {
            let gain: Float = min(4.0, 0.94 / peak)
            for i in 0..<count {
                left[i] *= gain
                right[i] *= gain
            }
        }

        let fadeInSamples = min(count, max(0, Int(round(fadeInSeconds * Double(sampleRate)))))
        if fadeInSamples > 1 {
            for i in 0..<fadeInSamples {
                let t = Float(i) / Float(fadeInSamples - 1)
                let w = 0.5 - 0.5 * cos(t * .pi)
                left[i] *= w
                right[i] *= w
            }
        }

        let fadeOutSamples = min(count, max(0, Int(round(fadeOutSeconds * Double(sampleRate)))))
        if fadeOutSamples > 1 {
            let start = count - fadeOutSamples
            for i in 0..<fadeOutSamples {
                let t = Float(i) / Float(fadeOutSamples - 1)
                let w = 0.5 + 0.5 * cos(t * .pi)
                left[start + i] *= w
                right[start + i] *= w
            }
        }

        for i in 0..<count {
            left[i] = max(-1.0, min(1.0, left[i]))
            right[i] = max(-1.0, min(1.0, right[i]))
        }
    }

    static func writeWAV(left: [Float], right: [Float], sampleRate: Int, to url: URL) throws {
        let count = min(left.count, right.count)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            throw NSError(domain: "AceStepMLXEngine", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate audio buffer."])
        }
        buffer.frameLength = AVAudioFrameCount(count)
        if let ch = buffer.floatChannelData {
            for i in 0..<count {
                ch[0][i] = left[i]
                ch[1][i] = right[i]
            }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    static func exportM4AWithMetadata(
        sourceWAV: URL,
        destinationM4A: URL,
        title: String,
        artist: String = "Zigvee Music Studio",
        coverArtURL: URL?
    ) async throws {
        let asset = AVURLAsset(url: sourceWAV)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "AceStepMLXEngine", code: 11, userInfo: [NSLocalizedDescriptionKey: "Unable to create Apple M4A export session."])
        }
        if FileManager.default.fileExists(atPath: destinationM4A.path) {
            try FileManager.default.removeItem(at: destinationM4A)
        }
        session.outputURL = destinationM4A
        session.outputFileType = .m4a

        var metadata: [AVMetadataItem] = []
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        metadata.append(titleItem)

        let artistItem = AVMutableMetadataItem()
        artistItem.identifier = .commonIdentifierArtist
        artistItem.value = artist as NSString
        metadata.append(artistItem)

        if let artURL = coverArtURL, let artData = try? Data(contentsOf: artURL) {
            let artItem = AVMutableMetadataItem()
            artItem.identifier = .commonIdentifierArtwork
            artItem.dataType = (artURL.pathExtension.lowercased() == "png")
                ? (kCMMetadataBaseDataType_PNG as String)
                : (kCMMetadataBaseDataType_JPEG as String)
            artItem.value = artData as NSData
            metadata.append(artItem)
        }
        session.metadata = metadata

        await session.export()
        if let err = session.error {
            throw err
        }
        guard session.status == .completed else {
            throw NSError(domain: "AceStepMLXEngine", code: 12, userInfo: [NSLocalizedDescriptionKey: "M4A export did not complete (status \(session.status.rawValue))."])
        }
    }

    static func sanitizeOutputName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = String(trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
            .replacingOccurrences(of: " ", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        if !filtered.isEmpty { return filtered }
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        return "zigvee-song-\(df.string(from: Date()))"
    }

    static func uniqueOutputURL(in dir: URL, baseName: String, ext: String) -> URL {
        var candidate = dir.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(baseName)_\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }
}
