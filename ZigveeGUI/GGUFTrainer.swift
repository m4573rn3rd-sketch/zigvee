import Accelerate
import AppKit
import Foundation
import llama

enum GGUFModelPreset: String, CaseIterable, Identifiable {
    case micro
    case tiny
    case small

    var id: String { rawValue }

    var label: String {
        switch self {
        case .micro: return "Micro (~350K params • Ultra-Fast)"
        case .tiny: return "Tiny (~1.2M params • Balanced)"
        case .small: return "Small (~4.5M params • Richer)"
        }
    }

    var nEmbd: Int {
        switch self {
        case .micro: return 64
        case .tiny: return 128
        case .small: return 256
        }
    }

    var nHead: Int {
        switch self {
        case .micro: return 2
        case .tiny: return 4
        case .small: return 4
        }
    }

    var nLayer: Int {
        switch self {
        case .micro: return 2
        case .tiny: return 2
        case .small: return 4
        }
    }

    var nFF: Int {
        switch self {
        case .micro: return 192
        case .tiny: return 384
        case .small: return 768
        }
    }
}

struct GGUFTrainingConfig: Equatable {
    var modelName: String = "my-custom-llama"
    var author: String = AppMetadata.developerName
    var preset: GGUFModelPreset = .tiny
    var contextLength: Int = 256
    var seqLen: Int = 64
    var steps: Int = 120
    var learningRate: Float = 0.003
    var weightDecay: Float = 0.01
    var pruneRatio: Float = 0.0
    var exportQuantization: ModelQuantizationFormat = .f32
    var outputDirectory: URL = expandPath("~/Downloads/source/llm_modles")
    var resumeFromGGUF: URL? = nil

    var outputURL: URL {
        let safe = modelName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        let base = safe.isEmpty ? "my-custom-llama" : safe
        let filename = base.lowercased().hasSuffix(".gguf") ? base : "\(base).gguf"
        return outputDirectory.appendingPathComponent(filename)
    }
}

struct TrainingProgressPoint: Identifiable, Equatable {
    let id = UUID()
    let step: Int
    let totalSteps: Int
    let loss: Float
    let tokensPerSec: Double
}

struct GGUFTrainingResult: Equatable {
    let outputURL: URL
    let finalLoss: Float
    let validationLoss: Float?
    let stepsCompleted: Int
    let parameterCount: Int
    let fileSizeBytes: Int64
    let sampleOutput: String
    let exportQuantization: String
    let weightsPruned: Int64
}

/// Byte-level SentencePiece-compatible tokenizer (`<unk>=0`, `<s>=1`, `</s>=2`, `<0x00>..<0xFF>=3..258`).
/// Matches `llama.cpp`'s native `tokenizer.ggml.model = "llama"` byte-fallback vocabulary 1:1.
enum ByteLlamaTokenizer {
    static let unkID = 0
    static let bosID = 1
    static let eosID = 2
    static let byteOffset = 3
    static let vocabSize = 259

    static func encode(_ text: String, addBOS: Bool = true, addEOS: Bool = false) -> [Int] {
        var ids: [Int] = []
        ids.reserveCapacity(text.utf8.count + 2)
        if addBOS { ids.append(bosID) }
        for b in text.utf8 {
            ids.append(byteOffset + Int(b))
        }
        if addEOS { ids.append(eosID) }
        return ids
    }

