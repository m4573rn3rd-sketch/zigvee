// DesktopTrainer.swift — trains a tiny Llama-architecture model on the CPU and exports it as GGUF v3, for the desktop GUI.
//
// Portable port of ZigveeGUI/GGUFTrainer.swift. Same architecture, byte tokenizer, schedule and tensor names; the Mac file
// uses Accelerate (BLAS) and llama.xcframework for the matrix products and the GGUF file, this one does both in plain Swift.
import Dispatch
import Foundation

struct DesktopTrainingConfig {
    var modelName = "my-custom-llama"
    var preset = "tiny"
    var contextLength = 256
    var seqLen = 64
    var steps = 120
    var learningRate: Float = 0.003
    var weightDecay: Float = 0.01
    var pruneRatio: Float = 0.0
    var exportQuantization: ModelQuantizationFormat = .f32
    var samplePrompt = "User: Hello!"

    static let presets: [String: (embd: Int, heads: Int, layers: Int, ff: Int)] = [
        "micro": (64, 2, 2, 192), "tiny": (128, 4, 2, 384), "small": (256, 4, 4, 768)
    ]
}

/// `<unk>`=0, `<s>`=1, `</s>`=2, bytes 0x00...0xFF = 3...258 — llama.cpp's byte-fallback vocabulary.
enum DesktopByteTokenizer {
    static let bos = 1, eos = 2, offset = 3, vocabSize = 259

    static func encode(_ text: String, bos addBOS: Bool = true, eos addEOS: Bool = false) -> [Int] {
        (addBOS ? [bos] : []) + text.utf8.map { offset + Int($0) } + (addEOS ? [eos] : [])
    }
    static func decode(_ ids: [Int]) -> String {
        String(decoding: ids.compactMap { $0 >= offset && $0 < vocabSize ? UInt8($0 - offset) : nil }, as: UTF8.self)
    }
    static var tokens: [String] { ["<unk>", "<s>", "</s>"] + (0..<256).map { String(format: "<0x%02X>", $0) } }
    static var types: [Int32] { [2, 3, 3] + [Int32](repeating: 6, count: 256) }
}

/// Dense matrix products used by the trainer (row-major), spread over the CPU cores when the work is big enough.
enum TrainerMath {
    private static func rows(_ count: Int, work: Int, _ body: (Int) -> Void) {
        if work < 200_000 || count < 2 {
            for row in 0..<count { body(row) }
        } else {
            DispatchQueue.concurrentPerform(iterations: count, execute: body)
        }
    }

    @inline(__always)
    private static func dot(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ n: Int) -> Float {
        var sum = SIMD8<Float>.zero
        var i = 0
        let ra = UnsafeRawPointer(a), rb = UnsafeRawPointer(b)
        while i + 8 <= n {
            sum += ra.loadUnaligned(fromByteOffset: i * 4, as: SIMD8<Float>.self) * rb.loadUnaligned(fromByteOffset: i * 4, as: SIMD8<Float>.self)
            i += 8
        }
        var total = sum.sum()
        while i < n { total += a[i] * b[i]; i += 1 }
        return total
    }

    @inline(__always)
    private static func axpy(_ scale: Float, _ x: UnsafePointer<Float>, _ y: UnsafeMutablePointer<Float>, _ n: Int) {
        for i in 0..<n { y[i] += scale * x[i] }
    }

    /// Y[T, out] = X[T, in] · W[out, in]ᵀ
    static func forward(x: [Float], w: [Float], T: Int, inDim: Int, outDim: Int) -> [Float] {
        var y = [Float](repeating: 0, count: T * outDim)
        x.withUnsafeBufferPointer { xb in w.withUnsafeBufferPointer { wb in y.withUnsafeMutableBufferPointer { yb in
            let xp = xb.baseAddress!, wp = wb.baseAddress!, yp = yb.baseAddress!
            rows(T, work: T * inDim * outDim) { t in
                for o in 0..<outDim { yp[t * outDim + o] = dot(xp + t * inDim, wp + o * inDim, inDim) }
            }
        } } }
        return y
    }

    /// dX[T, in] = dY[T, out] · W[out, in];  dW[out, in] = dY[T, out]ᵀ · X[T, in]
    static func backward(dY: [Float], x: [Float], w: [Float], T: Int, inDim: Int, outDim: Int) -> (dX: [Float], dW: [Float]) {
        var dX = [Float](repeating: 0, count: T * inDim)
        var dW = [Float](repeating: 0, count: outDim * inDim)
        dY.withUnsafeBufferPointer { gb in x.withUnsafeBufferPointer { xb in w.withUnsafeBufferPointer { wb in
            dX.withUnsafeMutableBufferPointer { dxb in dW.withUnsafeMutableBufferPointer { dwb in
                let g = gb.baseAddress!, xp = xb.baseAddress!, wp = wb.baseAddress!, dxp = dxb.baseAddress!, dwp = dwb.baseAddress!
                rows(T, work: T * inDim * outDim) { t in
                    guard t < T else { return }
                    for o in 0..<outDim { axpy(g[t * outDim + o], wp + o * inDim, dxp + t * inDim, inDim) }
                }
                rows(outDim, work: T * inDim * outDim) { o in
                    guard o < outDim else { return }
                    for t in 0..<T { axpy(g[t * outDim + o], xp + t * inDim, dwp + o * inDim, inDim) }
                }
            } }
        } } }
        return (dX, dW)
    }
}

