import AVFoundation
import Foundation
import MLX
import MLXFast
import MLXNN
import MLXRandom

// MARK: - Unified Music Model Catalog (Local Metal + Cloud Gemini Lyria + External MCP)

enum MusicModelKind: String, CaseIterable, Identifiable, Codable {
    // Local Metal (100% Native Swift + mlx-swift)
    case aceStepTurbo = "acestep-v15-turbo"
    case aceStepBase = "acestep-v15-base"
    case aceStepSFT = "acestep-v15-sft"
    case stableAudioOpenSmall = "stable-audio-open-small"
    case musicGenSmall = "musicgen-small"
    case diffRhythm = "diffrhythm"

    // Cloud (Google Gemini API — Lyria)
    case googleLyria4 = "lyria-4"
    case googleLyria35 = "lyria-3.5"
    case googleLyria3Pro = "lyria-3-pro-preview"
    case googleLyria3Clip = "lyria-3-clip-preview"

    // Remote LAN / External MCP Server
    case mcpServer = "mcp-music-server"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .aceStepTurbo: return "ACE-Step v1.5 Turbo (Local Metal)"
        case .aceStepBase: return "ACE-Step v1.5 Base (Local Metal)"
        case .aceStepSFT: return "ACE-Step v1.5 SFT (Local Metal)"
        case .stableAudioOpenSmall: return "Stable Audio Open Small (Local Metal)"
        case .musicGenSmall: return "MusicGen Small (Local Metal)"
        case .diffRhythm: return "DiffRhythm DiT (Local Metal)"
        case .googleLyria4: return "Google Lyria 4 (Gemini Cloud)"
        case .googleLyria35: return "Google Lyria 3.5 (Gemini Cloud)"
        case .googleLyria3Pro: return "Google Lyria 3 Pro (Gemini Cloud)"
        case .googleLyria3Clip: return "Google Lyria 3 Clip (Gemini Cloud)"
        case .mcpServer: return "External MCP Music Server"
        }
    }

    var shortName: String {
        switch self {
        case .aceStepTurbo: return "ACE-Step Turbo"
        case .aceStepBase: return "ACE-Step Base"
        case .aceStepSFT: return "ACE-Step SFT"
        case .stableAudioOpenSmall: return "Stable Audio Small"
        case .musicGenSmall: return "MusicGen Small"
        case .diffRhythm: return "DiffRhythm"
        case .googleLyria4: return "Google Lyria 4"
        case .googleLyria35: return "Google Lyria 3.5"
        case .googleLyria3Pro: return "Google Lyria 3 Pro"
        case .googleLyria3Clip: return "Google Lyria 3 Clip"
        case .mcpServer: return "MCP Server"
        }
    }

    var subtitle: String {
        switch self {
        case .aceStepTurbo: return "Fast 8-step full songs with vocals & lyrics • 48 kHz stereo • 10–300s"
        case .aceStepBase: return "High-detail CFG full songs with vocals & lyrics • 48 kHz stereo • 10–300s"
        case .aceStepSFT: return "Studio fine-tuned CFG songs with vocals & lyrics • 48 kHz stereo • 10–300s"
        case .stableAudioOpenSmall: return "Ultra-fast loops, stems, SFX & beats • 44.1 kHz stereo • 1–11s"
        case .musicGenSmall: return "Clean instrumental melodies & backing tracks • 32 kHz • 5–30s"
        case .diffRhythm: return "Fast full-length latent diffusion stereo songs • 44.1 kHz • 10–95s"
        case .googleLyria4: return "Flagship cloud studio songs via Gemini API • up to 5 min"
        case .googleLyria35: return "Full-length cloud songs via Gemini API • up to 3 min"
        case .googleLyria3Pro: return "Pro cloud song generation via Gemini API • up to 3 min"
        case .googleLyria3Clip: return "Fast 30s cloud music clips via Gemini API"
        case .mcpServer: return "Offload music synthesis to a configured remote MCP server"
        }
    }

    var isLocal: Bool {
        switch self {
        case .aceStepTurbo, .aceStepBase, .aceStepSFT, .stableAudioOpenSmall, .musicGenSmall, .diffRhythm:
            return true
        case .googleLyria4, .googleLyria35, .googleLyria3Pro, .googleLyria3Clip, .mcpServer:
            return false
        }
    }

    var isGoogleLyria: Bool {
        switch self {
        case .googleLyria4, .googleLyria35, .googleLyria3Pro, .googleLyria3Clip:
            return true
        default:
            return false
        }
    }

    var supportsLyrics: Bool {
        switch self {
        case .stableAudioOpenSmall, .musicGenSmall:
            return false
        default:
            return true
        }
    }

    var supportsSteps: Bool {
        switch self {
        case .aceStepTurbo, .aceStepBase, .aceStepSFT, .stableAudioOpenSmall, .diffRhythm:
            return true
        default:
            return false
        }
    }

    var supportsCFG: Bool {
        switch self {
        case .aceStepBase, .aceStepSFT, .musicGenSmall, .diffRhythm:
            return true
        default:
            return false
        }
    }

    var minDurationSeconds: Double {
        switch self {
        case .stableAudioOpenSmall: return 1
        case .musicGenSmall: return 5
        case .googleLyria4, .googleLyria35, .googleLyria3Pro: return 15
        default: return 10
        }
    }

    var maxDurationSeconds: Double {
        switch self {
        case .stableAudioOpenSmall: return 11
        case .musicGenSmall: return 30
        case .diffRhythm: return 95
        case .googleLyria3Clip: return 30
        case .googleLyria35, .googleLyria3Pro: return 180
        case .aceStepTurbo, .aceStepBase, .aceStepSFT, .googleLyria4, .mcpServer: return 300
        }
    }

    var defaultDurationSeconds: Double {
        switch self {
        case .stableAudioOpenSmall: return 10
        case .musicGenSmall: return 15
        case .googleLyria3Clip: return 30
        default: return 30
        }
    }

    var defaultSteps: Int {
        switch self {
        case .aceStepTurbo, .stableAudioOpenSmall: return 8
        case .aceStepBase, .aceStepSFT: return 28
        case .diffRhythm: return 24
        default: return 8
        }
    }

    var defaultGuidanceScale: Float {
        switch self {
        case .aceStepTurbo, .stableAudioOpenSmall: return 1.0
        case .aceStepBase, .aceStepSFT: return 7.0
        case .musicGenSmall: return 3.0
        case .diffRhythm: return 4.0
        default: return 1.0
        }
    }

    var durationPresets: [Double] {
        switch self {
        case .stableAudioOpenSmall: return [3, 5, 8, 11]
        case .musicGenSmall: return [5, 10, 15, 20, 30]
        case .googleLyria3Clip: return [10, 15, 20, 30]
        case .diffRhythm: return [15, 30, 60, 95]
        case .googleLyria35, .googleLyria3Pro: return [15, 30, 60, 120, 180]
        default: return [10, 30, 60, 120, 180, 300]
        }
    }

    static var localModels: [MusicModelKind] {
        [.aceStepTurbo, .aceStepBase, .aceStepSFT, .stableAudioOpenSmall, .musicGenSmall, .diffRhythm]
    }

    static var cloudModels: [MusicModelKind] {
        [.googleLyria4, .googleLyria35, .googleLyria3Pro, .googleLyria3Clip, .mcpServer]
    }
}

// MARK: - Shared Pure-Swift T5 Unigram Tokenizer & T5-Base Encoder (Stable Audio + MusicGen)

final class T5UnigramTokenizer: @unchecked Sendable {
    private let vocab: [String: (id: Int32, score: Double)]
    private let maxPieceLen: Int
    private let unkID: Int32 = 2
    private let eosID: Int32 = 1

    init(tokenizerJSONURL: URL) throws {
        let data = try Data(contentsOf: tokenizerJSONURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let rawVocab = model["vocab"] as? [[Any]] else {
            throw NSError(domain: "T5UnigramTokenizer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid T5 tokenizer.json at \(tokenizerJSONURL.path)"])
        }
        var map: [String: (Int32, Double)] = [:]
        map.reserveCapacity(rawVocab.count)
        var maxLen = 1
        for (idx, entry) in rawVocab.enumerated() where entry.count >= 2 {
            guard let piece = entry[0] as? String else { continue }
            let score = (entry[1] as? NSNumber)?.doubleValue ?? -10.0
            map[piece] = (Int32(idx), score)
            if piece.count > maxLen { maxLen = piece.count }
        }
        self.vocab = map
        self.maxPieceLen = min(maxLen, 32)
    }

    func encode(_ text: String, maxLength: Int = 64) -> [Int32] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [eosID] }

        // SentencePiece metaspace normalization: collapse whitespace -> single space, replace spaces with ▁
        let normalized = "▁" + trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: "▁")

        let chars = Array(normalized)
        let n = chars.count
        var bestScore = [Double](repeating: -1e18, count: n + 1)
        var bestPrev = [Int](repeating: 0, count: n + 1)
        var bestToken = [Int32](repeating: unkID, count: n + 1)
        bestScore[0] = 0.0

        for i in 0..<n {
            guard bestScore[i] > -1e17 else { continue }
            let endLimit = min(n, i + maxPieceLen)
            var matched = false
            var piece = ""
            for j in i..<endLimit {
                piece.append(chars[j])
                if let entry = vocab[piece] {
                    matched = true
                    let cand = bestScore[i] + entry.score
                    if cand > bestScore[j + 1] {
                        bestScore[j + 1] = cand
                        bestPrev[j + 1] = i
                        bestToken[j + 1] = entry.id
                    }
                }
            }
            if !matched {
                let cand = bestScore[i] - 50.0
                if cand > bestScore[i + 1] {
                    bestScore[i + 1] = cand
                    bestPrev[i + 1] = i
                    bestToken[i + 1] = unkID
                }
            }
        }

        var ids: [Int32] = []
        var pos = n
        while pos > 0 {
            ids.append(bestToken[pos])
            pos = bestPrev[pos]
        }
        ids.reverse()
        if ids.count >= maxLength {
            ids = Array(ids.prefix(maxLength - 1))
        }
        ids.append(eosID)
        return ids
    }
}

private final class T5LayerNorm: Module {
    let eps: Float
    @ParameterInfo(key: "weight") var weight: MLXArray

    init(dimensions: Int, eps: Float = 1e-6) {
        self.eps = eps
        self._weight.wrappedValue = MLXArray.ones([dimensions])
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let x32 = x.asType(.float32)
        let variance = (x32 * x32).mean(axis: -1, keepDims: true)
        let normed = x32 * rsqrt(variance + eps)
        return (normed * weight.asType(.float32)).asType(x.dtype)
    }
}

private final class T5SelfAttention: Module {
    let numHeads: Int
    let headDim: Int
    let hasRelativeBias: Bool

    @ModuleInfo(key: "q") var q: Linear
    @ModuleInfo(key: "k") var k: Linear
    @ModuleInfo(key: "v") var v: Linear
    @ModuleInfo(key: "o") var o: Linear
    @ModuleInfo(key: "relative_attention_bias") var relativeAttentionBias: Embedding?

    init(hiddenSize: Int = 768, numHeads: Int = 12, headDim: Int = 64, hasRelativeBias: Bool) {
        self.numHeads = numHeads
        self.headDim = headDim
        self.hasRelativeBias = hasRelativeBias
        self._q.wrappedValue = Linear(hiddenSize, numHeads * headDim, bias: false)
        self._k.wrappedValue = Linear(hiddenSize, numHeads * headDim, bias: false)
        self._v.wrappedValue = Linear(hiddenSize, numHeads * headDim, bias: false)
        self._o.wrappedValue = Linear(numHeads * headDim, hiddenSize, bias: false)
        if hasRelativeBias {
            self._relativeAttentionBias.wrappedValue = Embedding(embeddingCount: 32, dimensions: numHeads)
        } else {
            self._relativeAttentionBias.wrappedValue = nil
        }
    }