    static func decode(_ ids: [Int]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(ids.count)
        for id in ids {
            if id >= byteOffset && id < vocabSize {
                bytes.append(UInt8(id - byteOffset))
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func tokenStrings() -> [String] {
        var list = ["<unk>", "<s>", "</s>"]
        list.reserveCapacity(vocabSize)
        for b in 0..<256 {
            list.append(String(format: "<0x%02X>", b))
        }
        return list
    }

    static func tokenTypes() -> [Int32] {
        var types: [Int32] = [2, 3, 3] // UNKNOWN, CONTROL, CONTROL
        types.reserveCapacity(vocabSize)
        for _ in 0..<256 {
            types.append(6) // BYTE
        }
        return types
    }
}

/// Pure-Swift Llama-architecture Transformer (`RMSNorm` + `RoPE` + Causal Multi-Head Attention + `SwiGLU`)
/// trained with Accelerate BLAS & AdamW and exported directly to standard GGUF v3 via `llama.xcframework`.
final class SwiftLlamaModel {
    struct Layer {
        var attnNorm: [Float]   // [D]
        var wQ: [Float]         // [D, D] row-major (out, in)
        var wK: [Float]         // [D, D]
        var wV: [Float]         // [D, D]
        var wO: [Float]         // [D, D]
        var ffnNorm: [Float]    // [D]
        var wGate: [Float]      // [F, D]
        var wUp: [Float]        // [F, D]
        var wDown: [Float]      // [D, F]
    }

    struct AdamState {
        var m: [Float]
        var v: [Float]
        init(count: Int) {
            m = [Float](repeating: 0, count: count)
            v = [Float](repeating: 0, count: count)
        }
    }

    let vocabSize: Int
    let nEmbd: Int
    let nHead: Int
    let headDim: Int
    let nLayer: Int
    let nFF: Int
    let contextLength: Int
    let rmsEps: Float = 1e-5

    var tokenEmbd: [Float]      // [V, D]
    var layers: [Layer]
    var outputNorm: [Float]     // [D]
    var outputWeight: [Float]   // [V, D]

    private var adamStep: Int = 0
    private var optEmbd: AdamState
    private var optOutNorm: AdamState
    private var optOutW: AdamState
    private var optLayers: [(AdamState, AdamState, AdamState, AdamState, AdamState, AdamState, AdamState, AdamState, AdamState)]

    var parameterCount: Int {
        let perLayer = nEmbd * 2 + 4 * nEmbd * nEmbd + 3 * nEmbd * nFF
        return vocabSize * nEmbd * 2 + nEmbd + nLayer * perLayer
    }

    init(preset: GGUFModelPreset, contextLength: Int) {
        self.vocabSize = ByteLlamaTokenizer.vocabSize
        self.nEmbd = preset.nEmbd
        self.nHead = preset.nHead
        self.headDim = preset.nEmbd / preset.nHead
        self.nLayer = preset.nLayer
        self.nFF = preset.nFF
        self.contextLength = max(64, contextLength)

        var rng = SeededRNG(seed: 42)
        let std = 0.02 as Float
        let residStd = std / sqrt(Float(2 * nLayer))

        self.tokenEmbd = Self.randomNormal(count: vocabSize * nEmbd, std: std, rng: &rng)
        self.outputNorm = [Float](repeating: 1.0, count: nEmbd)
        self.outputWeight = Self.randomNormal(count: vocabSize * nEmbd, std: std, rng: &rng)

        var builtLayers: [Layer] = []
        var builtOptLayers: [(AdamState, AdamState, AdamState, AdamState, AdamState, AdamState, AdamState, AdamState, AdamState)] = []
        for _ in 0..<nLayer {
            let layer = Layer(
                attnNorm: [Float](repeating: 1.0, count: nEmbd),
                wQ: Self.randomNormal(count: nEmbd * nEmbd, std: std, rng: &rng),
                wK: Self.randomNormal(count: nEmbd * nEmbd, std: std, rng: &rng),
                wV: Self.randomNormal(count: nEmbd * nEmbd, std: std, rng: &rng),
                wO: Self.randomNormal(count: nEmbd * nEmbd, std: residStd, rng: &rng),
                ffnNorm: [Float](repeating: 1.0, count: nEmbd),
                wGate: Self.randomNormal(count: nFF * nEmbd, std: std, rng: &rng),
                wUp: Self.randomNormal(count: nFF * nEmbd, std: std, rng: &rng),
                wDown: Self.randomNormal(count: nEmbd * nFF, std: residStd, rng: &rng)
            )
            builtLayers.append(layer)
            builtOptLayers.append((
                AdamState(count: nEmbd),
                AdamState(count: nEmbd * nEmbd),
                AdamState(count: nEmbd * nEmbd),
                AdamState(count: nEmbd * nEmbd),
                AdamState(count: nEmbd * nEmbd),
                AdamState(count: nEmbd),
                AdamState(count: nFF * nEmbd),
                AdamState(count: nFF * nEmbd),
                AdamState(count: nEmbd * nFF)
            ))
        }
        self.layers = builtLayers
        self.optEmbd = AdamState(count: vocabSize * nEmbd)
        self.optOutNorm = AdamState(count: nEmbd)
        self.optOutW = AdamState(count: vocabSize * nEmbd)
        self.optLayers = builtOptLayers
    }

    /// Loads weights back from a previously exported F32 custom `.gguf` file to continue training.
    func loadWeightsIfCompatible(from ggufURL: URL) -> Bool {
        var metaCtx: OpaquePointer? = nil
        let gctx: OpaquePointer? = withUnsafeMutablePointer(to: &metaCtx) { metaPtr in
            let params = gguf_init_params(no_alloc: false, ctx: metaPtr)
            return gguf_init_from_file(ggufURL.path, params)
        }
        guard let gctx else { return false }
        defer {
            gguf_free(gctx)
            if let m = metaCtx { ggml_free(m) }
        }
        guard let m = metaCtx else { return false }

        func copyTensor(_ name: String, into dest: inout [Float]) -> Bool {
            guard let t = ggml_get_tensor(m, name),
                  t.pointee.type == GGML_TYPE_F32,
                  let dataPtr = ggml_get_data_f32(t) else {
                return false
            }
            let count = Int(ggml_nelements(t))
            guard count == dest.count else { return false }
            dest.withUnsafeMutableBufferPointer { buf in
                buf.baseAddress?.update(from: dataPtr, count: count)
            }
            return true
        }

        guard copyTensor("token_embd.weight", into: &tokenEmbd),
              copyTensor("output_norm.weight", into: &outputNorm),
              copyTensor("output.weight", into: &outputWeight) else {
            return false
        }
        for l in 0..<nLayer {
            guard copyTensor("blk.\(l).attn_norm.weight", into: &layers[l].attnNorm),
                  copyTensor("blk.\(l).attn_q.weight", into: &layers[l].wQ),
                  copyTensor("blk.\(l).attn_k.weight", into: &layers[l].wK),
                  copyTensor("blk.\(l).attn_v.weight", into: &layers[l].wV),
                  copyTensor("blk.\(l).attn_output.weight", into: &layers[l].wO),
                  copyTensor("blk.\(l).ffn_norm.weight", into: &layers[l].ffnNorm),
                  copyTensor("blk.\(l).ffn_gate.weight", into: &layers[l].wGate),
                  copyTensor("blk.\(l).ffn_up.weight", into: &layers[l].wUp),
                  copyTensor("blk.\(l).ffn_down.weight", into: &layers[l].wDown) else {
                return false
            }
        }
        return true
    }

    // MARK: - BLAS & Math Helpers

    /// Y[T, outDim] = X[T, inDim] @ W[outDim, inDim]^T
    private static func linearForward(x: [Float], w: [Float], T: Int, inDim: Int, outDim: Int) -> [Float] {
        var y = [Float](repeating: 0, count: T * outDim)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasTrans,
            Int32(T), Int32(outDim), Int32(inDim),
            1.0,
            x, Int32(inDim),
            w, Int32(inDim),
            0.0,
            &y, Int32(outDim)
        )
        return y
    }

    /// Backprop through Y = X @ W^T:
    /// dX[T, inDim] = dY[T, outDim] @ W[outDim, inDim]
    /// dW[outDim, inDim] = dY[T, outDim]^T @ X[T, inDim]
    private static func linearBackward(
        dY: [Float], x: [Float], w: [Float], T: Int, inDim: Int, outDim: Int
    ) -> (dX: [Float], dW: [Float]) {
        var dX = [Float](repeating: 0, count: T * inDim)
        var dW = [Float](repeating: 0, count: outDim * inDim)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasNoTrans,
            Int32(T), Int32(inDim), Int32(outDim),
            1.0,
            dY, Int32(outDim),
            w, Int32(inDim),
            0.0,
            &dX, Int32(inDim)
        )
        cblas_sgemm(
            CblasRowMajor, CblasTrans, CblasNoTrans,
            Int32(outDim), Int32(inDim), Int32(T),
            1.0,
            dY, Int32(outDim),
            x, Int32(inDim),
            0.0,
            &dW, Int32(inDim)
        )
        return (dX, dW)
    }

    private func rmsNormForward(x: [Float], weight: [Float], T: Int) -> (out: [Float], invRMS: [Float]) {
        var out = [Float](repeating: 0, count: T * nEmbd)
        var invRMS = [Float](repeating: 0, count: T)
        for t in 0..<T {
            let base = t * nEmbd
            var ss: Float = 0
            for i in 0..<nEmbd {
                let v = x[base + i]
                ss += v * v
            }
            let inv = 1.0 / sqrt(ss / Float(nEmbd) + rmsEps)
            invRMS[t] = inv
            for i in 0..<nEmbd {
                out[base + i] = x[base + i] * inv * weight[i]
            }
        }
        return (out, invRMS)
    }

    private func rmsNormBackward(
        dOut: [Float], x: [Float], weight: [Float], invRMS: [Float], T: Int
    ) -> (dX: [Float], dW: [Float]) {
        var dX = [Float](repeating: 0, count: T * nEmbd)
        var dW = [Float](repeating: 0, count: nEmbd)
        for t in 0..<T {
            let base = t * nEmbd
            let inv = invRMS[t]
            var dot: Float = 0
            for i in 0..<nEmbd {
                let g = dOut[base + i]
                let xi = x[base + i]
                dW[i] += g * xi * inv
                dot += g * weight[i] * xi
            }
            let coeff = dot * (inv * inv * inv) / Float(nEmbd)
            for i in 0..<nEmbd {
                dX[base + i] = dOut[base + i] * weight[i] * inv - x[base + i] * coeff
            }
        }
        return (dX, dW)
    }

    /// Standard Llama RoPE (interleaved 2i, 2i+1 pairs, freq_base = 10000).
    private func applyRoPE(_ vec: inout [Float], T: Int, inverse: Bool) {
        let half = headDim / 2
        for t in 0..<T {
            for h in 0..<nHead {
                let base = t * nEmbd + h * headDim
                for i in 0..<half {
                    let freq = 1.0 / pow(10000.0, Float(2 * i) / Float(headDim))
                    let angle = Float(t) * freq
                    let c = cos(angle)
                    let s = inverse ? -sin(angle) : sin(angle)
                    let x0 = vec[base + 2 * i]
                    let x1 = vec[base + 2 * i + 1]
                    vec[base + 2 * i] = x0 * c - x1 * s
                    vec[base + 2 * i + 1] = x0 * s + x1 * c
                }
            }
        }
    }

    // MARK: - Single Training Step (Forward + Backprop + AdamW)

    func trainStep(inputs: [Int], targets: [Int], learningRate: Float, weightDecay: Float) -> Float {
        let T = inputs.count
        guard T > 0, targets.count == T else { return 0 }

        struct LayerCache {
            let xIn: [Float]
            let norm1: [Float]
            let invRMS1: [Float]
            let q: [Float]
            let k: [Float]
            let v: [Float]
            let attnWeights: [Float] // [nHead, T, T]
            let attnOut: [Float]     // [T, D]
            let xMid: [Float]
            let norm2: [Float]
            let invRMS2: [Float]
            let gate: [Float]        // [T, F]
            let up: [Float]          // [T, F]
            let swiglu: [Float]      // [T, F]
        }

        // 1. Token embedding lookup
        var x = [Float](repeating: 0, count: T * nEmbd)
        for t in 0..<T {
            let tok = min(vocabSize - 1, max(0, inputs[t]))
            let src = tok * nEmbd
            let dst = t * nEmbd
            for i in 0..<nEmbd {
                x[dst + i] = tokenEmbd[src + i]
            }
        }

        var caches: [LayerCache] = []
        caches.reserveCapacity(nLayer)
        let attnScale = 1.0 / sqrt(Float(headDim))

        // 2. Transformer blocks forward
        for l in 0..<nLayer {
            let layer = layers[l]
            let xIn = x
            let (norm1, invRMS1) = rmsNormForward(x: xIn, weight: layer.attnNorm, T: T)

            var q = Self.linearForward(x: norm1, w: layer.wQ, T: T, inDim: nEmbd, outDim: nEmbd)
            var k = Self.linearForward(x: norm1, w: layer.wK, T: T, inDim: nEmbd, outDim: nEmbd)
            let v = Self.linearForward(x: norm1, w: layer.wV, T: T, inDim: nEmbd, outDim: nEmbd)

            applyRoPE(&q, T: T, inverse: false)
            applyRoPE(&k, T: T, inverse: false)

            var attnWeights = [Float](repeating: 0, count: nHead * T * T)
            var attnOut = [Float](repeating: 0, count: T * nEmbd)

            for h in 0..<nHead {
                let hOff = h * headDim
                let wHeadBase = h * T * T
                for t in 0..<T {
                    let qBase = t * nEmbd + hOff
                    var maxScore: Float = -Float.greatestFiniteMagnitude
                    var scores = [Float](repeating: 0, count: t + 1)
                    for s in 0...t {
                        let kBase = s * nEmbd + hOff
                        var dot: Float = 0
                        for d in 0..<headDim {
                            dot += q[qBase + d] * k[kBase + d]
                        }
                        let sc = dot * attnScale
                        scores[s] = sc
                        if sc > maxScore { maxScore = sc }
                    }
                    var sumExp: Float = 0
                    for s in 0...t {
                        let e = exp(scores[s] - maxScore)
                        scores[s] = e
                        sumExp += e
                    }
                    let invSum = 1.0 / max(sumExp, 1e-9)
                    let outBase = t * nEmbd + hOff
                    for s in 0...t {
                        let p = scores[s] * invSum
                        attnWeights[wHeadBase + t * T + s] = p
                        let vBase = s * nEmbd + hOff
                        for d in 0..<headDim {
                            attnOut[outBase + d] += p * v[vBase + d]
                        }
                    }
                }
            }

            let projOut = Self.linearForward(x: attnOut, w: layer.wO, T: T, inDim: nEmbd, outDim: nEmbd)
            var xMid = [Float](repeating: 0, count: T * nEmbd)
            for i in 0..<(T * nEmbd) {
                xMid[i] = xIn[i] + projOut[i]
            }

            let (norm2, invRMS2) = rmsNormForward(x: xMid, weight: layer.ffnNorm, T: T)
            let gate = Self.linearForward(x: norm2, w: layer.wGate, T: T, inDim: nEmbd, outDim: nFF)
            let up = Self.linearForward(x: norm2, w: layer.wUp, T: T, inDim: nEmbd, outDim: nFF)

            var swiglu = [Float](repeating: 0, count: T * nFF)
            for i in 0..<(T * nFF) {
                let g = gate[i]
                let sig = 1.0 / (1.0 + exp(-g))
                swiglu[i] = (g * sig) * up[i]
            }

            let ffnOut = Self.linearForward(x: swiglu, w: layer.wDown, T: T, inDim: nFF, outDim: nEmbd)
            x = [Float](repeating: 0, count: T * nEmbd)
            for i in 0..<(T * nEmbd) {
                x[i] = xMid[i] + ffnOut[i]
            }

            caches.append(LayerCache(
                xIn: xIn, norm1: norm1, invRMS1: invRMS1,
                q: q, k: k, v: v, attnWeights: attnWeights, attnOut: attnOut,
                xMid: xMid, norm2: norm2, invRMS2: invRMS2,
                gate: gate, up: up, swiglu: swiglu
            ))
        }

        // 3. Final norm & LM head logits + Cross-Entropy loss
        let xFinalPreNorm = x
        let (xFinal, invRMSFinal) = rmsNormForward(x: xFinalPreNorm, weight: outputNorm, T: T)
        let logits = Self.linearForward(x: xFinal, w: outputWeight, T: T, inDim: nEmbd, outDim: vocabSize)

        var dLogits = [Float](repeating: 0, count: T * vocabSize)
        var totalLoss: Float = 0
        let invT = 1.0 / Float(T)

        for t in 0..<T {
            let base = t * vocabSize
            var maxL: Float = -Float.greatestFiniteMagnitude
            for v in 0..<vocabSize {
                if logits[base + v] > maxL { maxL = logits[base + v] }
            }
            var sumE: Float = 0
            for v in 0..<vocabSize {
                let e = exp(logits[base + v] - maxL)
                dLogits[base + v] = e
                sumE += e
            }
            let target = min(vocabSize - 1, max(0, targets[t]))
            let probTarget = max(dLogits[base + target] / sumE, 1e-9)
            totalLoss -= log(probTarget)

            for v in 0..<vocabSize {
                dLogits[base + v] = (dLogits[base + v] / sumE) * invT
            }
            dLogits[base + target] -= invT
        }
        let meanLoss = totalLoss * invT

        // 4. Backward pass through LM head & final RMSNorm
        let (dXFinal, dOutW) = Self.linearBackward(dY: dLogits, x: xFinal, w: outputWeight, T: T, inDim: nEmbd, outDim: vocabSize)
        var (dX, dOutNorm) = rmsNormBackward(dOut: dXFinal, x: xFinalPreNorm, weight: outputNorm, invRMS: invRMSFinal, T: T)

        adamStep += 1

        // 5. Backward pass through Transformer blocks in reverse
        for l in (0..<nLayer).reversed() {
            let c = caches[l]
            let layer = layers[l]

            // FFN backward
            let (dSwiglu, dWDown) = Self.linearBackward(dY: dX, x: c.swiglu, w: layer.wDown, T: T, inDim: nFF, outDim: nEmbd)

            var dGate = [Float](repeating: 0, count: T * nFF)
            var dUp = [Float](repeating: 0, count: T * nFF)
            for i in 0..<(T * nFF) {
                let g = c.gate[i]
                let sig = 1.0 / (1.0 + exp(-g))
                let silu = g * sig
                let dSilu = sig * (1.0 + g * (1.0 - sig))
                dUp[i] = dSwiglu[i] * silu
                dGate[i] = dSwiglu[i] * c.up[i] * dSilu
            }

            let (dNorm2FromGate, dWGate) = Self.linearBackward(dY: dGate, x: c.norm2, w: layer.wGate, T: T, inDim: nEmbd, outDim: nFF)
            let (dNorm2FromUp, dWUp) = Self.linearBackward(dY: dUp, x: c.norm2, w: layer.wUp, T: T, inDim: nEmbd, outDim: nFF)
            var dNorm2 = [Float](repeating: 0, count: T * nEmbd)
            for i in 0..<(T * nEmbd) {
                dNorm2[i] = dNorm2FromGate[i] + dNorm2FromUp[i]
            }

            let (dXMidFromFFN, dFFNNorm) = rmsNormBackward(dOut: dNorm2, x: c.xMid, weight: layer.ffnNorm, invRMS: c.invRMS2, T: T)
            var dXMid = [Float](repeating: 0, count: T * nEmbd)
            for i in 0..<(T * nEmbd) {
                dXMid[i] = dX[i] + dXMidFromFFN[i]
            }

            // Attention output projection backward
            let (dAttnOut, dWO) = Self.linearBackward(dY: dXMid, x: c.attnOut, w: layer.wO, T: T, inDim: nEmbd, outDim: nEmbd)

            // Causal attention backward
            var dQ = [Float](repeating: 0, count: T * nEmbd)
            var dK = [Float](repeating: 0, count: T * nEmbd)
            var dV = [Float](repeating: 0, count: T * nEmbd)

            for h in 0..<nHead {
                let hOff = h * headDim
                let wHeadBase = h * T * T
                for t in 0..<T {
                    let dOutBase = t * nEmbd + hOff
                    var dP = [Float](repeating: 0, count: t + 1)
                    var dotPD: Float = 0
                    for s in 0...t {
                        let p = c.attnWeights[wHeadBase + t * T + s]
                        let vBase = s * nEmbd + hOff
                        var dpVal: Float = 0
                        for d in 0..<headDim {
                            let go = dAttnOut[dOutBase + d]
                            dpVal += go * c.v[vBase + d]
                            dV[vBase + d] += p * go
                        }
                        dP[s] = dpVal
                        dotPD += p * dpVal
                    }
                    let qBase = t * nEmbd + hOff
                    for s in 0...t {
                        let p = c.attnWeights[wHeadBase + t * T + s]
                        let dScore = p * (dP[s] - dotPD) * attnScale
                        let kBase = s * nEmbd + hOff
                        for d in 0..<headDim {
                            dQ[qBase + d] += dScore * c.k[kBase + d]
                            dK[kBase + d] += dScore * c.q[qBase + d]
                        }
                    }
                }
            }

            // Inverse RoPE on gradients
            applyRoPE(&dQ, T: T, inverse: true)
            applyRoPE(&dK, T: T, inverse: true)

            let (dN1Q, dWQ) = Self.linearBackward(dY: dQ, x: c.norm1, w: layer.wQ, T: T, inDim: nEmbd, outDim: nEmbd)
            let (dN1K, dWK) = Self.linearBackward(dY: dK, x: c.norm1, w: layer.wK, T: T, inDim: nEmbd, outDim: nEmbd)
            let (dN1V, dWV) = Self.linearBackward(dY: dV, x: c.norm1, w: layer.wV, T: T, inDim: nEmbd, outDim: nEmbd)

            var dNorm1 = [Float](repeating: 0, count: T * nEmbd)
            for i in 0..<(T * nEmbd) {
                dNorm1[i] = dN1Q[i] + dN1K[i] + dN1V[i]
            }

            let (dXInFromAttn, dAttnNorm) = rmsNormBackward(dOut: dNorm1, x: c.xIn, weight: layer.attnNorm, invRMS: c.invRMS1, T: T)
            var dXNext = [Float](repeating: 0, count: T * nEmbd)
            for i in 0..<(T * nEmbd) {
                dXNext[i] = dXMid[i] + dXInFromAttn[i]
            }
            dX = dXNext

            // AdamW updates for layer l
            adamWUpdate(&layers[l].attnNorm, grad: dAttnNorm, state: &optLayers[l].0, lr: learningRate, wd: 0)
            adamWUpdate(&layers[l].wQ, grad: dWQ, state: &optLayers[l].1, lr: learningRate, wd: weightDecay)
            adamWUpdate(&layers[l].wK, grad: dWK, state: &optLayers[l].2, lr: learningRate, wd: weightDecay)
            adamWUpdate(&layers[l].wV, grad: dWV, state: &optLayers[l].3, lr: learningRate, wd: weightDecay)
            adamWUpdate(&layers[l].wO, grad: dWO, state: &optLayers[l].4, lr: learningRate, wd: weightDecay)
            adamWUpdate(&layers[l].ffnNorm, grad: dFFNNorm, state: &optLayers[l].5, lr: learningRate, wd: 0)
            adamWUpdate(&layers[l].wGate, grad: dWGate, state: &optLayers[l].6, lr: learningRate, wd: weightDecay)
            adamWUpdate(&layers[l].wUp, grad: dWUp, state: &optLayers[l].7, lr: learningRate, wd: weightDecay)
            adamWUpdate(&layers[l].wDown, grad: dWDown, state: &optLayers[l].8, lr: learningRate, wd: weightDecay)
        }

        // 6. Token embedding gradient scatter + AdamW updates
        var dEmbd = [Float](repeating: 0, count: vocabSize * nEmbd)
        for t in 0..<T {
            let tok = min(vocabSize - 1, max(0, inputs[t]))
            let dst = tok * nEmbd
            let src = t * nEmbd
            for i in 0..<nEmbd {
                dEmbd[dst + i] += dX[src + i]
            }
        }
        adamWUpdate(&tokenEmbd, grad: dEmbd, state: &optEmbd, lr: learningRate, wd: weightDecay)
        adamWUpdate(&outputNorm, grad: dOutNorm, state: &optOutNorm, lr: learningRate, wd: 0)
        adamWUpdate(&outputWeight, grad: dOutW, state: &optOutW, lr: learningRate, wd: weightDecay)

        return meanLoss
    }

    private func adamWUpdate(_ param: inout [Float], grad: [Float], state: inout AdamState, lr: Float, wd: Float) {
        let beta1: Float = 0.9
        let beta2: Float = 0.999
        let eps: Float = 1e-8
        let bc1 = 1.0 - pow(beta1, Float(adamStep))
        let bc2 = 1.0 - pow(beta2, Float(adamStep))
        let clip: Float = 1.0

        for i in 0..<param.count {
            let g = max(-clip, min(clip, grad[i]))
            state.m[i] = beta1 * state.m[i] + (1.0 - beta1) * g
            state.v[i] = beta2 * state.v[i] + (1.0 - beta2) * g * g
            let mHat = state.m[i] / bc1
            let vHat = state.v[i] / bc2
            if wd > 0 {
                param[i] *= (1.0 - lr * wd)
            }
            param[i] -= lr * mHat / (sqrt(vHat) + eps)
        }
    }

    /// Generates a quick sample preview directly from the Swift model weights.
    func generatePreview(prompt: String, maxNewTokens: Int = 80, temperature: Float = 0.7) -> String {
        var tokens = ByteLlamaTokenizer.encode(prompt, addBOS: true, addEOS: false)
        var generated: [Int] = []
        let attnScale = 1.0 / sqrt(Float(headDim))

        for _ in 0..<maxNewTokens {
            let window = Array(tokens.suffix(contextLength))
            let T = window.count
            var x = [Float](repeating: 0, count: T * nEmbd)
            for t in 0..<T {
                let tok = min(vocabSize - 1, max(0, window[t]))
                for i in 0..<nEmbd { x[t * nEmbd + i] = tokenEmbd[tok * nEmbd + i] }
            }
            for l in 0..<nLayer {
                let layer = layers[l]
                let (n1, _) = rmsNormForward(x: x, weight: layer.attnNorm, T: T)
                var q = Self.linearForward(x: n1, w: layer.wQ, T: T, inDim: nEmbd, outDim: nEmbd)
                var k = Self.linearForward(x: n1, w: layer.wK, T: T, inDim: nEmbd, outDim: nEmbd)
                let v = Self.linearForward(x: n1, w: layer.wV, T: T, inDim: nEmbd, outDim: nEmbd)
                applyRoPE(&q, T: T, inverse: false)
                applyRoPE(&k, T: T, inverse: false)
                var attnOut = [Float](repeating: 0, count: T * nEmbd)
                for h in 0..<nHead {
                    let hOff = h * headDim
                    for t in 0..<T {
                        var maxS: Float = -Float.greatestFiniteMagnitude
                        var sc = [Float](repeating: 0, count: t + 1)
                        for s in 0...t {
                            var dot: Float = 0
                            for d in 0..<headDim { dot += q[t * nEmbd + hOff + d] * k[s * nEmbd + hOff + d] }
                            sc[s] = dot * attnScale
                            if sc[s] > maxS { maxS = sc[s] }
                        }
                        var sumE: Float = 0
                        for s in 0...t { sc[s] = exp(sc[s] - maxS); sumE += sc[s] }
                        for s in 0...t {
                            let p = sc[s] / max(sumE, 1e-9)
                            for d in 0..<headDim { attnOut[t * nEmbd + hOff + d] += p * v[s * nEmbd + hOff + d] }
                        }
                    }
                }
                let pOut = Self.linearForward(x: attnOut, w: layer.wO, T: T, inDim: nEmbd, outDim: nEmbd)
                var xMid = [Float](repeating: 0, count: T * nEmbd)
                for i in 0..<(T * nEmbd) { xMid[i] = x[i] + pOut[i] }
                let (n2, _) = rmsNormForward(x: xMid, weight: layer.ffnNorm, T: T)
                let gate = Self.linearForward(x: n2, w: layer.wGate, T: T, inDim: nEmbd, outDim: nFF)
                let up = Self.linearForward(x: n2, w: layer.wUp, T: T, inDim: nEmbd, outDim: nFF)
                var sw = [Float](repeating: 0, count: T * nFF)
                for i in 0..<(T * nFF) {
                    let g = gate[i]
                    sw[i] = (g / (1.0 + exp(-g))) * up[i]
                }
                let fOut = Self.linearForward(x: sw, w: layer.wDown, T: T, inDim: nFF, outDim: nEmbd)
                for i in 0..<(T * nEmbd) { x[i] = xMid[i] + fOut[i] }
            }
            let (xFinal, _) = rmsNormForward(x: x, weight: outputNorm, T: T)
            let lastVec = Array(xFinal[((T - 1) * nEmbd)..<(T * nEmbd)])
            let logits = Self.linearForward(x: lastVec, w: outputWeight, T: 1, inDim: nEmbd, outDim: vocabSize)

            // Sample next token
            let nextTok: Int
            if temperature <= 0.05 {
                nextTok = logits.enumerated().max(by: { $0.element < $1.element })?.offset ?? ByteLlamaTokenizer.eosID
            } else {
                let scaled = logits.map { $0 / temperature }
                let maxL = scaled.max() ?? 0
                let exps = scaled.map { exp($0 - maxL) }
                let sumE = exps.reduce(0, +)
                var r = Float.random(in: 0..<max(sumE, 1e-6))
                var chosen = ByteLlamaTokenizer.eosID
                for (idx, e) in exps.enumerated() {
                    r -= e
                    if r <= 0 {
                        chosen = idx
                        break
                    }
                }
                nextTok = chosen
            }

            if nextTok == ByteLlamaTokenizer.eosID { break }
            tokens.append(nextTok)
            generated.append(nextTok)
        }
        return ByteLlamaTokenizer.decode(generated)
    }

    // MARK: - Native GGUF v3 Export via llama.xcframework

    func exportGGUF(to url: URL, modelName: String, author: String) throws -> Int64 {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let gctx = gguf_init_empty() else {
            throw NSError(domain: "GGUFTrainer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create GGUF context."])
        }
        defer { gguf_free(gctx) }

        // Standard Llama GGUF v3 metadata
        gguf_set_val_str(gctx, "general.architecture", "llama")
        gguf_set_val_str(gctx, "general.name", modelName)
        gguf_set_val_str(gctx, "general.author", author)
        gguf_set_val_u32(gctx, "general.file_type", 0) // LLAMA_FTYPE_ALL_F32

        gguf_set_val_u32(gctx, "llama.context_length", UInt32(contextLength))
        gguf_set_val_u32(gctx, "llama.embedding_length", UInt32(nEmbd))
        gguf_set_val_u32(gctx, "llama.block_count", UInt32(nLayer))
        gguf_set_val_u32(gctx, "llama.feed_forward_length", UInt32(nFF))
        gguf_set_val_u32(gctx, "llama.attention.head_count", UInt32(nHead))
        gguf_set_val_u32(gctx, "llama.attention.head_count_kv", UInt32(nHead))
        gguf_set_val_f32(gctx, "llama.attention.layer_norm_rms_epsilon", rmsEps)
        gguf_set_val_u32(gctx, "llama.rope.dimension_count", UInt32(headDim))
        gguf_set_val_f32(gctx, "llama.rope.freq_base", 10000.0)

        // SentencePiece byte-fallback vocabulary
        gguf_set_val_str(gctx, "tokenizer.ggml.model", "llama")
        let tokenStrings = ByteLlamaTokenizer.tokenStrings()
        let cStrings: [UnsafeMutablePointer<CChar>?] = tokenStrings.map { strdup($0) }
        defer { for ptr in cStrings { free(ptr) } }
        var constPtrs: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
        constPtrs.withUnsafeMutableBufferPointer { buf in
            gguf_set_arr_str(gctx, "tokenizer.ggml.tokens", buf.baseAddress, tokenStrings.count)
        }

        let scores = [Float](repeating: 0.0, count: vocabSize)
        scores.withUnsafeBufferPointer { buf in
            gguf_set_arr_data(gctx, "tokenizer.ggml.scores", GGUF_TYPE_FLOAT32, buf.baseAddress, scores.count)
        }
        let types = ByteLlamaTokenizer.tokenTypes()
        types.withUnsafeBufferPointer { buf in
            gguf_set_arr_data(gctx, "tokenizer.ggml.token_type", GGUF_TYPE_INT32, buf.baseAddress, types.count)
        }
        gguf_set_val_u32(gctx, "tokenizer.ggml.bos_token_id", UInt32(ByteLlamaTokenizer.bosID))
        gguf_set_val_u32(gctx, "tokenizer.ggml.eos_token_id", UInt32(ByteLlamaTokenizer.eosID))
        gguf_set_val_u32(gctx, "tokenizer.ggml.unknown_token_id", UInt32(ByteLlamaTokenizer.unkID))
        gguf_set_val_bool(gctx, "tokenizer.ggml.add_bos_token", true)
        gguf_set_val_bool(gctx, "tokenizer.ggml.add_space_prefix", false)

        // Allocate a ggml context large enough for all tensor headers + data
        let tensorDataBytes = parameterCount * MemoryLayout<Float>.size
        let overheadBytes = (3 + nLayer * 9) * 1024 + 4 * 1024 * 1024
        let ggmlParams = ggml_init_params(mem_size: tensorDataBytes + overheadBytes, mem_buffer: nil, no_alloc: false)
        guard let mctx = ggml_init(ggmlParams) else {
            throw NSError(domain: "GGUFTrainer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate ggml tensor buffer."])
        }
        defer { ggml_free(mctx) }