final class DesktopLlamaModel {
    /// One weight tensor with its AdamW moments.
    struct Parameter {
        var value: [Float]
        var m: [Float]
        var v: [Float]
        let shape: [Int] // GGUF order: ne0 (row length) first
        init(_ value: [Float], _ shape: [Int]) {
            self.value = value
            self.shape = shape
            m = [Float](repeating: 0, count: value.count)
            v = m
        }
    }
    struct Layer { var attnNorm, q, k, v, o, ffnNorm, gate, up, down: Parameter }

    let D: Int, heads: Int, headDim: Int, F: Int, V = DesktopByteTokenizer.vocabSize
    let contextLength: Int
    let eps: Float = 1e-5
    var embedding: Parameter
    var layers: [Layer]
    var outputNorm: Parameter
    var output: Parameter
    private var step = 0

    var parameterCount: Int { tensors().reduce(0) { $0 + $1.parameter.value.count } }

    init(preset: String, contextLength: Int) {
        let size = DesktopTrainingConfig.presets[preset] ?? (128, 4, 2, 384)
        D = size.embd; heads = size.heads; headDim = size.embd / size.heads; F = size.ff
        self.contextLength = max(64, contextLength)
        var state: UInt64 = 42
        func uniform() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(max(1e-7, min(1.0 - 1e-7, Double(state >> 11) / Double(1 << 53))))
        }
        func normal(_ ne0: Int, _ ne1: Int, _ std: Float) -> Parameter {
            Parameter((0..<ne0 * ne1).map { _ in Float((-2.0 * log(uniform())).squareRoot() * cos(2.0 * Float.pi * uniform())) * std }, [ne0, ne1])
        }
        func ones(_ n: Int) -> Parameter { Parameter([Float](repeating: 1, count: n), [n]) }
        let std: Float = 0.02, residual = std / Float(2 * size.layers).squareRoot()
        let D = size.embd, F = size.ff
        embedding = normal(D, DesktopByteTokenizer.vocabSize, std)
        output = normal(D, DesktopByteTokenizer.vocabSize, std)
        outputNorm = ones(D)
        layers = (0..<size.layers).map { _ in
            Layer(attnNorm: ones(D), q: normal(D, D, std), k: normal(D, D, std), v: normal(D, D, std), o: normal(D, D, residual),
                  ffnNorm: ones(D), gate: normal(D, F, std), up: normal(D, F, std), down: normal(F, D, residual))
        }
    }

    // MARK: Math

    private func normForward(_ x: [Float], _ weight: [Float], _ T: Int) -> (out: [Float], inverse: [Float]) {
        var out = [Float](repeating: 0, count: T * D)
        var inverse = [Float](repeating: 0, count: T)
        for t in 0..<T {
            var sum: Float = 0
            for i in 0..<D { sum += x[t * D + i] * x[t * D + i] }
            let inv = 1 / (sum / Float(D) + eps).squareRoot()
            inverse[t] = inv
            for i in 0..<D { out[t * D + i] = x[t * D + i] * inv * weight[i] }
        }
        return (out, inverse)
    }

    private func normBackward(_ dOut: [Float], _ x: [Float], _ weight: [Float], _ inverse: [Float], _ T: Int) -> (dX: [Float], dW: [Float]) {
        var dX = [Float](repeating: 0, count: T * D)
        var dW = [Float](repeating: 0, count: D)
        for t in 0..<T {
            let inv = inverse[t]
            var dot: Float = 0
            for i in 0..<D {
                let g = dOut[t * D + i], xi = x[t * D + i]
                dW[i] += g * xi * inv
                dot += g * weight[i] * xi
            }
            let scale = dot * inv * inv * inv / Float(D)
            for i in 0..<D { dX[t * D + i] = dOut[t * D + i] * weight[i] * inv - x[t * D + i] * scale }
        }
        return (dX, dW)
    }

    /// Llama RoPE on interleaved pairs, base 10000. `inverse` rotates gradients back.
    private func rope(_ vector: inout [Float], _ T: Int, inverse: Bool) {
        for i in 0..<headDim / 2 {
            let frequency = 1 / pow(10000, Float(2 * i) / Float(headDim))
            for t in 0..<T {
                let c = cos(Float(t) * frequency), s = inverse ? -sin(Float(t) * frequency) : sin(Float(t) * frequency)
                for h in 0..<heads {
                    let at = t * D + h * headDim + 2 * i
                    let a = vector[at], b = vector[at + 1]
                    vector[at] = a * c - b * s
                    vector[at + 1] = a * s + b * c
                }
            }
        }
    }

    private struct Cache {
        var xIn, norm1, inv1, q, k, v, attention, attnOut, xMid, norm2, inv2, gate, up, swiglu: [Float]
    }

    private func layerForward(_ x: [Float], _ layer: Layer, _ T: Int) -> (out: [Float], cache: Cache) {
        let (norm1, inv1) = normForward(x, layer.attnNorm.value, T)
        var q = TrainerMath.forward(x: norm1, w: layer.q.value, T: T, inDim: D, outDim: D)
        var k = TrainerMath.forward(x: norm1, w: layer.k.value, T: T, inDim: D, outDim: D)
        let v = TrainerMath.forward(x: norm1, w: layer.v.value, T: T, inDim: D, outDim: D)
        rope(&q, T, inverse: false)
        rope(&k, T, inverse: false)
        var attention = [Float](repeating: 0, count: heads * T * T)
        var attnOut = [Float](repeating: 0, count: T * D)
        let scale = 1 / Float(headDim).squareRoot()
        var scores = [Float](repeating: 0, count: T)
        for h in 0..<heads {
            for t in 0..<T {
                let at = t * D + h * headDim
                var top = -Float.greatestFiniteMagnitude
                for s in 0...t {
                    var dot: Float = 0
                    for d in 0..<headDim { dot += q[at + d] * k[s * D + h * headDim + d] }
                    scores[s] = dot * scale
                    top = max(top, scores[s])
                }
                var sum: Float = 0
                for s in 0...t { scores[s] = exp(scores[s] - top); sum += scores[s] }
                for s in 0...t {
                    let p = scores[s] / max(sum, 1e-9)
                    attention[h * T * T + t * T + s] = p
                    for d in 0..<headDim { attnOut[at + d] += p * v[s * D + h * headDim + d] }
                }
            }
        }
        var xMid = TrainerMath.forward(x: attnOut, w: layer.o.value, T: T, inDim: D, outDim: D)
        for i in xMid.indices { xMid[i] += x[i] }
        let (norm2, inv2) = normForward(xMid, layer.ffnNorm.value, T)
        let gate = TrainerMath.forward(x: norm2, w: layer.gate.value, T: T, inDim: D, outDim: F)
        let up = TrainerMath.forward(x: norm2, w: layer.up.value, T: T, inDim: D, outDim: F)
        var swiglu = gate
        for i in swiglu.indices { swiglu[i] = gate[i] / (1 + exp(-gate[i])) * up[i] }
        var out = TrainerMath.forward(x: swiglu, w: layer.down.value, T: T, inDim: F, outDim: D)
        for i in out.indices { out[i] += xMid[i] }
        return (out, Cache(xIn: x, norm1: norm1, inv1: inv1, q: q, k: k, v: v, attention: attention, attnOut: attnOut, xMid: xMid,
                           norm2: norm2, inv2: inv2, gate: gate, up: up, swiglu: swiglu))
    }

    private func embed(_ tokens: [Int]) -> [Float] {
        var x = [Float]()
        x.reserveCapacity(tokens.count * D)
        for token in tokens {
            let row = max(0, min(V - 1, token)) * D
            x += embedding.value[row..<row + D]
        }
        return x
    }

    /// Mean cross-entropy loss without updating anything.
    func loss(inputs: [Int], targets: [Int]) -> Float {
        var x = embed(inputs)
        for layer in layers { x = layerForward(x, layer, inputs.count).out }
        return softmaxLoss(normForward(x, outputNorm.value, inputs.count).out, targets).loss
    }

    private func softmaxLoss(_ x: [Float], _ targets: [Int]) -> (loss: Float, gradient: [Float]) {
        let T = targets.count
        var logits = TrainerMath.forward(x: x, w: output.value, T: T, inDim: D, outDim: V)
        var total: Float = 0
        for t in 0..<T {
            let row = t * V
            var top = -Float.greatestFiniteMagnitude
            for i in 0..<V { top = max(top, logits[row + i]) }
            var sum: Float = 0
            for i in 0..<V { logits[row + i] = exp(logits[row + i] - top); sum += logits[row + i] }
            let target = max(0, min(V - 1, targets[t]))
            total -= log(max(logits[row + target] / sum, 1e-9))
            for i in 0..<V { logits[row + i] /= sum * Float(T) }
            logits[row + target] -= 1 / Float(T)
        }
        return (total / Float(T), logits)
    }

    /// Forward pass, backpropagation and gradients for every tensor (same order as `tensors()`).
    func gradients(inputs: [Int], targets: [Int]) -> (loss: Float, gradients: [[Float]]) {
        let T = inputs.count
        var x = embed(inputs)
        var caches: [Cache] = []
        for layer in layers {
            let result = layerForward(x, layer, T)
            caches.append(result.cache)
            x = result.out
        }
        let (final, inverse) = normForward(x, outputNorm.value, T)
        let (loss, dLogits) = softmaxLoss(final, targets)
        let (dFinal, dOutput) = TrainerMath.backward(dY: dLogits, x: final, w: output.value, T: T, inDim: D, outDim: V)
        var (dX, dOutputNorm) = normBackward(dFinal, x, outputNorm.value, inverse, T)

        var perLayer: [[[Float]]] = []
        let scale = 1 / Float(headDim).squareRoot()
        for index in layers.indices.reversed() {
            let c = caches[index], layer = layers[index]
            let (dSwiglu, dDown) = TrainerMath.backward(dY: dX, x: c.swiglu, w: layer.down.value, T: T, inDim: F, outDim: D)
            var dGate = dSwiglu, dUp = dSwiglu
            for i in dSwiglu.indices {
                let g = c.gate[i], sigmoid = 1 / (1 + exp(-g))
                dUp[i] = dSwiglu[i] * g * sigmoid
                dGate[i] = dSwiglu[i] * c.up[i] * sigmoid * (1 + g * (1 - sigmoid))
            }
            var (dNorm2, gGate) = TrainerMath.backward(dY: dGate, x: c.norm2, w: layer.gate.value, T: T, inDim: D, outDim: F)
            let (fromUp, gUp) = TrainerMath.backward(dY: dUp, x: c.norm2, w: layer.up.value, T: T, inDim: D, outDim: F)
            for i in dNorm2.indices { dNorm2[i] += fromUp[i] }
            var (dMid, gFFNNorm) = normBackward(dNorm2, c.xMid, layer.ffnNorm.value, c.inv2, T)
            for i in dMid.indices { dMid[i] += dX[i] }

            let (dAttn, gO) = TrainerMath.backward(dY: dMid, x: c.attnOut, w: layer.o.value, T: T, inDim: D, outDim: D)
            var dQ = [Float](repeating: 0, count: T * D), dK = dQ, dV = dQ
            var dP = [Float](repeating: 0, count: T)
            for h in 0..<heads {
                for t in 0..<T {
                    let at = t * D + h * headDim
                    var mean: Float = 0
                    for s in 0...t {
                        let p = c.attention[h * T * T + t * T + s], from = s * D + h * headDim
                        var value: Float = 0
                        for d in 0..<headDim {
                            value += dAttn[at + d] * c.v[from + d]
                            dV[from + d] += p * dAttn[at + d]
                        }
                        dP[s] = value
                        mean += p * value
                    }
                    for s in 0...t {
                        let dScore = c.attention[h * T * T + t * T + s] * (dP[s] - mean) * scale, from = s * D + h * headDim
                        for d in 0..<headDim {
                            dQ[at + d] += dScore * c.k[from + d]
                            dK[from + d] += dScore * c.q[at + d]
                        }
                    }
                }
            }
            rope(&dQ, T, inverse: true)
            rope(&dK, T, inverse: true)
            var (dNorm1, gQ) = TrainerMath.backward(dY: dQ, x: c.norm1, w: layer.q.value, T: T, inDim: D, outDim: D)
            let (fromK, gK) = TrainerMath.backward(dY: dK, x: c.norm1, w: layer.k.value, T: T, inDim: D, outDim: D)
            let (fromV, gV) = TrainerMath.backward(dY: dV, x: c.norm1, w: layer.v.value, T: T, inDim: D, outDim: D)
            for i in dNorm1.indices { dNorm1[i] += fromK[i] + fromV[i] }
            let (dIn, gAttnNorm) = normBackward(dNorm1, c.xIn, layer.attnNorm.value, c.inv1, T)
            for i in dX.indices { dX[i] = dMid[i] + dIn[i] }
            perLayer.append([gAttnNorm, gQ, gK, gV, gO, gFFNNorm, gGate, gUp, dDown])
        }

        var dEmbedding = [Float](repeating: 0, count: V * D)
        for t in 0..<T {
            let row = max(0, min(V - 1, inputs[t])) * D
            for i in 0..<D { dEmbedding[row + i] += dX[t * D + i] }
        }
        return (loss, [dEmbedding] + perLayer.reversed().flatMap { $0 } + [dOutputNorm, dOutput])
    }

    func trainStep(inputs: [Int], targets: [Int], learningRate: Float, weightDecay: Float) -> Float {
        let (loss, grads) = gradients(inputs: inputs, targets: targets)
        step += 1
        let correction1 = 1 - pow(0.9, Float(step)), correction2 = 1 - pow(0.999, Float(step))
        func update(_ p: inout Parameter, _ grad: [Float]) {
            let decay = p.shape.count > 1 ? 1 - learningRate * weightDecay : 1 // norms are not decayed
            for i in grad.indices {
                let g = max(-1, min(1, grad[i]))
                p.m[i] = 0.9 * p.m[i] + 0.1 * g
                p.v[i] = 0.999 * p.v[i] + 0.001 * g * g
                p.value[i] = p.value[i] * decay - learningRate * (p.m[i] / correction1) / ((p.v[i] / correction2).squareRoot() + 1e-8)
            }
        }
        update(&embedding, grads[0])
        for l in layers.indices {
            for (offset, path) in Self.layerPaths.enumerated() { update(&layers[l][keyPath: path.key], grads[1 + l * 9 + offset]) }
        }
        update(&outputNorm, grads[grads.count - 2])
        update(&output, grads[grads.count - 1])
        return loss
    }

    func sample(prompt: String, maxTokens: Int, temperature: Float) -> String {
        var tokens = DesktopByteTokenizer.encode(prompt)
        var generated: [Int] = []
        for _ in 0..<maxTokens {
            let window = Array(tokens.suffix(contextLength))
            var x = embed(window)
            for layer in layers { x = layerForward(x, layer, window.count).out }
            let last = Array(normForward(x, outputNorm.value, window.count).out.suffix(D))
            let logits = TrainerMath.forward(x: last, w: output.value, T: 1, inDim: D, outDim: V)
            let top = logits.max() ?? 0
            let weights = logits.map { exp(($0 - top) / max(0.05, temperature)) }
            var pick = Float.random(in: 0..<max(weights.reduce(0, +), 1e-6))
            let next = weights.firstIndex { pick -= $0; return pick <= 0 } ?? DesktopByteTokenizer.eos
            if next == DesktopByteTokenizer.eos { break }
            tokens.append(next)
            generated.append(next)
        }
        return DesktopByteTokenizer.decode(generated)
    }

    // MARK: GGUF

    private static let layerPaths: [(key: WritableKeyPath<Layer, Parameter>, name: String)] = [
        (\.attnNorm, "attn_norm"), (\.q, "attn_q"), (\.k, "attn_k"), (\.v, "attn_v"), (\.o, "attn_output"),
        (\.ffnNorm, "ffn_norm"), (\.gate, "ffn_gate"), (\.up, "ffn_up"), (\.down, "ffn_down")
    ]

    func tensors() -> [(name: String, parameter: Parameter)] {
        var list = [("token_embd.weight", embedding)]
        for (l, layer) in layers.enumerated() {
            for path in Self.layerPaths { list.append(("blk.\(l).\(path.name).weight", layer[keyPath: path.key])) }
        }
        return list + [("output_norm.weight", outputNorm), ("output.weight", output)]
    }

    func ggufData(name: String, author: String) -> Data {
        var file = GGUFWriter()
        file.string("general.architecture", "llama")
        file.string("general.name", name)
        file.string("general.author", author)
        file.uint32("general.file_type", 0)
        file.uint32("llama.context_length", contextLength)
        file.uint32("llama.embedding_length", D)
        file.uint32("llama.block_count", layers.count)
        file.uint32("llama.feed_forward_length", F)
        file.uint32("llama.attention.head_count", heads)
        file.uint32("llama.attention.head_count_kv", heads)
        file.float32("llama.attention.layer_norm_rms_epsilon", eps)
        file.uint32("llama.rope.dimension_count", headDim)
        file.float32("llama.rope.freq_base", 10000)
        file.string("tokenizer.ggml.model", "llama")
        file.strings("tokenizer.ggml.tokens", DesktopByteTokenizer.tokens)
        file.floats("tokenizer.ggml.scores", [Float](repeating: 0, count: V))
        file.int32s("tokenizer.ggml.token_type", DesktopByteTokenizer.types)
        file.uint32("tokenizer.ggml.bos_token_id", DesktopByteTokenizer.bos)
        file.uint32("tokenizer.ggml.eos_token_id", DesktopByteTokenizer.eos)
        file.uint32("tokenizer.ggml.unknown_token_id", 0)
        file.bool("tokenizer.ggml.add_bos_token", true)
        file.bool("tokenizer.ggml.add_space_prefix", false)
        return file.data(tensors: tensors().map { ($0.name, $0.parameter.shape, $0.parameter.value) })
    }

    /// Continues from a model this trainer exported earlier. False (nothing changed) when sizes or names do not match.
    func load(gguf: Data) -> Bool {
        guard let stored = GGUFReader.float32Tensors(gguf) else { return false }
        for (name, parameter) in tensors() where stored[name]?.count != parameter.value.count { return false }
        embedding.value = stored["token_embd.weight"]!
        for l in layers.indices {
            for path in Self.layerPaths { layers[l][keyPath: path.key].value = stored["blk.\(l).\(path.name).weight"]! }
        }
        outputNorm.value = stored["output_norm.weight"]!
        output.value = stored["output.weight"]!
        return true
    }
}