    static func computeRelativePositionBuckets(seqLen: Int, numBuckets: Int = 32, maxDistance: Int = 128) -> MLXArray {
        let halfBuckets = numBuckets / 2
        let maxExact = halfBuckets / 2
        var buckets = [Int32](repeating: 0, count: seqLen * seqLen)
        for qi in 0..<seqLen {
            for ki in 0..<seqLen {
                let rel = ki - qi
                var bucket = 0
                var n = rel
                if n > 0 {
                    bucket += halfBuckets
                } else {
                    n = -n
                }
                if n < maxExact {
                    bucket += n
                } else {
                    let logRatio = log(Double(n) / Double(maxExact)) / log(Double(maxDistance) / Double(maxExact))
                    let val = maxExact + Int(logRatio * Double(halfBuckets - maxExact))
                    bucket += min(val, halfBuckets - 1)
                }
                buckets[qi * seqLen + ki] = Int32(bucket)
            }
        }
        return MLXArray(buckets, [seqLen, seqLen])
    }

    func callAsFunction(_ x: MLXArray, positionBias: MLXArray?) -> (MLXArray, MLXArray) {
        let B = x.dim(0)
        let L = x.dim(1)
        let qs = q(x).reshaped([B, L, numHeads, headDim]).transposed(0, 2, 1, 3)
        let ks = k(x).reshaped([B, L, numHeads, headDim]).transposed(0, 2, 1, 3)
        let vs = v(x).reshaped([B, L, numHeads, headDim]).transposed(0, 2, 1, 3)

        let bias: MLXArray
        if let existing = positionBias {
            bias = existing
        } else if let relEmb = relativeAttentionBias {
            let bucketIdx = Self.computeRelativePositionBuckets(seqLen: L)
            // [L, L, numHeads] -> [1, numHeads, L, L]
            bias = relEmb(bucketIdx).transposed(2, 0, 1).expandedDimensions(axis: 0).asType(x.dtype)
        } else {
            bias = MLXArray.zeros([1, numHeads, L, L], dtype: x.dtype)
        }

        // T5 does NOT divide scores by sqrt(headDim)!
        let scores = matmul(qs, ks.swappedAxes(-1, -2)) + bias
        let probs = softmax(scores.asType(.float32), axis: -1).asType(x.dtype)
        let out = matmul(probs, vs).transposed(0, 2, 1, 3).reshaped([B, L, numHeads * headDim])
        return (o(out), bias)
    }
}

private final class T5DenseReluDense: Module {
    @ModuleInfo(key: "wi") var wi: Linear
    @ModuleInfo(key: "wo") var wo: Linear

    init(hiddenSize: Int = 768, dFF: Int = 3072) {
        self._wi.wrappedValue = Linear(hiddenSize, dFF, bias: false)
        self._wo.wrappedValue = Linear(dFF, hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        wo(relu(wi(x)))
    }
}

private final class T5AttentionLayer: Module {
    @ModuleInfo(key: "SelfAttention") var selfAttention: T5SelfAttention
    @ModuleInfo(key: "layer_norm") var layerNorm: T5LayerNorm

    init(hiddenSize: Int = 768, numHeads: Int = 12, headDim: Int = 64, hasRelativeBias: Bool) {
        self._selfAttention.wrappedValue = T5SelfAttention(
            hiddenSize: hiddenSize, numHeads: numHeads, headDim: headDim, hasRelativeBias: hasRelativeBias
        )
        self._layerNorm.wrappedValue = T5LayerNorm(dimensions: hiddenSize)
    }

    func callAsFunction(_ x: MLXArray, positionBias: MLXArray?) -> (MLXArray, MLXArray) {
        let (attnOut, bias) = selfAttention(layerNorm(x), positionBias: positionBias)
        return (x + attnOut, bias)
    }
}

private final class T5FFLayer: Module {
    @ModuleInfo(key: "DenseReluDense") var denseReluDense: T5DenseReluDense
    @ModuleInfo(key: "layer_norm") var layerNorm: T5LayerNorm

    init(hiddenSize: Int = 768, dFF: Int = 3072) {
        self._denseReluDense.wrappedValue = T5DenseReluDense(hiddenSize: hiddenSize, dFF: dFF)
        self._layerNorm.wrappedValue = T5LayerNorm(dimensions: hiddenSize)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        x + denseReluDense(layerNorm(x))
    }
}

private final class T5Block: Module {
    @ModuleInfo(key: "layer0") var layer0: T5AttentionLayer
    @ModuleInfo(key: "layer1") var layer1: T5FFLayer

    init(hiddenSize: Int = 768, dFF: Int = 3072, numHeads: Int = 12, headDim: Int = 64, hasRelativeBias: Bool) {
        self._layer0.wrappedValue = T5AttentionLayer(
            hiddenSize: hiddenSize, numHeads: numHeads, headDim: headDim, hasRelativeBias: hasRelativeBias
        )
        self._layer1.wrappedValue = T5FFLayer(hiddenSize: hiddenSize, dFF: dFF)
    }

    func callAsFunction(_ x: MLXArray, positionBias: MLXArray?) -> (MLXArray, MLXArray) {
        let (h, bias) = layer0(x, positionBias: positionBias)
        return (layer1(h), bias)
    }
}

private final class T5EncoderModel: Module {
    @ModuleInfo(key: "shared") var shared: Embedding
    @ModuleInfo(key: "block") var block: [T5Block]
    @ModuleInfo(key: "final_layer_norm") var finalLayerNorm: T5LayerNorm

    init(vocabSize: Int = 32_128, hiddenSize: Int = 768, dFF: Int = 3072, numLayers: Int = 12, numHeads: Int = 12, headDim: Int = 64) {
        self._shared.wrappedValue = Embedding(embeddingCount: vocabSize, dimensions: hiddenSize)
        self._block.wrappedValue = (0..<numLayers).map { idx in
            T5Block(hiddenSize: hiddenSize, dFF: dFF, numHeads: numHeads, headDim: headDim, hasRelativeBias: idx == 0)
        }
        self._finalLayerNorm.wrappedValue = T5LayerNorm(dimensions: hiddenSize)
    }

    func callAsFunction(_ inputIDs: MLXArray) -> MLXArray {
        var h = shared(inputIDs)
        var bias: MLXArray? = nil
        for blk in block {
            (h, bias) = blk(h, positionBias: bias)
        }
        return finalLayerNorm(h)
    }

    /// Maps either `t5-base` root keys (`shared.weight`, `encoder.block.0.layer.0.*`) or
    /// `musicgen-small` prefixed keys (`text_encoder.shared.weight`, `text_encoder.encoder.block.0.layer.0.*`).
    static func remapWeights(_ raw: [String: MLXArray], prefix: String = "") -> [String: MLXArray] {
        var out: [String: MLXArray] = [:]
        for (k, v) in raw {
            if !prefix.isEmpty && !k.hasPrefix(prefix) { continue }
            var key = prefix.isEmpty ? k : String(k.dropFirst(prefix.count))
            if key.hasPrefix("decoder.") || key == "lm_head.weight" || key == "encoder.embed_tokens.weight" {
                continue
            }
            if key.hasPrefix("encoder.") {
                key = String(key.dropFirst("encoder.".count))
            }
            key = key.replacingOccurrences(of: ".layer.0.", with: ".layer0.")
            key = key.replacingOccurrences(of: ".layer.1.", with: ".layer1.")
            out[key] = v.asType(.float32)
        }
        return out
    }
}

// MARK: - Engine 2: Stable Audio Open Small (100% Native Swift + Metal)

private final class StableAudioSelfAttn: Module {
    let numHeads: Int = 8
    let headDim: Int = 128
    let rotaryDim: Int = 64
    let scale: Float = 1.0 / sqrt(128.0)

    @ModuleInfo(key: "to_qkv") var toQKV: Linear
    @ModuleInfo(key: "to_out") var toOut: Linear
    @ModuleInfo(key: "q_norm") var qNorm: LayerNorm
    @ModuleInfo(key: "k_norm") var kNorm: LayerNorm

    override init() {
        self._toQKV.wrappedValue = Linear(1024, 3072, bias: false)
        self._toOut.wrappedValue = Linear(1024, 1024, bias: false)
        self._qNorm.wrappedValue = LayerNorm(dimensions: 128)
        self._kNorm.wrappedValue = LayerNorm(dimensions: 128)
    }

    func applyPartialRoPE(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let xRot = x[.ellipsis, 0..<rotaryDim]
        let xPass = x[.ellipsis, rotaryDim..<headDim]
        let half = rotaryDim / 2
        let x1 = xRot[.ellipsis, 0..<half]
        let x2 = xRot[.ellipsis, half..<rotaryDim]
        let rotated = (xRot * cos) + (concatenated([-x2, x1], axis: -1) * sin)
        return concatenated([rotated, xPass], axis: -1)
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let B = x.dim(0)
        let L = x.dim(1)
        let qkv = toQKV(x)
        let parts = split(qkv, parts: 3, axis: -1)
        var q = qNorm(parts[0].reshaped([B, L, numHeads, headDim])).transposed(0, 2, 1, 3)
        var k = kNorm(parts[1].reshaped([B, L, numHeads, headDim])).transposed(0, 2, 1, 3)
        let v = parts[2].reshaped([B, L, numHeads, headDim]).transposed(0, 2, 1, 3)
        q = applyPartialRoPE(q, cos: cos, sin: sin)
        k = applyPartialRoPE(k, cos: cos, sin: sin)
        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: .none)
        return toOut(out.transposed(0, 2, 1, 3).reshaped([B, L, 1024]))
    }
}

private final class StableAudioCrossAttn: Module {
    let numHeads: Int = 8
    let headDim: Int = 128
    let scale: Float = 1.0 / sqrt(128.0)

    @ModuleInfo(key: "to_q") var toQ: Linear
    @ModuleInfo(key: "to_kv") var toKV: Linear
    @ModuleInfo(key: "to_out") var toOut: Linear
    @ModuleInfo(key: "q_norm") var qNorm: LayerNorm
    @ModuleInfo(key: "k_norm") var kNorm: LayerNorm

    override init() {
        self._toQ.wrappedValue = Linear(1024, 1024, bias: false)
        self._toKV.wrappedValue = Linear(1024, 2048, bias: false)
        self._toOut.wrappedValue = Linear(1024, 1024, bias: false)
        self._qNorm.wrappedValue = LayerNorm(dimensions: 128)
        self._kNorm.wrappedValue = LayerNorm(dimensions: 128)
    }

    func callAsFunction(_ x: MLXArray, context: MLXArray) -> MLXArray {
        let B = x.dim(0)
        let L = x.dim(1)
        let C = context.dim(1)
        let q = qNorm(toQ(x).reshaped([B, L, numHeads, headDim])).transposed(0, 2, 1, 3)
        let kv = split(toKV(context), parts: 2, axis: -1)
        let k = kNorm(kv[0].reshaped([B, C, numHeads, headDim])).transposed(0, 2, 1, 3)
        let v = kv[1].reshaped([B, C, numHeads, headDim]).transposed(0, 2, 1, 3)
        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: .none)
        return toOut(out.transposed(0, 2, 1, 3).reshaped([B, L, 1024]))
    }
}

private final class StableAudioFeedForward: Module {
    @ModuleInfo(key: "proj") var proj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear

    override init() {
        self._proj.wrappedValue = Linear(1024, 8192, bias: true)
        self._outProj.wrappedValue = Linear(4096, 1024, bias: true)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let parts = split(proj(x), parts: 2, axis: -1)
        return outProj(parts[0] * silu(parts[1]))
    }
}

private final class StableAudioDiTLayer: Module {
    @ModuleInfo(key: "pre_norm") var preNorm: LayerNorm
    @ModuleInfo(key: "self_attn") var selfAttn: StableAudioSelfAttn
    @ModuleInfo(key: "cross_attend_norm") var crossAttendNorm: LayerNorm
    @ModuleInfo(key: "cross_attn") var crossAttn: StableAudioCrossAttn
    @ModuleInfo(key: "ff_norm") var ffNorm: LayerNorm
    @ModuleInfo(key: "ff") var ff: StableAudioFeedForward