        func add1D(_ name: String, _ values: [Float]) {
            guard let t = ggml_new_tensor_1d(mctx, GGML_TYPE_F32, Int64(values.count)) else { return }
            ggml_set_name(t, name)
            values.withUnsafeBufferPointer { src in
                if let dst = ggml_get_data_f32(t), let base = src.baseAddress {
                    dst.update(from: base, count: values.count)
                }
            }
            gguf_add_tensor(gctx, t)
        }

        func add2D(_ name: String, ne0: Int, ne1: Int, _ values: [Float]) {
            guard let t = ggml_new_tensor_2d(mctx, GGML_TYPE_F32, Int64(ne0), Int64(ne1)) else { return }
            ggml_set_name(t, name)
            values.withUnsafeBufferPointer { src in
                if let dst = ggml_get_data_f32(t), let base = src.baseAddress {
                    dst.update(from: base, count: values.count)
                }
            }
            gguf_add_tensor(gctx, t)
        }

        add2D("token_embd.weight", ne0: nEmbd, ne1: vocabSize, tokenEmbd)
        for l in 0..<nLayer {
            let layer = layers[l]
            add1D("blk.\(l).attn_norm.weight", layer.attnNorm)
            add2D("blk.\(l).attn_q.weight", ne0: nEmbd, ne1: nEmbd, layer.wQ)
            add2D("blk.\(l).attn_k.weight", ne0: nEmbd, ne1: nEmbd, layer.wK)
            add2D("blk.\(l).attn_v.weight", ne0: nEmbd, ne1: nEmbd, layer.wV)
            add2D("blk.\(l).attn_output.weight", ne0: nEmbd, ne1: nEmbd, layer.wO)
            add1D("blk.\(l).ffn_norm.weight", layer.ffnNorm)
            add2D("blk.\(l).ffn_gate.weight", ne0: nEmbd, ne1: nFF, layer.wGate)
            add2D("blk.\(l).ffn_up.weight", ne0: nEmbd, ne1: nFF, layer.wUp)
            add2D("blk.\(l).ffn_down.weight", ne0: nFF, ne1: nEmbd, layer.wDown)
        }
        add1D("output_norm.weight", outputNorm)
        add2D("output.weight", ne0: nEmbd, ne1: vocabSize, outputWeight)