/// Minimal GGUF v3 writer: metadata plus F32 tensors, 32-byte aligned.
struct GGUFWriter {
    private var metadata = Data()
    private var count = 0

    private static func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private static func text(_ value: String) -> Data { le(UInt64(value.utf8.count)) + Data(value.utf8) }
    private mutating func add(_ key: String, _ type: UInt32, _ value: Data) {
        metadata += Self.text(key) + Self.le(type) + value
        count += 1
    }
    mutating func uint32(_ key: String, _ value: Int) { add(key, 4, Self.le(UInt32(value))) }
    mutating func float32(_ key: String, _ value: Float) { add(key, 6, Self.le(value.bitPattern)) }
    mutating func bool(_ key: String, _ value: Bool) { add(key, 7, Data([value ? 1 : 0])) }
    mutating func string(_ key: String, _ value: String) { add(key, 8, Self.text(value)) }
    mutating func strings(_ key: String, _ values: [String]) {
        add(key, 9, values.reduce(into: Self.le(UInt32(8)) + Self.le(UInt64(values.count))) { $0 += Self.text($1) })
    }
    mutating func floats(_ key: String, _ values: [Float]) {
        add(key, 9, values.reduce(into: Self.le(UInt32(6)) + Self.le(UInt64(values.count))) { $0 += Self.le($1.bitPattern) })
    }
    mutating func int32s(_ key: String, _ values: [Int32]) {
        add(key, 9, values.reduce(into: Self.le(UInt32(5)) + Self.le(UInt64(values.count))) { $0 += Self.le($1) })
    }