    override init() {
        self._preNorm.wrappedValue = LayerNorm(dimensions: 1024)
        self._selfAttn.wrappedValue = StableAudioSelfAttn()
        self._crossAttendNorm.wrappedValue = LayerNorm(dimensions: 1024)
        self._crossAttn.wrappedValue = StableAudioCrossAttn()
        self._ffNorm.wrappedValue = LayerNorm(dimensions: 1024)
        self._ff.wrappedValue = StableAudioFeedForward()
    }

    func callAsFunction(_ x: MLXArray, context: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        var h = x + selfAttn(preNorm(x), cos: cos, sin: sin)
        h = h + crossAttn(crossAttendNorm(h), context: context)
        h = h + ff(ffNorm(h))
        return h
    }
}

private final class StableAudioDiTModel: Module {
    @ModuleInfo(key: "preprocess_conv") var preprocessConv: Conv1d
    @ModuleInfo(key: "postprocess_conv") var postprocessConv: Conv1d
    @ParameterInfo(key: "timestep_features_weight") var timestepFeaturesWeight: MLXArray
    @ModuleInfo(key: "to_timestep_embed_0") var toTimestepEmbed0: Linear
    @ModuleInfo(key: "to_timestep_embed_2") var toTimestepEmbed2: Linear
    @ModuleInfo(key: "to_cond_embed_0") var toCondEmbed0: Linear
    @ModuleInfo(key: "to_cond_embed_2") var toCondEmbed2: Linear
    @ModuleInfo(key: "to_global_embed_0") var toGlobalEmbed0: Linear
    @ModuleInfo(key: "to_global_embed_2") var toGlobalEmbed2: Linear
    @ModuleInfo(key: "project_in") var projectIn: Linear
    @ModuleInfo(key: "project_out") var projectOut: Linear
    @ParameterInfo(key: "rotary_inv_freq") var rotaryInvFreq: MLXArray
    @ModuleInfo(key: "layers") var layers: [StableAudioDiTLayer]

    override init() {
        self._preprocessConv.wrappedValue = Conv1d(inputChannels: 64, outputChannels: 64, kernelSize: 1, bias: false)
        self._postprocessConv.wrappedValue = Conv1d(inputChannels: 64, outputChannels: 64, kernelSize: 1, bias: false)
        self._timestepFeaturesWeight.wrappedValue = MLXArray.zeros([128, 1])
        self._toTimestepEmbed0.wrappedValue = Linear(256, 1024, bias: true)
        self._toTimestepEmbed2.wrappedValue = Linear(1024, 1024, bias: true)
        self._toCondEmbed0.wrappedValue = Linear(768, 1024, bias: false)
        self._toCondEmbed2.wrappedValue = Linear(1024, 1024, bias: false)
        self._toGlobalEmbed0.wrappedValue = Linear(768, 1024, bias: false)
        self._toGlobalEmbed2.wrappedValue = Linear(1024, 1024, bias: false)
        self._projectIn.wrappedValue = Linear(64, 1024, bias: false)
        self._projectOut.wrappedValue = Linear(1024, 64, bias: false)
        self._rotaryInvFreq.wrappedValue = MLXArray.ones([32])
        self._layers.wrappedValue = (0..<16).map { _ in StableAudioDiTLayer() }
    }

    func projectCrossContext(_ cond: MLXArray) -> MLXArray {
        toCondEmbed2(silu(toCondEmbed0(cond)))
    }

    func projectGlobal(_ globalCond: MLXArray) -> MLXArray {
        toGlobalEmbed2(silu(toGlobalEmbed0(globalCond)))
    }

    func makePartialRoPE(seqLen: Int, dtype: DType) -> (cos: MLXArray, sin: MLXArray) {
        let positions = MLXArray(0..<seqLen).asType(.float32)
        let freqs = positions.expandedDimensions(axis: 1) * rotaryInvFreq.asType(.float32).expandedDimensions(axis: 0) // [L, 32]
        let emb = concatenated([freqs, freqs], axis: -1) // [L, 64]
        return (
            cos(emb).asType(dtype).reshaped([1, 1, seqLen, 64]),
            sin(emb).asType(dtype).reshaped([1, 1, seqLen, 64])
        )
    }

    func callAsFunction(
        _ x: MLXArray,
        timestep: Float,
        projectedContext: MLXArray,
        projectedGlobal: MLXArray,
        cos: MLXArray,
        sin: MLXArray
    ) -> MLXArray {
        // Fourier timestep features: f = 2 * pi * t * w^T -> [cos(f), sin(f)]
        let tArr = MLXArray([timestep]).reshaped([1, 1]).asType(.float32)
        let f = (Float(2.0 * Double.pi) * tArr) * timestepFeaturesWeight.asType(.float32).transposed(1, 0) // [1, 128]
        let tFeat = concatenated([MLX.cos(f), MLX.sin(f)], axis: -1).asType(x.dtype) // [1, 256]
        let tEmbed = toTimestepEmbed2(silu(toTimestepEmbed0(tFeat)))         // [1, 1024]
        let globalToken = (tEmbed + projectedGlobal).reshaped([1, 1, 1024])

        var h = x + preprocessConv(x)
        h = projectIn(h)
        h = concatenated([globalToken, h], axis: 1) // [1, L + 1, 1024]

        for layer in layers {
            h = layer(h, context: projectedContext, cos: cos, sin: sin)
        }

        h = h[0..., 1..<h.dim(1), 0...]
        h = projectOut(h)
        return h + postprocessConv(h)
    }

    static func remapWeights(_ raw: [String: MLXArray], dtype: DType = .bfloat16) -> [String: MLXArray] {
        var out: [String: MLXArray] = [:]
        for (k, v) in raw {
            let arr = v.asType(dtype)
            if k == "preprocess_conv.weight" || k == "postprocess_conv.weight" {
                out[k] = arr.swappedAxes(1, 2) // [out, in, 1] -> [out, 1, in]
            } else if k == "timestep_features.weight" {
                out["timestep_features_weight"] = v.asType(.float32)
            } else if k == "transformer.rotary_pos_emb.inv_freq" {
                out["rotary_inv_freq"] = v.asType(.float32)
            } else if k.hasPrefix("to_timestep_embed.0.") {
                out[k.replacingOccurrences(of: "to_timestep_embed.0.", with: "to_timestep_embed_0.")] = arr
            } else if k.hasPrefix("to_timestep_embed.2.") {
                out[k.replacingOccurrences(of: "to_timestep_embed.2.", with: "to_timestep_embed_2.")] = arr
            } else if k.hasPrefix("to_cond_embed.0.") {
                out[k.replacingOccurrences(of: "to_cond_embed.0.", with: "to_cond_embed_0.")] = arr
            } else if k.hasPrefix("to_cond_embed.2.") {
                out[k.replacingOccurrences(of: "to_cond_embed.2.", with: "to_cond_embed_2.")] = arr
            } else if k.hasPrefix("to_global_embed.0.") {
                out[k.replacingOccurrences(of: "to_global_embed.0.", with: "to_global_embed_0.")] = arr
            } else if k.hasPrefix("to_global_embed.2.") {
                out[k.replacingOccurrences(of: "to_global_embed.2.", with: "to_global_embed_2.")] = arr
            } else if k.hasPrefix("transformer.project_in.") {
                out[k.replacingOccurrences(of: "transformer.project_in.", with: "project_in.")] = arr
            } else if k.hasPrefix("transformer.project_out.") {
                out[k.replacingOccurrences(of: "transformer.project_out.", with: "project_out.")] = arr
            } else if k.hasPrefix("transformer.layers.") {
                var nk = String(k.dropFirst("transformer.".count))
                nk = nk.replacingOccurrences(of: ".ff.ff.0.proj.", with: ".ff.proj.")
                nk = nk.replacingOccurrences(of: ".ff.ff.2.", with: ".ff.out_proj.")
                out[nk] = arr
            }
        }
        return out
    }
}

enum StableAudioMLXEngine {
    static func defaultModelsDirectory() -> URL {
        StorageLocations.directory(for: .llmModels).appendingPathComponent("stable-audio-open-small")
    }

    static func modelsStatus(in root: URL) -> (ready: Bool, missing: [String]) {
        let fm = FileManager.default
        let required = [
            "text_encoder/model.safetensors",
            "text_encoder/tokenizer.json",
            "conditioner/diffusion_pytorch_model.safetensors",
            "transformer/diffusion_pytorch_model.safetensors",
            "vae/diffusion_pytorch_model.safetensors"
        ]
        let missing = required.filter { !fm.fileExists(atPath: root.appendingPathComponent($0).path) }
        return (missing.isEmpty, missing)
    }