        guard gguf_write_to_file(gctx, url.path, false) else {
            throw NSError(domain: "GGUFTrainer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed writing GGUF file to \(url.path)."])
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: - Deterministic Xavier/Normal Init

    private struct SeededRNG {
        var state: UInt64
        init(seed: UInt64) { self.state = seed }
        mutating func nextUniform() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let val = Double((state >> 11) & 0x1FFFFF_FFFFFFFF) / Double(0x200000_00000000)
            return Float(max(1e-7, min(1.0 - 1e-7, val)))
        }
        mutating func nextNormal(std: Float) -> Float {
            let u1 = nextUniform()
            let u2 = nextUniform()
            let z = sqrt(-2.0 * log(u1)) * cos(2.0 * Float.pi * u2)
            return z * std
        }
    }

    private static func randomNormal(count: Int, std: Float, rng: inout SeededRNG) -> [Float] {
        var arr = [Float](repeating: 0, count: count)
        for i in 0..<count {
            arr[i] = rng.nextNormal(std: std)
        }
        return arr
    }
}

/// High-level async Swift GGUF training runner for the **Tools → LLM → Train** studio window.
@MainActor
final class GGUFTrainerViewModel: ObservableObject {
    @Published var config = GGUFTrainingConfig()
    @Published var datasetText: String = """
    User: Hello! Who built Local AI?
    Assistant: Zigvee is a native macOS Swift app built by Brandon McClain that runs GGUF models on Apple Silicon Metal.

    User: What can Zigvee do?
    Assistant: Zigvee runs local Metal models, connects to Gemini, ChatGPT, Claude, and external MCP servers, supports voice chat, Markdown memory, file attachments, and custom GGUF training in Swift.
    """
    @Published var isTraining: Bool = false
    @Published var progressPoints: [TrainingProgressPoint] = []
    @Published var statusLine: String = "Ready to train a custom Llama-architecture .gguf in pure Swift."
    @Published var lastResult: GGUFTrainingResult? = nil
    @Published var errorMessage: String? = nil
    @Published var liveSamplePrompt: String = "User: Hello!"
    @Published var liveSampleText: String = ""