    func data(tensors: [(name: String, shape: [Int], values: [Float])]) -> Data {
        func padding(_ size: Int) -> Int { (32 - size % 32) % 32 }
        var out = Data("GGUF".utf8) + Self.le(UInt32(3)) + Self.le(UInt64(tensors.count)) + Self.le(UInt64(count)) + metadata
        var offset = 0
        for tensor in tensors {
            out += Self.text(tensor.name) + Self.le(UInt32(tensor.shape.count))
            for dimension in tensor.shape { out += Self.le(UInt64(dimension)) }
            out += Self.le(UInt32(0)) + Self.le(UInt64(offset)) // type 0 = F32
            offset += tensor.values.count * 4
            offset += padding(offset)
        }
        out += Data(count: padding(out.count))
        for tensor in tensors {
            tensor.values.withUnsafeBytes { out.append(contentsOf: $0) } // every supported platform is little-endian
            out += Data(count: padding(tensor.values.count * 4))
        }
        return out
    }
}

/// Reads the F32 tensors back out of a GGUF file (bounds-checked: the file may come from anywhere).
enum GGUFReader {
    static func float32Tensors(_ data: Data) -> [String: [Float]]? {
        let bytes = [UInt8](data)
        var at = 0
        var ok = true
        func number(_ size: Int) -> Int {
            guard ok, size <= bytes.count - at else { ok = false; return 0 }
            var value: UInt64 = 0
            for i in 0..<size { value |= UInt64(bytes[at + i]) << UInt64(8 * i) }
            at += size
            guard let result = Int(exactly: value) else { ok = false; return 0 }
            return result
        }
        func skip(_ size: Int) { if ok, size >= 0, size <= bytes.count - at { at += size } else { ok = false } }
        func text() -> String {
            let length = number(8)
            guard ok, length <= bytes.count - at else { ok = false; return "" }
            defer { at += length }
            return String(decoding: bytes[at..<at + length], as: UTF8.self)
        }
        let sizes = [0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8]
        func skipValue(_ type: Int) {
            if type == 8 { _ = text(); return }
            if type == 9 {
                let element = number(4), length = number(8)
                if let size = sizes[element], length <= bytes.count { skip(size * length); return }
                guard element == 8 else { ok = false; return }
                for _ in 0..<length where ok { _ = text() }
                return
            }
            guard let size = sizes[type] else { ok = false; return }
            skip(size)
        }
        guard bytes.starts(with: Array("GGUF".utf8)) else { return nil }
        at = 4
        guard (2...3).contains(number(4)) else { return nil }
        let tensorCount = number(8), metadataCount = number(8)
        guard ok, tensorCount < 10_000, metadataCount < 10_000 else { return nil }
        var alignment = 32
        for _ in 0..<metadataCount where ok {
            let key = text(), type = number(4)
            if key == "general.alignment", type == 4 { alignment = max(1, number(4)) } else { skipValue(type) }
        }
        var infos: [(name: String, count: Int, offset: Int)] = []
        for _ in 0..<tensorCount where ok {
            let name = text(), dimensions = number(4)
            guard dimensions <= 4 else { return nil }
            var count = 1
            for _ in 0..<dimensions {
                let (product, overflow) = count.multipliedReportingOverflow(by: number(8))
                if overflow { return nil }
                count = product
            }
            let type = number(4), offset = number(8)
            if type == 0 { infos.append((name, count, offset)) }
        }
        guard ok else { return nil }
        let start = (at + alignment - 1) / alignment * alignment
        var out: [String: [Float]] = [:]
        for info in infos {
            guard info.count <= bytes.count / 4, info.offset <= bytes.count, start + info.offset + info.count * 4 <= bytes.count else { return nil }
            out[info.name] = bytes.withUnsafeBytes { raw in
                (0..<info.count).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: start + info.offset + $0 * 4, as: UInt32.self))) }
            }
        }
        return out
    }
}