    static func generateAudio(
        request: AceStepMusicRequest,
        onProgress: @escaping @Sendable (AceStepMusicProgress) -> Void
    ) async throws -> AceStepMusicResult {
        try await Task.detached(priority: .userInitiated) {
            let startTime = Date()
            let root = request.modelsRootDirectory
            let status = modelsStatus(in: root)
            guard status.ready else {
                throw NSError(domain: "StableAudioMLXEngine", code: 404, userInfo: [
                    NSLocalizedDescriptionKey: "Missing Stable Audio Open Small files in \(root.path): \(status.missing.joined(separator: ", "))"
                ])
            }

            let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
            Memory.cacheLimit = physicalGB <= 12.0 ? (512 * 1024 * 1024) : (2 * 1024 * 1024 * 1024)

            let durationSec = max(1.0, min(11.0, request.durationSeconds))
            let prompt = request.caption.trimmingCharacters(in: .whitespacesAndNewlines)

            // Stage 1: T5-Base Text Encoder
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 1/3: Encoding Prompt", fraction: 0.08, detail: "Running T5-base text encoder…"))
            let textHidden: MLXArray
            do {
                let tok = try T5UnigramTokenizer(tokenizerJSONURL: root.appendingPathComponent("text_encoder/tokenizer.json"))
                let ids = tok.encode(prompt, maxLength: 64)
                let rawT5 = try loadArrays(url: root.appendingPathComponent("text_encoder/model.safetensors"))
                let t5 = T5EncoderModel()
                try t5.update(parameters: ModuleParameters.unflattened(T5EncoderModel.remapWeights(rawT5)), verify: [.noUnusedKeys, .shapeMismatch])
                eval(t5.parameters())
                textHidden = t5(MLXArray(ids).reshaped([1, ids.count])).asType(.bfloat16)
                eval(textHidden)
            }
            Memory.clearCache()

            // Stage 2: Seconds Conditioner + 16-Layer StableAudioDiT (Ping-Pong Rectified Flow)
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 2/3: Synthesizing Audio", fraction: 0.25, detail: "Loading Stable Audio Open Small DiT…"))

            let secondsEmbed: MLXArray
            do {
                let condWeights = try loadArrays(url: root.appendingPathComponent("conditioner/diffusion_pytorch_model.safetensors"))
                let wFourier = condWeights["conditioners.seconds_total.embedder.embedding.0.weights"]!.asType(.float32) // [128]
                let wLin = condWeights["conditioners.seconds_total.embedder.embedding.1.weight"]!.asType(.float32)      // [768, 257]
                let bLin = condWeights["conditioners.seconds_total.embedder.embedding.1.bias"]!.asType(.float32)        // [768]
                let normSec = Float((durationSec - 0.0) / 256.0)
                let f = Float(2.0 * Double.pi) * normSec * wFourier // [128]
                let feat = concatenated([cos(f), sin(f), MLXArray([normSec])], axis: 0).reshaped([1, 257])
                secondsEmbed = (matmul(feat, wLin.transposed(1, 0)) + bLin).asType(.bfloat16) // [1, 768]
                eval(secondsEmbed)
            }

            let crossCond = concatenated([textHidden, secondsEmbed.reshaped([1, 1, 768])], axis: 1) // [1, L+1, 768]
            let seedUsed = request.seed ?? UInt64.random(in: 1...UInt64(Int32.max))
            MLXRandom.seed(seedUsed)

            // 44100 / 2048 = 21.533203125 Hz; Stable Audio Open Small native sequence is 256 frames (~11.88s)
            let latentFrames = max(24, min(256, Int(ceil(durationSec * 44100.0 / 2048.0))))
            let latents: MLXArray
            do {
                let rawDiT = try loadArrays(url: root.appendingPathComponent("transformer/diffusion_pytorch_model.safetensors"))
                let dit = StableAudioDiTModel()
                try dit.update(parameters: ModuleParameters.unflattened(StableAudioDiTModel.remapWeights(rawDiT, dtype: .bfloat16)), verify: [.noUnusedKeys, .shapeMismatch])
                if physicalGB <= 12.0 {
                    quantize(model: dit, groupSize: 64, bits: 4)
                }
                eval(dit.parameters())

                let projContext = dit.projectCrossContext(crossCond)
                let projGlobal = dit.projectGlobal(secondsEmbed)
                let (ropeCos, ropeSin) = dit.makePartialRoPE(seqLen: latentFrames + 1, dtype: .bfloat16)
                eval(projContext, projGlobal, ropeCos, ropeSin)

                let steps = max(4, min(50, request.inferenceSteps))
                var x = MLXRandom.normal([1, latentFrames, 64]).asType(.bfloat16)
                eval(x)

                // Ping-pong rectified flow sampler (matches stable-audio-open-small ARC distillation)
                for i in 0..<steps {
                    try Task.checkCancellation()
                    let t = Float(1.0 - Double(i) / Double(steps))
                    let tNext = Float(1.0 - Double(i + 1) / Double(steps))
                    onProgress(AceStepMusicProgress(
                        stage: "Stage 2/3: Synthesizing Audio",
                        fraction: 0.30 + 0.50 * Double(i) / Double(steps),
                        detail: "Ping-pong step \(i + 1) of \(steps)…"
                    ))
                    let v = dit(x, timestep: t, projectedContext: projContext, projectedGlobal: projGlobal, cos: ropeCos, sin: ropeSin)
                    let x0Pred = x - MLXArray(t).asType(.bfloat16) * v
                    if i == steps - 1 {
                        x = x0Pred
                    } else {
                        let eps = MLXRandom.normal(x.shape).asType(.bfloat16)
                        x = MLXArray(1.0 - tNext).asType(.bfloat16) * x0Pred + MLXArray(tNext).asType(.bfloat16) * eps
                    }
                    eval(x)
                }
                latents = x.asType(.float32)
                eval(latents)
            }
            Memory.clearCache()

            // Stage 3: AutoencoderOobleck VAE (44.1 kHz stereo, strides [2, 4, 4, 8, 8])
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 3/3: Decoding 44.1 kHz Stereo", fraction: 0.85, detail: "Running Oobleck audio decoder…"))
            var left: [Float] = []
            var right: [Float] = []
            do {
                let rawVAE = try loadArrays(url: root.appendingPathComponent("vae/diffusion_pytorch_model.safetensors"))
                let vae = OobleckAudioDecoderModel(
                    channels: 128, inputChannels: 64, audioChannels: 2,
                    downsamplingRatios: [2, 4, 4, 8, 8], channelMultiples: [1, 2, 4, 8, 16]
                )
                try vae.update(parameters: ModuleParameters.unflattened(AceStepMLXEngine.convertOobleckDecoderWeights(rawVAE)), verify: [.noUnusedKeys, .shapeMismatch])
                eval(vae.parameters())
                let decoded = vae(latents).asType(.float32)
                eval(decoded)
                AceStepMLXEngine.appendStereo(from: decoded, left: &left, right: &right)
            }
            Memory.clearCache()

            let sampleRate = 44_100
            let targetSamples = min(left.count, Int(round(durationSec * Double(sampleRate))))
            if targetSamples > 0 && targetSamples < left.count {
                left = Array(left.prefix(targetSamples))
                right = Array(right.prefix(targetSamples))
            }
            AceStepMLXEngine.applyFadesAndNormalize(
                left: &left, right: &right, sampleRate: sampleRate,
                fadeInSeconds: request.fadeInSeconds, fadeOutSeconds: request.fadeOutSeconds
            )

            try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
            let baseName = AceStepMLXEngine.sanitizeOutputName(request.outputName)
            let finalURL = AceStepMLXEngine.uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: request.audioFormat.rawValue)

            if request.audioFormat == .wav {
                try AceStepMLXEngine.writeWAV(left: left, right: right, sampleRate: sampleRate, to: finalURL)
            } else {
                let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-sa-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: tmpWav) }
                try AceStepMLXEngine.writeWAV(left: left, right: right, sampleRate: sampleRate, to: tmpWav)
                try await AceStepMLXEngine.exportM4AWithMetadata(
                    sourceWAV: tmpWav, destinationM4A: finalURL,
                    title: baseName, artist: "Zigvee Music Studio", coverArtURL: request.coverArtURL
                )
            }

            onProgress(AceStepMusicProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
            return AceStepMusicResult(
                outputURL: finalURL,
                durationSeconds: Double(left.count) / Double(sampleRate),
                sampleRate: sampleRate,
                seedUsed: seedUsed,
                elapsedSeconds: Date().timeIntervalSince(startTime),
                effectiveCaption: prompt
            )
        }.value
    }
}

// MARK: - Engine 3: MusicGen Small (100% Native Swift + Metal: T5 + 24-Layer Decoder + EnCodec 32 kHz)

private final class MusicGenKVCache {
    var selfK: [Int: MLXArray] = [:]
    var selfV: [Int: MLXArray] = [:]
    var crossK: [Int: MLXArray] = [:]
    var crossV: [Int: MLXArray] = [:]
}

private final class MusicGenAttention: Module {
    let numHeads: Int = 16
    let headDim: Int = 64
    let scale: Float = 1.0 / sqrt(64.0)
    let layerIdx: Int
    let isCross: Bool

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(layerIdx: Int, isCross: Bool) {
        self.layerIdx = layerIdx
        self.isCross = isCross
        self._qProj.wrappedValue = Linear(1024, 1024, bias: false)
        self._kProj.wrappedValue = Linear(1024, 1024, bias: false)
        self._vProj.wrappedValue = Linear(1024, 1024, bias: false)
        self._outProj.wrappedValue = Linear(1024, 1024, bias: false)
    }

    func callAsFunction(_ x: MLXArray, encoderHidden: MLXArray?, cache: MusicGenKVCache) -> MLXArray {
        let B = x.dim(0)
        let L = x.dim(1)
        let q = qProj(x).reshaped([B, L, numHeads, headDim]).transposed(0, 2, 1, 3)

        let k: MLXArray
        let v: MLXArray
        if isCross, let enc = encoderHidden {
            if let ck = cache.crossK[layerIdx], let cv = cache.crossV[layerIdx] {
                k = ck; v = cv
            } else {
                let C = enc.dim(1)
                let ck = kProj(enc).reshaped([B, C, numHeads, headDim]).transposed(0, 2, 1, 3)
                let cv = vProj(enc).reshaped([B, C, numHeads, headDim]).transposed(0, 2, 1, 3)
                cache.crossK[layerIdx] = ck
                cache.crossV[layerIdx] = cv
                k = ck; v = cv
            }
        } else {
            let nk = kProj(x).reshaped([B, L, numHeads, headDim]).transposed(0, 2, 1, 3)
            let nv = vProj(x).reshaped([B, L, numHeads, headDim]).transposed(0, 2, 1, 3)
            if let prevK = cache.selfK[layerIdx], let prevV = cache.selfV[layerIdx] {
                k = concatenated([prevK, nk], axis: 2)
                v = concatenated([prevV, nv], axis: 2)
            } else {
                k = nk; v = nv
            }
            cache.selfK[layerIdx] = k
            cache.selfV[layerIdx] = v
        }

        let mask: MLXFast.ScaledDotProductAttentionMaskMode = (!isCross && L > 1) ? .causal : .none
        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: mask)
        return outProj(out.transposed(0, 2, 1, 3).reshaped([B, L, 1024]))
    }
}

private final class MusicGenDecoderLayer: Module {
    @ModuleInfo(key: "self_attn_layer_norm") var selfAttnLayerNorm: LayerNorm
    @ModuleInfo(key: "self_attn") var selfAttn: MusicGenAttention
    @ModuleInfo(key: "encoder_attn_layer_norm") var encoderAttnLayerNorm: LayerNorm
    @ModuleInfo(key: "encoder_attn") var encoderAttn: MusicGenAttention
    @ModuleInfo(key: "final_layer_norm") var finalLayerNorm: LayerNorm
    @ModuleInfo(key: "fc1") var fc1: Linear
    @ModuleInfo(key: "fc2") var fc2: Linear

    init(layerIdx: Int) {
        self._selfAttnLayerNorm.wrappedValue = LayerNorm(dimensions: 1024)
        self._selfAttn.wrappedValue = MusicGenAttention(layerIdx: layerIdx, isCross: false)
        self._encoderAttnLayerNorm.wrappedValue = LayerNorm(dimensions: 1024)
        self._encoderAttn.wrappedValue = MusicGenAttention(layerIdx: layerIdx, isCross: true)
        self._finalLayerNorm.wrappedValue = LayerNorm(dimensions: 1024)
        self._fc1.wrappedValue = Linear(1024, 4096, bias: false)
        self._fc2.wrappedValue = Linear(4096, 1024, bias: false)
    }

    func callAsFunction(_ x: MLXArray, encoderHidden: MLXArray, cache: MusicGenKVCache) -> MLXArray {
        var h = x + selfAttn(selfAttnLayerNorm(x), encoderHidden: nil, cache: cache)
        h = h + encoderAttn(encoderAttnLayerNorm(h), encoderHidden: encoderHidden, cache: cache)
        h = h + fc2(gelu(fc1(finalLayerNorm(h))))
        return h
    }
}

private final class MusicGenDecoderModel: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: [Embedding]
    @ParameterInfo(key: "embed_positions") var embedPositions: MLXArray
    @ModuleInfo(key: "layers") var layers: [MusicGenDecoderLayer]
    @ModuleInfo(key: "layer_norm") var layerNorm: LayerNorm
    @ModuleInfo(key: "lm_heads") var lmHeads: [Linear]

    override init() {
        self._embedTokens.wrappedValue = (0..<4).map { _ in Embedding(embeddingCount: 2049, dimensions: 1024) }
        self._embedPositions.wrappedValue = MLXArray.zeros([2048, 1024])
        self._layers.wrappedValue = (0..<24).map { MusicGenDecoderLayer(layerIdx: $0) }
        self._layerNorm.wrappedValue = LayerNorm(dimensions: 1024)
        self._lmHeads.wrappedValue = (0..<4).map { _ in Linear(1024, 2048, bias: false) }
    }

    /// Runs one autoregressive step for batch `[B, 4]` codebook token IDs at position `step`.
    /// Returns `[4]` logits arrays each of shape `[B, 2048]`.
    func step(codebookTokens: MLXArray, step: Int, encoderHidden: MLXArray, cache: MusicGenKVCache) -> [MLXArray] {
        var h = embedTokens[0](codebookTokens[0..., 0..<1])
        for k in 1..<4 {
            h = h + embedTokens[k](codebookTokens[0..., k..<(k + 1)])
        }
        let posIdx = min(step, embedPositions.dim(0) - 1)
        let pos = embedPositions[posIdx..<(posIdx + 1), 0...].expandedDimensions(axis: 0) // [1, 1, 1024]
        h = h + pos.asType(h.dtype)

        for layer in layers {
            h = layer(h, encoderHidden: encoderHidden, cache: cache)
        }
        h = layerNorm(h) // [B, 1, 1024]
        let squeezed = h[0..., 0, 0...] // [B, 1024]
        return (0..<4).map { lmHeads[$0](squeezed) }
    }
}

private final class EnCodecResBlock: Module {
    @ModuleInfo(key: "conv1") var conv1: Conv1d
    @ModuleInfo(key: "conv2") var conv2: Conv1d