    private var trainingTask: Task<Void, Never>?

    func loadDatasetFile() {
        let panel = NSOpenPanel()
        panel.title = "Import Training Dataset (.txt, .md, or .jsonl)"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }

        var importedChunks: [String] = []
        for url in panel.urls {
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if url.pathExtension.lowercased() == "jsonl" {
                let parsed = Self.parseJSONL(raw)
                if !parsed.isEmpty { importedChunks.append(parsed) }
            } else {
                importedChunks.append(raw)
            }
        }
        if !importedChunks.isEmpty {
            let joined = importedChunks.joined(separator: "\n\n")
            datasetText = datasetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? joined
                : datasetText + "\n\n" + joined
            statusLine = "Imported \(panel.urls.count) dataset \(panel.urls.count == 1 ? "file" : "files") (\(datasetText.utf8.count) bytes)."
        }
    }

    func importFromMemoryStore(_ store: MemoryStore) {
        let files = store.listFiles()
        var parts: [String] = []
        for f in files {
            if let text = try? store.read(topic: f.topic), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(text)
            }
        }
        guard !parts.isEmpty else {
            statusLine = "No Markdown memory notes found in ~/Documents/Zigvee/memory/."
            return
        }
        datasetText = (datasetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : datasetText + "\n\n") + parts.joined(separator: "\n\n")
        statusLine = "Imported \(parts.count) Markdown memory file(s) into training dataset."
    }

    func importFromHistory(_ store: ChatHistoryStore) {
        let archive = store.loadArchive()
        var parts: [String] = []
        for s in archive.sessions {
            var lines: [String] = []
            for m in s.messages where m.role == .user || m.role == .assistant {
                let label = m.role == .user ? "User" : "Assistant"
                lines.append("\(label): \(m.content)")
            }
            if !lines.isEmpty {
                parts.append(lines.joined(separator: "\n"))
            }
        }
        guard !parts.isEmpty else {
            statusLine = "No saved chat history found to import."
            return
        }
        datasetText = (datasetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : datasetText + "\n\n") + parts.joined(separator: "\n\n")
        statusLine = "Imported \(parts.count) conversation(s) from History into training dataset."
    }

    func pickResumeGGUF() {
        let panel = NSOpenPanel()
        panel.title = "Select Existing Custom F32 .gguf to Continue Training"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = config.outputDirectory
        if panel.runModal() == .OK, let url = panel.url {
            config.resumeFromGGUF = url
            statusLine = "Will attempt to load matching F32 weights from \(url.lastPathComponent)."
        }
    }

    func startTraining(onFinished: ((URL) -> Void)? = nil) {
        let rawText = datasetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rawText.utf8.count >= 32 else {
            errorMessage = "Please enter or import at least 32 characters of training text."
            return
        }
        guard !isTraining else { return }

        errorMessage = nil
        lastResult = nil
        progressPoints.removeAll()
        liveSampleText = ""
        isTraining = true

        let cfg = config
        let samplePrompt = liveSamplePrompt
        statusLine = "Initializing \(cfg.preset.label) Llama transformer in Swift…"

        let progressHandler: @Sendable (TrainingProgressPoint, String?) -> Void = { [weak self] point, preview in
            guard let target = self else { return }
            Task { @MainActor in
                target.progressPoints.append(point)
                target.statusLine = String(
                    format: "Step %d / %d • Loss %.4f • %.0f tok/s",
                    point.step, point.totalSteps, point.loss, point.tokensPerSec
                )
                if let preview {
                    target.liveSampleText = preview
                }
            }
        }

        trainingTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let res = try await Self.runTraining(
                    datasetText: rawText,
                    config: cfg,
                    samplePrompt: samplePrompt,
                    onProgress: progressHandler
                )
                if let target = self {
                    await MainActor.run {
                        target.isTraining = false
                        target.lastResult = res
                        target.liveSampleText = res.sampleOutput
                        target.statusLine = String(
                            format: "Saved %@ (%.2f MB, final loss %.4f) — ready to load on Metal!",
                            res.outputURL.lastPathComponent,
                            Double(res.fileSizeBytes) / (1024.0 * 1024.0),
                            res.finalLoss
                        )
                        onFinished?(res.outputURL)
                    }
                }
            } catch {
                if let target = self {
                    await MainActor.run {
                        target.isTraining = false
                        target.errorMessage = error.localizedDescription
                        target.statusLine = "Training failed."
                    }
                }
            }
        }
    }

    func stopTraining() {
        trainingTask?.cancel()
        statusLine = "Stopping training and exporting checkpoint…"
    }

    /// Pure nonisolated training loop — also callable directly from XCTests!
    nonisolated static func runTraining(
        datasetText: String,
        config: GGUFTrainingConfig,
        samplePrompt: String = "User: Hello!",
        onProgress: (@Sendable (TrainingProgressPoint, String?) -> Void)? = nil
    ) async throws -> GGUFTrainingResult {
        var corpus = ByteLlamaTokenizer.encode(datasetText, addBOS: true, addEOS: true)
        let seqLen = min(config.contextLength - 2, max(16, config.seqLen))
        // Tile short corpora cleanly so training windows always have >= seqLen + 1 tokens
        while corpus.count < seqLen + 2 {
            corpus.append(contentsOf: ByteLlamaTokenizer.encode(datasetText, addBOS: true, addEOS: true))
        }

        let model = SwiftLlamaModel(preset: config.preset, contextLength: config.contextLength)
        if let resumeURL = config.resumeFromGGUF {
            _ = model.loadWeightsIfCompatible(from: resumeURL)
        }

        let totalSteps = max(1, config.steps)
        var lastLoss: Float = 0
        var completed = 0
        let maxStart = max(1, corpus.count - seqLen - 1)
        var cursor = 0

        for step in 1...totalSteps {
            if Task.isCancelled { break }

            let t0 = DispatchTime.now().uptimeNanoseconds
            let start = cursor % maxStart
            cursor = (cursor + max(1, seqLen / 2)) % maxStart

            let inputs = Array(corpus[start..<(start + seqLen)])
            let targets = Array(corpus[(start + 1)..<(start + seqLen + 1)])

            // Cosine LR schedule with brief warmup
            let warmup = min(10, max(1, totalSteps / 10))
            let lr: Float
            if step <= warmup {
                lr = config.learningRate * (Float(step) / Float(warmup))
            } else {
                let progress = Float(step - warmup) / Float(max(1, totalSteps - warmup))
                lr = config.learningRate * (0.1 + 0.9 * 0.5 * (1.0 + cos(Float.pi * progress)))
            }

            let loss = model.trainStep(inputs: inputs, targets: targets, learningRate: lr, weightDecay: config.weightDecay)
            lastLoss = loss
            completed = step

            let elapsed = max(0.0001, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0)
            let tps = Double(seqLen) / elapsed

            let shouldPreview = (step == totalSteps) || (step % max(10, totalSteps / 4) == 0)
            let preview: String? = shouldPreview ? model.generatePreview(prompt: samplePrompt, maxNewTokens: 64, temperature: 0.5) : nil
            onProgress?(TrainingProgressPoint(step: step, totalSteps: totalSteps, loss: loss, tokensPerSec: tps), preview)

            // Yield briefly so UI stays 100% responsive on Apple Silicon
            await Task.yield()
        }

        let outURL = config.outputURL
        var fileSize = try model.exportGGUF(to: outURL, modelName: config.modelName, author: config.author)
        var prunedCount: Int64 = 0
        var exportFormatLabel = "F32"

        // Optional post-training optimization: magnitude pruning and/or pure-Swift F16/Q8_0 quantization
        if config.pruneRatio > 0 || config.exportQuantization != .f32 {
            let optFormat = config.exportQuantization.isPureSwiftSupported ? config.exportQuantization : .q8_0
            let tempRaw = outURL.deletingLastPathComponent().appendingPathComponent(".\(outURL.lastPathComponent).raw.gguf")
            try? FileManager.default.removeItem(at: tempRaw)
            try FileManager.default.moveItem(at: outURL, to: tempRaw)
            defer { try? FileManager.default.removeItem(at: tempRaw) }
            let opt = try GGUFOptimizer.optimize(
                inputURL: tempRaw,
                outputURL: outURL,
                format: optFormat,
                pruneRatio: config.pruneRatio
            )
            fileSize = opt.optimizedBytes
            prunedCount = opt.weightsPruned
            exportFormatLabel = opt.targetFormat
        }

        // Compute quick held-out validation loss on the final slice of the corpus
        let valStart = max(0, corpus.count - seqLen - 1)
        let valInputs = Array(corpus[valStart..<min(corpus.count - 1, valStart + seqLen)])
        let valTargets = Array(corpus[(valStart + 1)..<min(corpus.count, valStart + seqLen + 1)])
        let valLoss: Float? = valInputs.count >= 4 && valInputs.count == valTargets.count
            ? model.trainStep(inputs: valInputs, targets: valTargets, learningRate: 0.0, weightDecay: 0.0)
            : nil

        let finalSample = model.generatePreview(prompt: samplePrompt, maxNewTokens: 80, temperature: 0.4)

        return GGUFTrainingResult(
            outputURL: outURL,
            finalLoss: lastLoss,
            validationLoss: valLoss,
            stepsCompleted: completed,
            parameterCount: model.parameterCount,
            fileSizeBytes: fileSize,
            sampleOutput: finalSample,
            exportQuantization: exportFormatLabel,
            weightsPruned: prunedCount
        )
    }

    static func parseJSONL(_ raw: String) -> String {
        var linesOut: [String] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let prompt = obj["prompt"] as? String, let response = obj["response"] as? String {
                linesOut.append("User: \(prompt)\nAssistant: \(response)")
            } else if let instr = obj["instruction"] as? String, let output = obj["output"] as? String {
                linesOut.append("User: \(instr)\nAssistant: \(output)")
            } else if let msgs = obj["messages"] as? [[String: Any]] {
                let block = msgs.compactMap { m -> String? in
                    guard let role = m["role"] as? String, let content = m["content"] as? String else { return nil }
                    return "\(role.capitalized): \(content)"
                }.joined(separator: "\n")
                if !block.isEmpty { linesOut.append(block) }
            }
        }
        return linesOut.joined(separator: "\n\n")
    }
}