/// One background training run the window polls.
final class DesktopTrainingRun: @unchecked Sendable {
    private let lock = NSLock()
    private var losses: [Float] = []
    private var stopRequested = false
    private var state: [String: Any] = ["running": true, "status": "Preparing…"]

    func stop() { lock.lock(); stopRequested = true; lock.unlock() }
    private var shouldStop: Bool { lock.lock(); defer { lock.unlock() }; return stopRequested }
    private func update(_ change: (inout [String: Any]) -> Void) { lock.lock(); change(&state); lock.unlock() }

    var isRunning: Bool { (snapshot(since: .max)["running"] as? Bool) ?? false }

    func snapshot(since: Int) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var out = state
        out["losses"] = losses.dropFirst(max(0, min(losses.count, since))).map { Double($0) }
        out["step"] = losses.count
        return out
    }

    /// Trains and writes the model. Stop keeps what has been learned so far, as on the Mac.
    func run(dataset: String, config: DesktopTrainingConfig, resume: Data?, output: URL) {
        let model = DesktopLlamaModel(preset: config.preset, contextLength: config.contextLength)
        if let resume, !model.load(gguf: resume) {
            update { $0["running"] = false; $0["error"] = "That model cannot be continued: it was not made by this trainer with the same size preset." }
            return
        }
        let seqLen = min(config.contextLength - 2, max(16, config.seqLen))
        let once = DesktopByteTokenizer.encode(dataset, eos: true)
        var corpus = once
        while corpus.count < seqLen + 2 { corpus += once }
        let steps = max(1, config.steps), maxStart = max(1, corpus.count - seqLen - 1), warmup = min(10, max(1, steps / 10))
        let parameters = model.parameterCount
        update { $0["totalSteps"] = steps; $0["parameters"] = parameters }
        var cursor = 0
        for step in 1...steps {
            if shouldStop { break }
            let began = DispatchTime.now().uptimeNanoseconds
            let start = cursor
            cursor = (cursor + max(1, seqLen / 2)) % maxStart
            let rate = step <= warmup
                ? config.learningRate * Float(step) / Float(warmup)
                : config.learningRate * (0.1 + 0.45 * (1 + cos(Float.pi * Float(step - warmup) / Float(max(1, steps - warmup)))))
            let loss = model.trainStep(inputs: Array(corpus[start..<start + seqLen]), targets: Array(corpus[start + 1..<start + seqLen + 1]),
                                       learningRate: rate, weightDecay: config.weightDecay)
            let seconds = max(1e-4, Double(DispatchTime.now().uptimeNanoseconds - began) / 1e9)
            lock.lock()
            losses.append(loss)
            state["status"] = "Training"
            state["tokensPerSecond"] = Double(seqLen) / seconds
            lock.unlock()
            if step % max(10, steps / 4) == 0, step < steps {
                let sample = model.sample(prompt: config.samplePrompt, maxTokens: 64, temperature: 0.5)
                update { $0["sample"] = sample }
            }
        }
        do {
            update { $0["status"] = "Saving…" }
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = model.ggufData(name: config.modelName, author: AppMetadata.developerName)
            try data.write(to: output, options: .atomic)
            var finalBytes = data.count
            var prunedWeights: Int64 = 0
            var quantLabel = "F32"
            if config.pruneRatio > 0 || config.exportQuantization != .f32 {
                update { $0["status"] = "Optimizing (\(config.exportQuantization.llamaQuantizeArg))…" }
                let optFormat = config.exportQuantization.isPureSwiftSupported ? config.exportQuantization : .q8_0
                let tmpRaw = output.deletingLastPathComponent().appendingPathComponent(".\(output.lastPathComponent).raw.gguf")
                try? FileManager.default.removeItem(at: tmpRaw)
                try FileManager.default.moveItem(at: output, to: tmpRaw)
                defer { try? FileManager.default.removeItem(at: tmpRaw) }
                let opt = try GGUFOptimizer.optimize(inputURL: tmpRaw, outputURL: output, format: optFormat, pruneRatio: config.pruneRatio)
                finalBytes = Int(opt.optimizedBytes)
                prunedWeights = opt.weightsPruned
                quantLabel = opt.targetFormat
            }
            let sample = model.sample(prompt: config.samplePrompt, maxTokens: 80, temperature: 0.4)
            update {
                $0["sample"] = sample
                $0["file"] = output.lastPathComponent
                $0["bytes"] = finalBytes
                $0["quantization"] = quantLabel
                $0["weightsPruned"] = prunedWeights
                $0["status"] = "Saved"
                $0["running"] = false
            }
        } catch {
            update { $0["running"] = false; $0["error"] = "Could not save the model: \(error.localizedDescription)" }
        }
    }
}