    init(channels: Int, hidden: Int) {
        self._conv1.wrappedValue = Conv1d(inputChannels: channels, outputChannels: hidden, kernelSize: 3, padding: 1, bias: true)
        self._conv2.wrappedValue = Conv1d(inputChannels: hidden, outputChannels: channels, kernelSize: 1, bias: true)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = elu(x)
        h = conv1(h)
        h = elu(h)
        h = conv2(h)
        return x + h
    }
}

private final class EnCodecLSTM2: Module {
    @ParameterInfo(key: "weight_ih_l0") var wIH0: MLXArray
    @ParameterInfo(key: "weight_hh_l0") var wHH0: MLXArray
    @ParameterInfo(key: "bias_ih_l0") var bIH0: MLXArray
    @ParameterInfo(key: "bias_hh_l0") var bHH0: MLXArray
    @ParameterInfo(key: "weight_ih_l1") var wIH1: MLXArray
    @ParameterInfo(key: "weight_hh_l1") var wHH1: MLXArray
    @ParameterInfo(key: "bias_ih_l1") var bIH1: MLXArray
    @ParameterInfo(key: "bias_hh_l1") var bHH1: MLXArray

    override init() {
        let z4 = MLXArray.zeros([4096, 1024])
        let zb = MLXArray.zeros([4096])
        self._wIH0.wrappedValue = z4; self._wHH0.wrappedValue = z4; self._bIH0.wrappedValue = zb; self._bHH0.wrappedValue = zb
        self._wIH1.wrappedValue = z4; self._wHH1.wrappedValue = z4; self._bIH1.wrappedValue = zb; self._bHH1.wrappedValue = zb
    }

    private func runLayer(_ x: MLXArray, wIH: MLXArray, wHH: MLXArray, bIH: MLXArray, bHH: MLXArray) -> MLXArray {
        // x: [1, T, 1024]
        let T = x.dim(1)
        let xProj = matmul(x, wIH.transposed(1, 0)) + (bIH + bHH) // [1, T, 4096]
        let wHHT = wHH.transposed(1, 0)
        var h = MLXArray.zeros([1, 1024], dtype: x.dtype)
        var c = MLXArray.zeros([1, 1024], dtype: x.dtype)
        var outs: [MLXArray] = []
        outs.reserveCapacity(T)
        for t in 0..<T {
            let gates = xProj[0..., t, 0...] + matmul(h, wHHT)
            let parts = split(gates, parts: 4, axis: -1)
            let iGate = sigmoid(parts[0])
            let fGate = sigmoid(parts[1])
            let gGate = tanh(parts[2])
            let oGate = sigmoid(parts[3])
            c = fGate * c + iGate * gGate
            h = oGate * tanh(c)
            outs.append(h)
        }
        return stacked(outs, axis: 1) // [1, T, 1024]
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let h1 = runLayer(x, wIH: wIH0, wHH: wHH0, bIH: bIH0, bHH: bHH0)
        let h2 = runLayer(h1, wIH: wIH1, wHH: wHH1, bIH: bIH1, bHH: bHH1)
        return x + h2
    }
}

private final class EnCodec32kDecoderModel: Module {
    @ModuleInfo(key: "conv_in") var convIn: Conv1d
    @ModuleInfo(key: "lstm") var lstm: EnCodecLSTM2
    @ModuleInfo(key: "up0") var up0: ConvTransposed1d
    @ModuleInfo(key: "res0") var res0: EnCodecResBlock
    @ModuleInfo(key: "up1") var up1: ConvTransposed1d
    @ModuleInfo(key: "res1") var res1: EnCodecResBlock
    @ModuleInfo(key: "up2") var up2: ConvTransposed1d
    @ModuleInfo(key: "res2") var res2: EnCodecResBlock
    @ModuleInfo(key: "up3") var up3: ConvTransposed1d
    @ModuleInfo(key: "res3") var res3: EnCodecResBlock
    @ModuleInfo(key: "conv_out") var convOut: Conv1d

    override init() {
        self._convIn.wrappedValue = Conv1d(inputChannels: 128, outputChannels: 1024, kernelSize: 7, padding: 3, bias: true)
        self._lstm.wrappedValue = EnCodecLSTM2()
        // Upsampling strides [8, 5, 4, 4] -> 640x -> 50 Hz * 640 = 32,000 Hz
        self._up0.wrappedValue = ConvTransposed1d(inputChannels: 1024, outputChannels: 512, kernelSize: 16, stride: 8, padding: 4, bias: true)
        self._res0.wrappedValue = EnCodecResBlock(channels: 512, hidden: 256)
        self._up1.wrappedValue = ConvTransposed1d(inputChannels: 512, outputChannels: 256, kernelSize: 10, stride: 5, padding: 3, outputPadding: 1, bias: true)
        self._res1.wrappedValue = EnCodecResBlock(channels: 256, hidden: 128)
        self._up2.wrappedValue = ConvTransposed1d(inputChannels: 256, outputChannels: 128, kernelSize: 8, stride: 4, padding: 2, bias: true)
        self._res2.wrappedValue = EnCodecResBlock(channels: 128, hidden: 64)
        self._up3.wrappedValue = ConvTransposed1d(inputChannels: 128, outputChannels: 64, kernelSize: 8, stride: 4, padding: 2, bias: true)
        self._res3.wrappedValue = EnCodecResBlock(channels: 64, hidden: 32)
        self._convOut.wrappedValue = Conv1d(inputChannels: 64, outputChannels: 1, kernelSize: 7, padding: 3, bias: true)
    }

    func callAsFunction(_ z: MLXArray) -> MLXArray {
        var h = convIn(z)
        h = lstm(h)
        h = res0(up0(elu(h)))
        h = res1(up1(elu(h)))
        h = res2(up2(elu(h)))
        h = res3(up3(elu(h)))
        return convOut(elu(h)) // [1, N, 1]
    }
}

enum MusicGenMLXEngine {
    static func defaultModelsDirectory() -> URL {
        StorageLocations.directory(for: .llmModels).appendingPathComponent("musicgen-small")
    }

    static func modelsStatus(in root: URL) -> (ready: Bool, missing: [String]) {
        let fm = FileManager.default
        let required = ["model.safetensors", "tokenizer.json"]
        let missing = required.filter { !fm.fileExists(atPath: root.appendingPathComponent($0).path) }
        return (missing.isEmpty, missing)
    }