extension DesktopApp {
    static func trainingText(fromJSONL raw: String) -> String {
        raw.components(separatedBy: .newlines).compactMap { line -> String? in
            guard let data = line.trimmingCharacters(in: .whitespaces).data(using: .utf8), let object = DesktopHTTP.object(data) else { return nil }
            if let prompt = object["prompt"] as? String, let response = object["response"] as? String { return "User: \(prompt)\nAssistant: \(response)" }
            if let prompt = object["instruction"] as? String, let response = object["output"] as? String { return "User: \(prompt)\nAssistant: \(response)" }
            let lines = ((object["messages"] as? [[String: Any]]) ?? []).compactMap { message -> String? in
                guard let role = message["role"] as? String, let content = message["content"] as? String else { return nil }
                return "\(role.capitalized): \(content)"
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func trainingText(source: String) -> String {
        if source == "memory" {
            return memoryStore.listFiles().compactMap { try? memoryStore.read(topic: $0.topic) }.joined(separator: "\n\n")
        }
        return listConversations().compactMap { summary -> String? in
            guard let id = summary["id"] as? String, let convo = loadConversation(id: id) else { return nil }
            let lines = ((convo["messages"] as? [[String: Any]]) ?? []).compactMap { message -> String? in
                guard let role = message["role"] as? String, role == "user" || role == "assistant",
                      let content = message["content"] as? String, !content.isEmpty else { return nil }
                return "\(role == "user" ? "User" : "Assistant"): \(content)"
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func startTraining(body: [String: Any]) throws -> String {
        let dataset = ((body["dataset"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard dataset.utf8.count >= 32 else { throw StudioError(message: "Enter or import at least 32 characters of training text.") }
        func number(_ key: String, _ fallback: Double, _ low: Double, _ high: Double) -> Double {
            max(low, min(high, Self.double(body[key] ?? fallback) ?? fallback))
        }
        var config = DesktopTrainingConfig()
        let name = StudioCatalog.sanitizeFileName((body["modelName"] as? String) ?? "", fallback: "my-custom-llama").replacingOccurrences(of: " ", with: "-")
        config.modelName = name
        if let preset = body["preset"] as? String, DesktopTrainingConfig.presets[preset] != nil { config.preset = preset }
        config.contextLength = Int(number("contextLength", 256, 64, 1024))
        config.seqLen = Int(number("seqLen", 64, 16, 256))
        config.steps = Int(number("steps", 120, 1, 5000))
        config.learningRate = Float(number("learningRate", 0.003, 0.00001, 0.05))
        config.pruneRatio = Float(number("pruneRatio", 0.0, 0.0, 0.5))
        if let qStr = (body["quantization"] as? String)?.lowercased(),
           let fmt = ModelQuantizationFormat(rawValue: qStr) {
            config.exportQuantization = fmt
        }
        if let prompt = body["samplePrompt"] as? String, !prompt.isEmpty { config.samplePrompt = String(prompt.prefix(200)) }

        let output = modelsDirectory.appendingPathComponent(name + ".gguf")
        let resumeName = (body["resume"] as? String) ?? ""
        var resume: Data?
        if !resumeName.isEmpty {
            guard !resumeName.contains("/"), !resumeName.contains("\\"), let data = try? Data(contentsOf: modelsDirectory.appendingPathComponent(resumeName)) else {
                throw StudioError(message: "Could not read \(resumeName).")
            }
            resume = data
        }
        if FileManager.default.fileExists(atPath: output.path), resumeName != name + ".gguf", (body["overwrite"] as? Bool) != true {
            throw StudioError(message: "\(name).gguf already exists. Pick another model name, or continue training that file.")
        }
        let run = DesktopTrainingRun()
        try services.locked {
            if services.trainer?.isRunning == true { throw StudioError(message: "A model is already training.") }
            services.trainer = run
        }
        let finalConfig = config, finalResume = resume
        DispatchQueue.global(qos: .utility).async { run.run(dataset: dataset, config: finalConfig, resume: finalResume, output: output) }
        return DesktopLauncher.nativePath(output)
    }

    func handleTrainer(method: String, segments: [String], query: [String: String], body: [String: Any]?,
                       reply: (Int, String, [String: Any]) -> Void) -> Bool {
        guard segments.count == 2, segments[0] == "trainer" else { return false }
        switch (method, segments[1]) {
        case ("GET", "status"):
            reply(200, "OK", services.locked { services.trainer }?.snapshot(since: Int(query["since"] ?? "0") ?? 0) ?? ["running": false, "step": 0, "losses": [Double]()])
        case ("GET", "dataset"):
            reply(200, "OK", ["text": String(trainingText(source: query["source"] ?? "chats").prefix(2_000_000))])
        case ("POST", "jsonl"):
            reply(200, "OK", ["text": Self.trainingText(fromJSONL: (body?["text"] as? String) ?? "")])
        case ("POST", "start"):
            do {
                reply(200, "OK", ["output": try startTraining(body: body ?? [:])])
            } catch {
                reply(400, "Bad Request", ["error": error.localizedDescription])
            }
        case ("POST", "stop"):
            services.locked { services.trainer }?.stop()
            reply(200, "OK", ["ok": true])
        default:
            return false
        }
        return true
    }

    // MARK: - Model Optimizer & SQLite FTS5 Local RAG Routes

    func handleOptimizerAndRAG(method: String, segments: [String], query: [String: String], body: [String: Any]?,
                               reply: (Int, String, [String: Any]) -> Void) -> Bool {
        guard segments.count >= 2 else { return false }
        let root = segments[0]
        let sub = segments[1]

        if root == "optimizer" {
            switch (method, sub) {
            case ("GET", "models"):
                let files = modelFiles(in: modelsDirectory, extensions: Self.llmExtensions)
                let formats = ModelQuantizationFormat.allCases.map { f -> [String: Any] in
                    ["id": f.rawValue, "name": f.displayName, "pureSwift": f.isPureSwiftSupported]
                }
                reply(200, "OK", [
                    "models": files,
                    "formats": formats,
                    "hasLlamaQuantize": GGUFOptimizer.findLlamaQuantizeBinary() != nil
                ])

            case ("POST", "inspect"):
                let rawPath = ((body?["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawPath.isEmpty else { reply(400, "Bad Request", ["error": "Missing model path."]); return true }
                let targetURL = rawPath.contains("/") || rawPath.contains("\\")
                    ? expandPath(rawPath)
                    : modelsDirectory.appendingPathComponent(rawPath)
                do {
                    let report = try GGUFInspector.inspect(url: targetURL)
                    reply(200, "OK", ["report": report.toJSON()])
                } catch {
                    reply(400, "Bad Request", ["error": error.localizedDescription])
                }

            case ("POST", "optimize"):
                let rawPath = ((body?["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let fmtStr = ((body?["format"] as? String) ?? "q8_0").lowercased()
                let prune = Float(max(0.0, min(0.5, Self.double(body?["pruneRatio"] ?? 0) ?? 0)))
                guard !rawPath.isEmpty, let format = ModelQuantizationFormat(rawValue: fmtStr) else {
                    reply(400, "Bad Request", ["error": "Provide valid model path and format (f16, q8_0, q4_k_m, q5_k_m, q3_k_m)."])
                    return true
                }
                let inputURL = rawPath.contains("/") || rawPath.contains("\\")
                    ? expandPath(rawPath)
                    : modelsDirectory.appendingPathComponent(rawPath)
                let outURL: URL? = ((body?["outputPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                    $0.isEmpty ? nil : expandPath($0)
                }
                do {
                    let result = try GGUFOptimizer.optimize(inputURL: inputURL, outputURL: outURL, format: format, pruneRatio: prune)
                    reply(200, "OK", ["result": result.toJSON()])
                } catch {
                    reply(400, "Bad Request", ["error": error.localizedDescription])
                }

            case ("GET", "benchmarks"):
                let items = (database?.listModelBenchmarks(limit: 50) ?? []).map { $0.toJSON() }
                reply(200, "OK", ["benchmarks": items])

            default:
                return false
            }
            return true
        }

        if root == "rag" {
            guard let db = database else {
                reply(500, "Internal Server Error", ["error": "zigvee.db is not available."])
                return true
            }
            switch (method, sub) {
            case ("GET", "stats"):
                let s = db.ragStats()
                reply(200, "OK", ["documents": s.documents, "chunks": s.chunks, "fts5Available": s.fts5Available])

            case ("POST", "index"):
                var folders: [URL] = []
                if let p = (body?["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                    folders.append(expandPath(p))
                }
                do {
                    let summary = try LocalRAG.rebuildIndex(database: db, folders: folders)
                    reply(200, "OK", ["summary": summary.toJSON()])
                } catch {
                    reply(400, "Bad Request", ["error": error.localizedDescription])
                }

            case ("GET", "search"):
                let q = (query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let src = (query["source"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = max(1, min(25, Int(query["limit"] ?? "10") ?? 10))
                let hits = LocalRAG.search(
                    query: q,
                    database: db,
                    sourceType: (src.isEmpty || src == "all") ? nil : src,
                    limit: limit
                )
                reply(200, "OK", ["query": q, "count": hits.count, "hits": hits.map { $0.toJSON() }])

            default:
                return false
            }
            return true
        }

        return false
    }
}