    static func generateMusic(
        request: AceStepMusicRequest,
        onProgress: @escaping @Sendable (AceStepMusicProgress) -> Void
    ) async throws -> AceStepMusicResult {
        try await Task.detached(priority: .userInitiated) {
            let startTime = Date()
            let root = request.modelsRootDirectory
            let status = modelsStatus(in: root)
            guard status.ready else {
                throw NSError(domain: "MusicGenMLXEngine", code: 404, userInfo: [
                    NSLocalizedDescriptionKey: "Missing MusicGen Small files in \(root.path): \(status.missing.joined(separator: ", "))"
                ])
            }

            let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
            Memory.cacheLimit = physicalGB <= 12.0 ? (512 * 1024 * 1024) : (2 * 1024 * 1024 * 1024)

            let durationSec = max(5.0, min(30.0, request.durationSeconds))
            let prompt = request.caption.trimmingCharacters(in: .whitespacesAndNewlines)
            let seedUsed = request.seed ?? UInt64.random(in: 1...UInt64(Int32.max))
            MLXRandom.seed(seedUsed)

            // Stage 1: T5 Encoder + Projection
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 1/3: Encoding Prompt", fraction: 0.08, detail: "Running MusicGen T5 encoder…"))

            let projectedCond: MLXArray
            let projectedUncond: MLXArray
            let decoder: MusicGenDecoderModel
            do {
                let allWeights = try loadArrays(url: root.appendingPathComponent("model.safetensors"))
                let tok = try T5UnigramTokenizer(tokenizerJSONURL: root.appendingPathComponent("tokenizer.json"))
                let ids = tok.encode(prompt, maxLength: 128)

                let t5 = T5EncoderModel()
                try t5.update(parameters: ModuleParameters.unflattened(T5EncoderModel.remapWeights(allWeights, prefix: "text_encoder.")), verify: [.noUnusedKeys, .shapeMismatch])
                eval(t5.parameters())
                let t5Out = t5(MLXArray(ids).reshaped([1, ids.count])).asType(.float32)

                let projW = allWeights["enc_to_dec_proj.weight"]!.asType(.float32)
                let projB = allWeights["enc_to_dec_proj.bias"]!.asType(.float32)
                let condProj = (matmul(t5Out, projW.transposed(1, 0)) + projB).asType(.bfloat16)
                let uncondProj = MLXArray.zeros(condProj.shape, dtype: .bfloat16)
                eval(condProj, uncondProj)
                projectedCond = condProj
                projectedUncond = uncondProj

                // Build MusicGen 24-layer causal decoder before freeing allWeights
                var decDict: [String: MLXArray] = [:]
                for (k, v) in allWeights where k.hasPrefix("decoder.") {
                    var nk = String(k.dropFirst("decoder.".count))
                    if nk.hasPrefix("model.decoder.") {
                        nk = String(nk.dropFirst("model.decoder.".count))
                    }
                    if nk == "embed_positions.weights" {
                        nk = "embed_positions"
                    }
                    decDict[nk] = v.asType(.bfloat16)
                }
                let loadedDec = MusicGenDecoderModel()
                try loadedDec.update(parameters: ModuleParameters.unflattened(decDict), verify: [.noUnusedKeys, .shapeMismatch])
                if physicalGB <= 12.0 {
                    quantize(model: loadedDec, groupSize: 64, bits: 4)
                }
                eval(loadedDec.parameters())
                decoder = loadedDec
            }
            Memory.clearCache()

            // Stage 2: Autoregressive 4-Codebook Delayed Generation (50 Hz)
            try Task.checkCancellation()
            let totalFrames = max(50, min(1500, Int(round(durationSec * 50.0))))
            let totalSteps = totalFrames + 3 // delay pattern [0, 1, 2, 3]
            let bosToken: Int32 = 2048
            let guidance = request.guidanceScale > 1.0 ? request.guidanceScale : 3.0
            let encoderPair = concatenated([projectedCond, projectedUncond], axis: 0) // [2, L, 1024]
            let cache = MusicGenKVCache()

            var generated = [[Int32]](repeating: [Int32](repeating: bosToken, count: totalSteps + 1), count: 4)
            var currentTokens: [Int32] = [bosToken, bosToken, bosToken, bosToken]

            for step in 0..<totalSteps {
                try Task.checkCancellation()
                if step % 25 == 0 {
                    let frac = 0.15 + 0.70 * Double(step) / Double(totalSteps)
                    onProgress(AceStepMusicProgress(
                        stage: "Stage 2/3: Composing Audio Tokens",
                        fraction: frac,
                        detail: "Generating frame \(step + 1) of \(totalSteps) (\(String(format: "%.1f", Double(step) / 50.0))s)…"
                    ))
                }
                let batchIn = MLXArray(currentTokens + currentTokens, [2, 4])
                let logitsList = decoder.step(codebookTokens: batchIn, step: step, encoderHidden: encoderPair, cache: cache)

                var nextTokens: [Int32] = [bosToken, bosToken, bosToken, bosToken]
                for k in 0..<4 {
                    if step < k {
                        nextTokens[k] = bosToken
                    } else {
                        let condLogits = logitsList[k][0].asType(.float32)
                        let uncondLogits = logitsList[k][1].asType(.float32)
                        let guided = uncondLogits + MLXArray(guidance) * (condLogits - uncondLogits)
                        let sampled = sampleTopK(logits: guided, topK: 250, temperature: 1.0)
                        nextTokens[k] = sampled
                        generated[k][step + 1] = sampled
                    }
                }
                currentTokens = nextTokens
                if (step + 1) % 100 == 0 {
                    Memory.clearCache()
                }
            }
            Memory.clearCache()

            // Remove delay pattern [0, 1, 2, 3] -> aligned [4, totalFrames]
            var alignedCodes = [Int32](repeating: 0, count: 4 * totalFrames)
            for k in 0..<4 {
                for t in 0..<totalFrames {
                    let tok = generated[k][t + 1 + k]
                    alignedCodes[k * totalFrames + t] = max(0, min(2047, tok))
                }
            }

            // Stage 3: EnCodec 32 kHz Audio Decoder
            try Task.checkCancellation()
            onProgress(AceStepMusicProgress(stage: "Stage 3/3: Decoding 32 kHz Audio", fraction: 0.88, detail: "Running EnCodec audio decoder…"))
            var mono: [Float] = []
            do {
                let allWeights = try loadArrays(url: root.appendingPathComponent("model.safetensors"))
                // Sum RVQ embeddings across 4 codebooks -> [1, totalFrames, 128]
                var embSum = MLXArray.zeros([1, totalFrames, 128], dtype: .float32)
                for k in 0..<4 {
                    let cb = allWeights["audio_encoder.quantizer.layers.\(k).codebook.embed"]!.asType(.float32) // [2048, 128]
                    let slice = Array(alignedCodes[(k * totalFrames)..<((k + 1) * totalFrames)])
                    let idxArr = MLXArray(slice)
                    embSum = embSum + cb[idxArr].expandedDimensions(axis: 0)
                }

                let codecDict = convertEnCodecDecoderWeights(allWeights)
                let codec = EnCodec32kDecoderModel()
                try codec.update(parameters: ModuleParameters.unflattened(codecDict), verify: [.noUnusedKeys, .shapeMismatch])
                eval(codec.parameters())
                let wavArr = codec(embSum).asType(.float32) // [1, N, 1]
                eval(wavArr)
                mono = wavArr.squeezed().asArray(Float.self)
            }
            Memory.clearCache()

            let sampleRate = 32_000
            let targetSamples = min(mono.count, Int(round(durationSec * Double(sampleRate))))
            if targetSamples > 0 && targetSamples < mono.count {
                mono = Array(mono.prefix(targetSamples))
            }
            var left = mono
            var right = mono
            AceStepMLXEngine.applyFadesAndNormalize(
                left: &left, right: &right, sampleRate: sampleRate,
                fadeInSeconds: request.fadeInSeconds, fadeOutSeconds: request.fadeOutSeconds
            )

            try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
            let baseName = AceStepMLXEngine.sanitizeOutputName(request.outputName)
            let finalURL = AceStepMLXEngine.uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: request.audioFormat.rawValue)

            if request.audioFormat == .wav {
                try AceStepMLXEngine.writeWAV(left: left, right: right, sampleRate: sampleRate, to: finalURL)
            } else {
                let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-mg-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: tmpWav) }
                try AceStepMLXEngine.writeWAV(left: left, right: right, sampleRate: sampleRate, to: tmpWav)
                try await AceStepMLXEngine.exportM4AWithMetadata(
                    sourceWAV: tmpWav, destinationM4A: finalURL,
                    title: baseName, artist: "Zigvee Music Studio", coverArtURL: request.coverArtURL
                )
            }

            onProgress(AceStepMusicProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
            return AceStepMusicResult(
                outputURL: finalURL,
                durationSeconds: Double(left.count) / Double(sampleRate),
                sampleRate: sampleRate,
                seedUsed: seedUsed,
                elapsedSeconds: Date().timeIntervalSince(startTime),
                effectiveCaption: prompt
            )
        }.value
    }

    private static func sampleTopK(logits: MLXArray, topK: Int, temperature: Float) -> Int32 {
        let vals = logits.asArray(Float.self)
        guard !vals.isEmpty else { return 0 }
        let k = min(topK, vals.count)
        let indexed = vals.enumerated().sorted { $0.element > $1.element }.prefix(k)
        let maxVal = indexed.first?.element ?? 0
        var weights: [Double] = []
        weights.reserveCapacity(k)
        var sum = 0.0
        let invT = Double(1.0 / max(0.05, temperature))
        for item in indexed {
            let p = exp(Double(item.element - maxVal) * invT)
            weights.append(p)
            sum += p
        }
        var r = Double.random(in: 0..<max(sum, 1e-12))
        for (i, item) in indexed.enumerated() {
            r -= weights[i]
            if r <= 0 {
                return Int32(item.offset)
            }
        }
        return Int32(indexed.first?.offset ?? 0)
    }

    private static func fuseWeightNorm(_ raw: [String: MLXArray], base: String, isTranspose: Bool) -> MLXArray {
        let g = raw["\(base).weight_g"]!.asType(.float32)
        let v = raw["\(base).weight_v"]!.asType(.float32)
        let vFlat = v.reshaped([v.dim(0), -1])
        let norm = sqrt((vFlat * vFlat).sum(axis: 1)).reshaped(g.shape)
        let w = g * v / (norm + Float(1e-9))
        return isTranspose ? w.transposed(1, 2, 0) : w.swappedAxes(1, 2)
    }

    private static func convertEnCodecDecoderWeights(_ raw: [String: MLXArray]) -> [String: MLXArray] {
        var out: [String: MLXArray] = [:]
        func mapConv(_ srcBase: String, _ dstBase: String, isTranspose: Bool = false) {
            out["\(dstBase).weight"] = fuseWeightNorm(raw, base: srcBase, isTranspose: isTranspose)
            out["\(dstBase).bias"] = raw["\(srcBase).bias"]!.asType(.float32)
        }
        mapConv("audio_encoder.decoder.layers.0.conv", "conv_in")
        for k in ["weight_ih_l0", "weight_hh_l0", "bias_ih_l0", "bias_hh_l0", "weight_ih_l1", "weight_hh_l1", "bias_ih_l1", "bias_hh_l1"] {
            out["lstm.\(k)"] = raw["audio_encoder.decoder.layers.1.lstm.\(k)"]!.asType(.float32)
        }
        mapConv("audio_encoder.decoder.layers.3.conv", "up0", isTranspose: true)
        mapConv("audio_encoder.decoder.layers.4.block.1.conv", "res0.conv1")
        mapConv("audio_encoder.decoder.layers.4.block.3.conv", "res0.conv2")

        mapConv("audio_encoder.decoder.layers.6.conv", "up1", isTranspose: true)
        mapConv("audio_encoder.decoder.layers.7.block.1.conv", "res1.conv1")
        mapConv("audio_encoder.decoder.layers.7.block.3.conv", "res1.conv2")

        mapConv("audio_encoder.decoder.layers.9.conv", "up2", isTranspose: true)
        mapConv("audio_encoder.decoder.layers.10.block.1.conv", "res2.conv1")
        mapConv("audio_encoder.decoder.layers.10.block.3.conv", "res2.conv2")

        mapConv("audio_encoder.decoder.layers.12.conv", "up3", isTranspose: true)
        mapConv("audio_encoder.decoder.layers.13.block.1.conv", "res3.conv1")
        mapConv("audio_encoder.decoder.layers.13.block.3.conv", "res3.conv2")

        mapConv("audio_encoder.decoder.layers.15.conv", "conv_out")
        return out
    }
}

// MARK: - Engine 4: DiffRhythm DiT (100% Native Swift + Metal)

enum DiffRhythmMLXEngine {
    static func defaultModelsDirectory() -> URL {
        StorageLocations.directory(for: .llmModels).appendingPathComponent("diffrhythm")
    }

    static func modelsStatus(in root: URL) -> (ready: Bool, missing: [String]) {
        let fm = FileManager.default
        var missing: [String] = []
        let hasCFM = fm.fileExists(atPath: root.appendingPathComponent("cfm_model.safetensors").path)
            || fm.fileExists(atPath: root.appendingPathComponent("cfm_model.pt").path)
        if !hasCFM {
            missing.append("cfm_model.pt")
        }
        if !fm.fileExists(atPath: root.appendingPathComponent("vae/vae_model.safetensors").path) {
            missing.append("vae/vae_model.safetensors")
        }
        return (missing.isEmpty, missing)
    }

    /// Maps DiffRhythm Oobleck VAE `decoder.layers.*` naming onto `OobleckAudioDecoderModel`.
    static func convertDiffRhythmVAEWeights(_ raw: [String: MLXArray]) -> [String: MLXArray] {
        var remapped: [String: MLXArray] = [:]
        for (k, v) in raw where k.hasPrefix("decoder.") {
            var nk = k
            if nk.hasPrefix("decoder.layers.0.") {
                nk = nk.replacingOccurrences(of: "decoder.layers.0.", with: "decoder.conv1.")
            } else if nk.hasPrefix("decoder.layers.6.") {
                nk = nk.replacingOccurrences(of: "decoder.layers.6.", with: "decoder.snake1.")
            } else if nk.hasPrefix("decoder.layers.7.") {
                nk = nk.replacingOccurrences(of: "decoder.layers.7.", with: "decoder.conv2.")
            } else {
                for b in 1...5 {
                    let pfx = "decoder.layers.\(b)."
                    if nk.hasPrefix(pfx) {
                        var rest = String(nk.dropFirst(pfx.count))
                        if rest.hasPrefix("layers.0.") {
                            rest = rest.replacingOccurrences(of: "layers.0.", with: "snake1.")
                        } else if rest.hasPrefix("layers.1.") {
                            rest = rest.replacingOccurrences(of: "layers.1.", with: "conv_t1.")
                        } else if rest.hasPrefix("layers.2.") {
                            rest = remapResUnit(rest, idx: 2, unit: "res_unit1")
                        } else if rest.hasPrefix("layers.3.") {
                            rest = remapResUnit(rest, idx: 3, unit: "res_unit2")
                        } else if rest.hasPrefix("layers.4.") {
                            rest = remapResUnit(rest, idx: 4, unit: "res_unit3")
                        }
                        nk = "decoder.block.\(b - 1).\(rest)"
                        break
                    }
                }
            }
            remapped[nk] = v
        }
        return AceStepMLXEngine.convertOobleckDecoderWeights(remapped)
    }

    private static func remapResUnit(_ s: String, idx: Int, unit: String) -> String {
        var r = String(s.dropFirst("layers.\(idx).".count))
        r = r.replacingOccurrences(of: "layers.0.", with: "snake1.")
        r = r.replacingOccurrences(of: "layers.1.", with: "conv1.")
        r = r.replacingOccurrences(of: "layers.2.", with: "snake2.")
        r = r.replacingOccurrences(of: "layers.3.", with: "conv2.")
        return "\(unit).\(r)"
    }

    static func generateSong(
        request: AceStepMusicRequest,
        singerStyleHint: String = "",
        onProgress: @escaping @Sendable (AceStepMusicProgress) -> Void
    ) async throws -> AceStepMusicResult {
        try await Task.detached(priority: .userInitiated) {
            let startTime = Date()
            let root = request.modelsRootDirectory
            let status = modelsStatus(in: root)
            guard status.ready else {
                throw NSError(domain: "DiffRhythmMLXEngine", code: 404, userInfo: [
                    NSLocalizedDescriptionKey: "Missing DiffRhythm files in \(root.path): \(status.missing.joined(separator: ", "))"
                ])
            }
            let stURL = root.appendingPathComponent("cfm_model.safetensors")
            guard FileManager.default.fileExists(atPath: stURL.path) else {
                throw NSError(domain: "DiffRhythmMLXEngine", code: 422, userInfo: [
                    NSLocalizedDescriptionKey: "DiffRhythm cfm_model.safetensors not yet converted from cfm_model.pt in \(root.path)."
                ])
            }
            let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
            Memory.cacheLimit = physicalGB <= 12.0 ? (512 * 1024 * 1024) : (2 * 1024 * 1024 * 1024)

            let durationSec = max(10.0, min(95.0, request.durationSeconds))
            let seedUsed = request.seed ?? UInt64.random(in: 1...UInt64(Int32.max))
            MLXRandom.seed(seedUsed)

            onProgress(AceStepMusicProgress(stage: "Stage 1/2: DiffRhythm Latent Diffusion", fraction: 0.15, detail: "Loading DiffRhythm DiT weights…"))
            let latentFrames = max(215, min(2048, Int(round(durationSec * 44100.0 / 2048.0))))
            let latents: MLXArray
            do {
                let rawDiT = try loadArrays(url: stURL)
                let dit = DiffRhythmDiTModel(fromWeights: rawDiT)
                try dit.loadConvertedWeights(rawDiT, quantize4Bit: physicalGB <= 12.0)

                let textTokens = encodePhonemeTokens(
                    lyrics: request.instrumental ? "" : request.lyrics,
                    seqLen: latentFrames
                )
                let styleEmb = buildStyleVector(
                    caption: AceStepPromptBuilder.buildEffectiveCaption(
                        caption: request.caption,
                        instrumental: request.instrumental,
                        vocalGender: request.vocalGender,
                        singerStyleHint: singerStyleHint
                    ),
                    bpm: request.bpm
                )

                let steps = max(8, min(64, request.inferenceSteps))
                let cfg = max(1.0, request.guidanceScale)
                var x = MLXRandom.normal([1, latentFrames, 64]).asType(.bfloat16)
                eval(x)

                for i in 0..<steps {
                    try Task.checkCancellation()
                    let t = Float(Double(i) / Double(steps))
                    let dt = Float(1.0 / Double(steps))
                    onProgress(AceStepMusicProgress(
                        stage: "Stage 1/2: DiffRhythm Latent Diffusion",
                        fraction: 0.20 + 0.60 * Double(i) / Double(steps),
                        detail: "CFM step \(i + 1) of \(steps)…"
                    ))
                    let vCond = dit(x: x, textTokens: textTokens, style: styleEmb, time: t)
                    let v: MLXArray
                    if cfg > 1.01 {
                        eval(vCond)
                        let vUncond = dit(x: x, textTokens: MLXArray.zeros(textTokens.shape, dtype: .int32), style: MLXArray.zeros(styleEmb.shape, dtype: .bfloat16), time: t)
                        v = vUncond + MLXArray(cfg).asType(.bfloat16) * (vCond - vUncond)
                    } else {
                        v = vCond
                    }
                    x = x + v * MLXArray(dt).asType(.bfloat16)
                    eval(x)
                }
                latents = x.asType(.float32)
                eval(latents)
            }
            Memory.clearCache()

            onProgress(AceStepMusicProgress(stage: "Stage 2/2: Decoding 44.1 kHz Stereo", fraction: 0.85, detail: "Running DiffRhythm Oobleck VAE…"))
            var left: [Float] = []
            var right: [Float] = []
            do {
                let rawVAE = try loadArrays(url: root.appendingPathComponent("vae/vae_model.safetensors"))
                let vae = OobleckAudioDecoderModel(
                    channels: 128, inputChannels: 64, audioChannels: 2,
                    downsamplingRatios: [2, 4, 4, 8, 8], channelMultiples: [1, 2, 4, 8, 16]
                )
                try vae.update(parameters: ModuleParameters.unflattened(convertDiffRhythmVAEWeights(rawVAE)), verify: [.noUnusedKeys, .shapeMismatch])
                eval(vae.parameters())
                let decoded = vae(latents).asType(.float32)
                eval(decoded)
                AceStepMLXEngine.appendStereo(from: decoded, left: &left, right: &right)
            }
            Memory.clearCache()

            let sampleRate = 44_100
            let targetSamples = min(left.count, Int(round(durationSec * Double(sampleRate))))
            if targetSamples > 0 && targetSamples < left.count {
                left = Array(left.prefix(targetSamples))
                right = Array(right.prefix(targetSamples))
            }
            AceStepMLXEngine.applyFadesAndNormalize(
                left: &left, right: &right, sampleRate: sampleRate,
                fadeInSeconds: request.fadeInSeconds, fadeOutSeconds: request.fadeOutSeconds
            )

            try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
            let baseName = AceStepMLXEngine.sanitizeOutputName(request.outputName)
            let finalURL = AceStepMLXEngine.uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: request.audioFormat.rawValue)

            if request.audioFormat == .wav {
                try AceStepMLXEngine.writeWAV(left: left, right: right, sampleRate: sampleRate, to: finalURL)
            } else {
                let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-dr-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: tmpWav) }
                try AceStepMLXEngine.writeWAV(left: left, right: right, sampleRate: sampleRate, to: tmpWav)
                try await AceStepMLXEngine.exportM4AWithMetadata(
                    sourceWAV: tmpWav, destinationM4A: finalURL,
                    title: baseName, artist: "Zigvee Music Studio", coverArtURL: request.coverArtURL
                )
            }

            onProgress(AceStepMusicProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
            return AceStepMusicResult(
                outputURL: finalURL,
                durationSeconds: Double(left.count) / Double(sampleRate),
                sampleRate: sampleRate,
                seedUsed: seedUsed,
                elapsedSeconds: Date().timeIntervalSince(startTime),
                effectiveCaption: request.caption
            )
        }.value
    }

    private static func encodePhonemeTokens(lyrics: String, seqLen: Int) -> MLXArray {
        let chars = Array(lyrics.lowercased().unicodeScalars.filter { $0.value < 128 })
        var out = [Int32](repeating: 0, count: seqLen)
        guard !chars.isEmpty else { return MLXArray(out, [1, seqLen]) }
        let stride = max(1, seqLen / max(1, chars.count))
        for (i, sc) in chars.enumerated() {
            let pos = i * stride
            if pos >= seqLen { break }
            out[pos] = Int32((sc.value % 360) + 1)
        }
        return MLXArray(out, [1, seqLen])
    }

    private static func buildStyleVector(caption: String, bpm: Int) -> MLXArray {
        var vec = [Float](repeating: 0, count: 512)
        var h: UInt64 = 14695981039346656037
        for b in "\(caption)|bpm:\(bpm)".utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        var normSq: Float = 0
        for i in 0..<512 {
            h ^= h >> 12; h ^= h << 25; h ^= h >> 27
            let val = Float(Int64(bitPattern: h &* 2685821657736338717)) / Float(Int64.max)
            vec[i] = val
            normSq += val * val
        }
        let invNorm = 1.0 / max(1e-6, sqrt(normSq))
        for i in 0..<512 { vec[i] *= invNorm }
        return MLXArray(vec, [1, 512]).asType(.bfloat16)
    }
}

private final class DiffRhythmBlock: Module {
    let dim: Int
    let heads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "input_layernorm") var inputLayerNorm: RMSNorm
    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayerNorm: RMSNorm
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(dim: Int = 2048, heads: Int = 32, ffnDim: Int = 8192) {
        self.dim = dim
        self.heads = heads
        self.headDim = dim / heads
        self.scale = 1.0 / sqrt(Float(dim / heads))
        self._inputLayerNorm.wrappedValue = RMSNorm(dimensions: dim, eps: 1e-6)
        self._qProj.wrappedValue = Linear(dim, dim, bias: false)
        self._kProj.wrappedValue = Linear(dim, dim, bias: false)
        self._vProj.wrappedValue = Linear(dim, dim, bias: false)
        self._oProj.wrappedValue = Linear(dim, dim, bias: false)
        self._postAttentionLayerNorm.wrappedValue = RMSNorm(dimensions: dim, eps: 1e-6)
        self._gateProj.wrappedValue = Linear(dim, ffnDim, bias: false)
        self._upProj.wrappedValue = Linear(dim, ffnDim, bias: false)
        self._downProj.wrappedValue = Linear(ffnDim, dim, bias: false)
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let B = x.dim(0), L = x.dim(1)
        let n1 = inputLayerNorm(x)
        var q = qProj(n1).reshaped([B, L, heads, headDim]).transposed(0, 2, 1, 3)
        var k = kProj(n1).reshaped([B, L, heads, headDim]).transposed(0, 2, 1, 3)
        let v = vProj(n1).reshaped([B, L, heads, headDim]).transposed(0, 2, 1, 3)
        let half = headDim / 2
        q = (q * cos) + (concatenated([-q[.ellipsis, half..<headDim], q[.ellipsis, 0..<half]], axis: -1) * sin)
        k = (k * cos) + (concatenated([-k[.ellipsis, half..<headDim], k[.ellipsis, 0..<half]], axis: -1) * sin)
        let attnOut = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: .none)
        var h = x + oProj(attnOut.transposed(0, 2, 1, 3).reshaped([B, L, dim]))

        let n2 = postAttentionLayerNorm(h)
        h = h + downProj(silu(gateProj(n2)) * upProj(n2))
        return h
    }
}

private final class DiffRhythmDiTModel: Module {
    let dim: Int
    let heads: Int
    let headDim: Int

    @ModuleInfo(key: "text_embed") var textEmbed: Embedding
    @ModuleInfo(key: "input_proj") var inputProj: Linear
    @ModuleInfo(key: "time_mlp_0") var timeMLP0: Linear
    @ModuleInfo(key: "time_mlp_2") var timeMLP2: Linear
    @ModuleInfo(key: "blocks") var blocks: [DiffRhythmBlock]
    @ModuleInfo(key: "norm_out_linear") var normOutLinear: Linear
    @ModuleInfo(key: "proj_out") var projOut: Linear

    init(fromWeights weights: [String: MLXArray]) {
        let d = weights["transformer.proj_out.weight"]?.dim(1) ?? 2048
        let h = (d == 2048) ? 32 : 16
        let depth = (0..<32).filter { weights["transformer.transformer_blocks.\($0).self_attn.q_proj.weight"] != nil }.count
        let numLayers = max(1, depth == 0 ? 16 : depth)
        let vocab = weights["transformer.text_embed.text_embed.weight"]?.dim(0) ?? 364
        let inDim = weights["transformer.input_embed.proj.weight"]?.dim(1) ?? 1664
        let timeDim = weights["transformer.time_embed.time_mlp.2.weight"]?.dim(0) ?? 512
        let ffnDim = weights["transformer.transformer_blocks.0.mlp.gate_proj.weight"]?.dim(0) ?? (d * 4)

        self.dim = d
        self.heads = h
        self.headDim = d / h
        self._textEmbed.wrappedValue = Embedding(embeddingCount: vocab, dimensions: 512)
        self._inputProj.wrappedValue = Linear(inDim, d, bias: true)
        self._timeMLP0.wrappedValue = Linear(256, timeDim, bias: true)
        self._timeMLP2.wrappedValue = Linear(timeDim, timeDim, bias: true)
        self._blocks.wrappedValue = (0..<numLayers).map { _ in DiffRhythmBlock(dim: d, heads: h, ffnDim: ffnDim) }
        self._normOutLinear.wrappedValue = Linear(timeDim, d * 2, bias: true)
        self._projOut.wrappedValue = Linear(d, 64, bias: true)
    }

    func loadConvertedWeights(_ raw: [String: MLXArray], quantize4Bit: Bool) throws {
        var mapped: [String: MLXArray] = [:]
        for (k, v) in raw {
            let a = v.asType(.bfloat16)
            if k == "transformer.text_embed.text_embed.weight" {
                mapped["text_embed.weight"] = a
            } else if k.hasPrefix("transformer.input_embed.proj.") {
                mapped[k.replacingOccurrences(of: "transformer.input_embed.proj.", with: "input_proj.")] = a
            } else if k.hasPrefix("transformer.time_embed.time_mlp.0.") {
                mapped[k.replacingOccurrences(of: "transformer.time_embed.time_mlp.0.", with: "time_mlp_0.")] = a
            } else if k.hasPrefix("transformer.time_embed.time_mlp.2.") {
                mapped[k.replacingOccurrences(of: "transformer.time_embed.time_mlp.2.", with: "time_mlp_2.")] = a
            } else if k.hasPrefix("transformer.norm_out.linear.") {
                mapped[k.replacingOccurrences(of: "transformer.norm_out.linear.", with: "norm_out_linear.")] = a
            } else if k.hasPrefix("transformer.proj_out.") {
                mapped[k.replacingOccurrences(of: "transformer.proj_out.", with: "proj_out.")] = a
            } else if k.hasPrefix("transformer.transformer_blocks.") {
                var nk = String(k.dropFirst("transformer.transformer_blocks.".count))
                nk = nk.replacingOccurrences(of: ".self_attn.", with: ".")
                nk = nk.replacingOccurrences(of: ".mlp.", with: ".")
                mapped["blocks.\(nk)"] = a
            }
        }
        try self.update(parameters: ModuleParameters.unflattened(mapped), verify: [.noUnusedKeys, .shapeMismatch])
        if quantize4Bit {
            quantize(model: self, groupSize: 64, bits: 4)
        }
        eval(self.parameters())
    }

    func callAsFunction(x: MLXArray, textTokens: MLXArray, style: MLXArray, time: Float) -> MLXArray {
        let L = x.dim(1)
        let freqs = exp(-log(Float(10_000.0)) * MLXArray(0..<128).asType(.float32) / Float(128))
        let args = MLXArray([time * 1000.0]).expandedDimensions(axis: 1) * freqs.expandedDimensions(axis: 0)
        let tSin = concatenated([sin(args), cos(args)], axis: -1).asType(x.dtype)
        let c = timeMLP2(silu(timeMLP0(tSin))) // [1, 512]

        let txt = textEmbed(textTokens) // [1, L, 512]
        let condZero = MLXArray.zeros([1, L, 64], dtype: x.dtype)
        let styleSeq = broadcast(style.expandedDimensions(axis: 1), to: [1, L, 512])
        let timeSeq = broadcast(c.expandedDimensions(axis: 1), to: [1, L, c.dim(-1)])
        let neededIn = inputProj.weight.dim(1)
        var packed = concatenated([x, condZero, txt, styleSeq, timeSeq], axis: -1) // 64+64+512+512+512 = 1664
        if packed.dim(-1) > neededIn {
            packed = packed[0..., 0..., 0..<neededIn]
        } else if packed.dim(-1) < neededIn {
            let pad = MLXArray.zeros([1, L, neededIn - packed.dim(-1)], dtype: x.dtype)
            packed = concatenated([packed, pad], axis: -1)
        }
        var h = inputProj(packed)

        let (ropeCos, ropeSin) = makeRoPETables(seqLen: L, headDim: headDim, theta: 10_000.0, dtype: x.dtype)
        for blk in blocks {
            h = blk(h, cos: ropeCos, sin: ropeSin)
        }
        let parts = split(normOutLinear(silu(c)).expandedDimensions(axis: 1), parts: 2, axis: -1)
        let h32 = h.asType(.float32)
        let mean = h32.mean(axis: -1, keepDims: true)
        let v = ((h32 - mean) * (h32 - mean)).mean(axis: -1, keepDims: true)
        let normed = ((h32 - mean) * rsqrt(v + Float(1e-6))).asType(x.dtype)
        let one = MLXArray(Float(1.0)).asType(x.dtype)
        return projOut(normed * (one + parts[0]) + parts[1])
    }
}

// MARK: - Engine 5: Google Lyria Cloud Client (Gemini API v1beta)

enum GoogleLyriaMusicClient {
    static func generateSong(
        modelID: String,
        apiKey: String,
        request: AceStepMusicRequest,
        singerStyleHint: String = "",
        onProgress: @escaping @Sendable (AceStepMusicProgress) -> Void
    ) async throws -> AceStepMusicResult {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw NSError(domain: "GoogleLyriaMusicClient", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "Google Gemini API key is not configured. Add your Gemini API key in Settings (⌘,) to use \(modelID)."
            ])
        }

        let startTime = Date()
        onProgress(AceStepMusicProgress(stage: "Sending to Google \(modelID)", fraction: 0.12, detail: "Requesting \(Int(round(request.durationSeconds)))s track from Gemini API…"))

        let effectiveCaption = AceStepPromptBuilder.buildEffectiveCaption(
            caption: request.caption,
            instrumental: request.instrumental,
            vocalGender: request.vocalGender,
            singerStyleHint: singerStyleHint
        )
        var promptParts: [String] = [
            "Generate a \(Int(round(request.durationSeconds)))-second song.",
            "Style & mood: \(effectiveCaption)."
        ]
        if request.bpm > 0 { promptParts.append("Tempo: \(request.bpm) BPM.") }
        if !request.keyScale.isEmpty { promptParts.append("Musical key: \(request.keyScale).") }
        if !request.timeSignature.isEmpty { promptParts.append("Time signature: \(request.timeSignature).") }
        if request.instrumental {
            promptParts.append("Strictly instrumental — no vocals.")
        } else {
            if !request.vocalGender.isEmpty { promptParts.append("Vocals: \(request.vocalGender) vocalist (\(request.vocalLanguage)).") }
            let cleanLyrics = request.lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanLyrics.isEmpty {
                promptParts.append("Lyrics:\n\(cleanLyrics)")
            }
        }
        let fullPrompt = promptParts.joined(separator: "\n")

        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelID):generateContent?key=\(key)") else {
            throw NSError(domain: "GoogleLyriaMusicClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid Lyria endpoint URL."])
        }

        let body: [String: Any] = [
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": fullPrompt]]
                ]
            ],
            "generationConfig": [
                "responseModalities": ["AUDIO", "TEXT"]
            ]
        ]

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.timeoutInterval = 300
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: body)

        onProgress(AceStepMusicProgress(stage: "Composing in Cloud (\(modelID))", fraction: 0.45, detail: "Waiting for Google Lyria audio…"))
        let (data, resp) = try await URLSession.shared.data(for: urlReq)
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "GoogleLyriaMusicClient", code: 500, userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response from Gemini API."])
        }
        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "GoogleLyriaMusicClient", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "Google Lyria API error (\(http.statusCode)): \(errText.prefix(400))"
            ])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]] else {
            throw NSError(domain: "GoogleLyriaMusicClient", code: 502, userInfo: [NSLocalizedDescriptionKey: "Unexpected response from Google Lyria API."])
        }

        var audioData: Data?
        var mimeType = "audio/mpeg"
        for cand in candidates {
            if let content = cand["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inline = part["inlineData"] as? [String: Any],
                       let b64 = inline["data"] as? String,
                       let raw = Data(base64Encoded: b64) {
                        audioData = raw
                        mimeType = (inline["mimeType"] as? String) ?? "audio/mpeg"
                        break
                    }
                }
            }
            if audioData != nil { break }
        }
        guard let audioBytes = audioData, !audioBytes.isEmpty else {
            let preview = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
            throw NSError(domain: "GoogleLyriaMusicClient", code: 502, userInfo: [
                NSLocalizedDescriptionKey: "Google Lyria returned no audio data. Response: \(preview)"
            ])
        }

        onProgress(AceStepMusicProgress(stage: "Saving Audio", fraction: 0.90, detail: "Writing track to Music Studio library…"))
        try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
        let baseName = AceStepMLXEngine.sanitizeOutputName(request.outputName)
        let srcExt = mimeType.contains("wav") ? "wav" : (mimeType.contains("mp4") || mimeType.contains("m4a") ? "m4a" : "mp3")

        let finalURL: URL
        if request.audioFormat == .m4a && (srcExt != "m4a" || request.coverArtURL != nil) {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-lyria-\(UUID().uuidString).\(srcExt)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try audioBytes.write(to: tmp, options: .atomic)
            let dest = AceStepMLXEngine.uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: "m4a")
            do {
                try await AceStepMLXEngine.exportM4AWithMetadata(
                    sourceWAV: tmp, destinationM4A: dest,
                    title: baseName, artist: "Zigvee Music Studio", coverArtURL: request.coverArtURL
                )
                finalURL = dest
            } catch {
                // Fallback to native returned container if direct transcode fails
                let rawDest = AceStepMLXEngine.uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: srcExt)
                try audioBytes.write(to: rawDest, options: .atomic)
                finalURL = rawDest
            }
        } else {
            let dest = AceStepMLXEngine.uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: srcExt)
            try audioBytes.write(to: dest, options: .atomic)
            finalURL = dest
        }

        let asset = AVURLAsset(url: finalURL)
        let dur = (try? await asset.load(.duration).seconds) ?? request.durationSeconds
        onProgress(AceStepMusicProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
        return AceStepMusicResult(
            outputURL: finalURL,
            durationSeconds: dur.isFinite && dur > 0 ? dur : request.durationSeconds,
            sampleRate: 48_000,
            seedUsed: request.seed ?? 0,
            elapsedSeconds: Date().timeIntervalSince(startTime),
            effectiveCaption: effectiveCaption
        )
    }
}

// MARK: - Engine 6: External MCP Music Server Client

enum MCPMusicClient {
    static func generateSong(
        server: MCPServerConfig,
        request: AceStepMusicRequest,
        singerStyleHint: String = "",
        onProgress: @escaping @Sendable (AceStepMusicProgress) -> Void
    ) async throws -> AceStepMusicResult {
        let startTime = Date()
        onProgress(AceStepMusicProgress(stage: "Connecting to MCP Server", fraction: 0.15, detail: "Sending music request to \(server.name)…"))

        let effectiveCaption = AceStepPromptBuilder.buildEffectiveCaption(
            caption: request.caption,
            instrumental: request.instrumental,
            vocalGender: request.vocalGender,
            singerStyleHint: singerStyleHint
        )

        let trimmedURL = server.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmedURL
            .replacingOccurrences(of: "/mcp", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let restURL = URL(string: "\(base)/v1/audio/generations") else {
            throw NSError(domain: "MCPMusicClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP server URL: \(server.url)"])
        }

        var urlReq = URLRequest(url: restURL)
        urlReq.httpMethod = "POST"
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !server.apiKey.isEmpty {
            urlReq.setValue("Bearer \(server.apiKey)", forHTTPHeaderField: "Authorization")
        }
        urlReq.timeoutInterval = 360
        let payload: [String: Any] = [
            "prompt": effectiveCaption,
            "lyrics": request.instrumental ? "" : request.lyrics,
            "instrumental": request.instrumental,
            "duration": Int(round(request.durationSeconds)),
            "bpm": request.bpm,
            "key_scale": request.keyScale,
            "time_signature": request.timeSignature,
            "vocal_gender": request.vocalGender,
            "vocal_language": request.vocalLanguage,
            "steps": request.inferenceSteps,
            "format": request.audioFormat.rawValue
        ]
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

        onProgress(AceStepMusicProgress(stage: "Composing on \(server.name)", fraction: 0.50, detail: "Generating \(Int(round(request.durationSeconds)))s track remotely…"))
        let (data, resp) = try await URLSession.shared.data(for: urlReq)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "Server error"
            throw NSError(domain: "MCPMusicClient", code: (resp as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [
                NSLocalizedDescriptionKey: "MCP Music Server (\(server.name)) error: \(msg.prefix(300))"
            ])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let b64 = (json["b64_audio"] as? String) ?? ((json["data"] as? [[String: Any]])?.first?["b64_audio"] as? String),
              let rawAudio = Data(base64Encoded: b64) else {
            throw NSError(domain: "MCPMusicClient", code: 502, userInfo: [NSLocalizedDescriptionKey: "MCP Music Server did not return base64 audio."])
        }

        let ext = (json["format"] as? String) ?? request.audioFormat.rawValue
        try FileManager.default.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
        let baseName = AceStepMLXEngine.sanitizeOutputName(request.outputName)
        let finalURL = AceStepMLXEngine.uniqueOutputURL(in: request.outputDirectory, baseName: baseName, ext: ext)
        try rawAudio.write(to: finalURL, options: .atomic)

        let asset = AVURLAsset(url: finalURL)
        let dur = (try? await asset.load(.duration).seconds) ?? request.durationSeconds
        onProgress(AceStepMusicProgress(stage: "Complete", fraction: 1.0, detail: "Saved \(finalURL.lastPathComponent)"))
        return AceStepMusicResult(
            outputURL: finalURL,
            durationSeconds: dur.isFinite && dur > 0 ? dur : request.durationSeconds,
            sampleRate: 48_000,
            seedUsed: request.seed ?? 0,
            elapsedSeconds: Date().timeIntervalSince(startTime),
            effectiveCaption: effectiveCaption
        )
    }
}
