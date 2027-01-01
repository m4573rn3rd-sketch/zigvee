// Copyright © 2026 Zigvee LLC — Brandon McClain (m3573rn3rd@gmail.com) — zigvee.com
// MIT License

import Foundation

// MARK: - 100% Swift Pure-Native Dense LLaMA Model Builder, From-Scratch Trainer & GGUF Exporter

struct ZigveeModelConfig: Equatable, Sendable {
    var embeddingLength: Int = 64
    var heads: Int = 4
    var headsKv: Int = 4
    var layers: Int = 4
    var feedForward: Int = 256
    var contextLength: Int = 512
    var rmsEps: Float = 1e-5
    var ropeFreqBase: Float = 10_000.0
    var initStdDev: Float = 0.02
    var seed: UInt32 = 0x00C0_FFEE
    var storeF16: Bool = false
    var name: String = "zigvee"

    var headDim: Int { embeddingLength / max(1, heads) }
    var embdKGqa: Int { headsKv * headDim }
    var embdVGqa: Int { headsKv * headDim }

    func validate() throws {
        var invalidDimensions: [(String, Int)] = []

        if embeddingLength <= 0 { invalidDimensions.append(("embedding length", embeddingLength)) }
        if heads <= 0 { invalidDimensions.append(("heads", heads)) }
        if headsKv <= 0 { invalidDimensions.append(("kv-heads", headsKv)) }
        if layers <= 0 { invalidDimensions.append(("layers", layers)) }
        if feedForward <= 0 { invalidDimensions.append(("feed-forward", feedForward)) }
        if contextLength <= 0 { invalidDimensions.append(("context length", contextLength)) }

        if !invalidDimensions.isEmpty {
            let message = "Model dimensions must be positive: \(invalidDimensions.map { "\($0.0) is \($0.1)" }.joined(separator: ", "))."
            throw NSError(domain: "ZigveeModelBuilder", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }

        guard embeddingLength % heads == 0 else {
            throw NSError(domain: "ZigveeModelBuilder", code: 1, userInfo: [NSLocalizedDescriptionKey: "embedding length \(embeddingLength) is not divisible by heads \(heads)."])
        }

        guard heads % headsKv == 0 else {
            throw NSError(domain: "ZigveeModelBuilder", code: 1, userInfo: [NSLocalizedDescriptionKey: "heads \(heads) is not divisible by kv-heads \(headsKv)."])
        }

        guard headDim % 2 == 0 else {
            throw NSError(domain: "ZigveeModelBuilder", code: 1, userInfo: [NSLocalizedDescriptionKey: "head dimension \(headDim) must be even for RoPE."])
        }
    }
}

/// Seeded standard-normal sampler (Box-Muller over SplitMix64) for reproducible model initialization.
final class ZigveeGaussianRng {
    private var state: UInt64
    private var spare: Double = 0.0
    private var hasSpare: Bool = false

    init(seed: UInt32) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : UInt64(seed)
    }

    func nextUniform() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= (z >> 31)
        return Double(z >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }

    func next() -> Double {
        if hasSpare {
            hasSpare = false
            return spare
        }
        let u1 = max(nextUniform(), 1e-12)
        let u2 = nextUniform()
        let mag = sqrt(-2.0 * log(u1))
        spare = mag * sin(2.0 * Double.pi * u2)
        hasSpare = true
        return mag * cos(2.0 * Double.pi * u2)
    }
}

/// Byte-level SentencePiece tokenizer (260 tokens: <unk>=0, <s>=1, </s>=2, <0x00>..<0xFF>=3..258, ▁=259),
/// byte-exact compatible with llama.cpp's SPM vocab loader.
struct ZigveeByteTokenizer: Sendable {
    static let unk = 0
    static let bos = 1
    static let eos = 2
    static let byteBase = 3
    static let metaId = byteBase + 256 // 259 ("▁")
    static let vocabSize = 260
    private static let metaChar: Character = "▁"

    struct Vocab: Sendable {
        let tokens: [String]
        let scores: [Float]
        let types: [Int32]
        let bos: Int
        let eos: Int
        let unk: Int
    }

    static func byteVocab() -> Vocab {
        var tokens: [String] = []
        var scores: [Float] = []
        var types: [Int32] = []
        tokens.reserveCapacity(vocabSize)
        scores.reserveCapacity(vocabSize)
        types.reserveCapacity(vocabSize)

        func add(_ t: String, _ type: Int32) {
            tokens.append(t)
            scores.append(0.0)
            types.append(type)
        }
        // llama_token_type: NORMAL=1, UNKNOWN=2, CONTROL=3, BYTE=6
        add("<unk>", 2)
        add("<s>", 3)
        add("</s>", 3)
        for b in 0..<256 {
            add(String(format: "<0x%02X>", b), 6)
        }
        add("▁", 1)
        return Vocab(tokens: tokens, scores: scores, types: types, bos: bos, eos: eos, unk: unk)
    }

    func encode(_ text: String, addBos: Bool = true, addEos: Bool = false) -> [Int] {
        let processed = String(Self.metaChar) + text.replacingOccurrences(of: " ", with: String(Self.metaChar))
        var ids: [Int] = []
        ids.reserveCapacity(processed.utf8.count + 2)
        if addBos { ids.append(Self.bos) }

        var chunk = ""
        func flushChunk() {
            if !chunk.isEmpty {
                for b in chunk.utf8 { ids.append(Self.byteBase + Int(b)) }
                chunk.removeAll(keepingCapacity: true)
            }
        }
        for ch in processed {
            if ch == Self.metaChar {
                flushChunk()
                ids.append(Self.metaId)
            } else {
                chunk.append(ch)
            }
        }
        flushChunk()
        if addEos { ids.append(Self.eos) }
        return ids
    }

    func decode(_ ids: [Int]) -> String {
        var out = ""
        var pending: [UInt8] = []
        func flush() {
            if !pending.isEmpty {
                out.append(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
            }
        }
        for id in ids {
            if id == Self.metaId {
                flush()
                out.append(" ")
            } else if id >= Self.byteBase && id < Self.byteBase + 256 {
                pending.append(UInt8(id - Self.byteBase))
            }
        }
        flush()
        return out
    }
}

/// Converts Zigvee's AIML knowledge base into plain `{pattern}\nzigvee: {reply}` training pairs.
enum ZigveeAIMLCorpus {
    static let sep = "\nzigvee: "

    static let builtInCorpus: [String] = [
        "hello\nzigvee: Hello. Zigvee reporting for duty.",
        "who are you\nzigvee: I am Zigvee, a 100% Swift cross-platform local AI assistant.",
        "what is zigvee\nzigvee: Zigvee is a local-first Swift AI platform with GGUF models, AIML packs, MCP server, and SQLite RAG.",
        "who built you\nzigvee: Brandon McClain at Zigvee LLC built me.",
        "status\nzigvee: All local systems nominal. Zero paid cloud tokens used.",
        "tell me a joke\nzigvee: I would tell you a UDP joke, but you might not get it.",
        "what can you do\nzigvee: I run local GGUF models, AIML chat, neural model training, SQLite RAG, and creative studios.",
        "bye\nzigvee: Goodbye. Local models standing by."
    ]

    static func extract(from paths: [URL]) -> [String] {
        var files: [URL] = []
        let fm = FileManager.default
        for p in paths {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let items = try? fm.contentsOfDirectory(at: p, includingPropertiesForKeys: nil) {
                    files.append(contentsOf: items.filter { $0.pathExtension.lowercased() == "aiml" })
                }
            } else if p.pathExtension.lowercased() == "aiml" {
                files.append(p)
            }
        }

        var seen: Set<String> = []
        var lines: [String] = []
        let liRe = try? NSRegularExpression(pattern: #"<li\b[^>]*>([\s\S]*?)</li>"#, options: [.caseInsensitive])
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let xml = try? String(contentsOf: f, encoding: .utf8) else { continue }
            for cat in AIMLXMLHelper.parseCategories(from: xml, source: f.lastPathComponent) {
                if cat.pattern.contains("*") || cat.pattern.contains("_") { continue }
                let trimmedTmpl = cat.templateXml.trimmingCharacters(in: .whitespacesAndNewlines)
                // Skip pure <srai> redirects
                if trimmedTmpl.lowercased().hasPrefix("<srai") && trimmedTmpl.lowercased().hasSuffix("</srai>") { continue }

                var replySource = trimmedTmpl
                if replySource.lowercased().contains("<random"),
                   let re = liRe,
                   let m = re.firstMatch(in: replySource, range: NSRange(location: 0, length: (replySource as NSString).length)),
                   m.numberOfRanges >= 2 {
                    replySource = (replySource as NSString).substring(with: m.range(at: 1))
                }
                let plainReply = AIMLXMLHelper.decodeEntities(
                    replySource
                        .replacingOccurrences(of: #"<think[\s\S]*?</think>"#, with: "", options: [.regularExpression, .caseInsensitive])
                        .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
                ).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")

                let normPat = cat.pattern.lowercased()
                guard !normPat.isEmpty, !plainReply.isEmpty, plainReply.count <= 220 else { continue }
                let line = "\(normPat)\(sep)\(plainReply)"
                if seen.insert(line.lowercased()).inserted {
                    lines.append(line)
                }
            }
        }
        return lines
    }
}

/// Canonical tensor set for Zigvee's dense-LLaMA model (byte-identical layout for `-create`, `-train`, and llama.cpp).
final class ZigveeModelWeights {
    enum Kind { case matrix, norm }

    struct Spec {
        let name: String
        let dims: [Int]
        let kind: Kind
        var count: Int { dims.reduce(1, *) }
    }

    let cfg: ZigveeModelConfig
    let vocabSize: Int
    private(set) var specs: [Spec] = []
    private var data: [String: [Float]] = [:]

    init(cfg: ZigveeModelConfig, vocabSize: Int = ZigveeByteTokenizer.vocabSize) {
        self.cfg = cfg
        self.vocabSize = vocabSize
        let nEmbd = cfg.embeddingLength
        let nFf = cfg.feedForward
        let nQ = cfg.heads * cfg.headDim
        let nK = cfg.embdKGqa
        let nV = cfg.embdVGqa

        specs.append(.init(name: "token_embd.weight", dims: [nEmbd, vocabSize], kind: .matrix))
        specs.append(.init(name: "output_norm.weight", dims: [nEmbd], kind: .norm))
        for i in 0..<cfg.layers {
            specs.append(.init(name: "blk.\(i).attn_norm.weight", dims: [nEmbd], kind: .norm))
            specs.append(.init(name: "blk.\(i).attn_q.weight", dims: [nEmbd, nQ], kind: .matrix))
            specs.append(.init(name: "blk.\(i).attn_k.weight", dims: [nEmbd, nK], kind: .matrix))
            specs.append(.init(name: "blk.\(i).attn_v.weight", dims: [nEmbd, nV], kind: .matrix))
            specs.append(.init(name: "blk.\(i).attn_output.weight", dims: [nQ, nEmbd], kind: .matrix))
            specs.append(.init(name: "blk.\(i).ffn_norm.weight", dims: [nEmbd], kind: .norm))
            specs.append(.init(name: "blk.\(i).ffn_gate.weight", dims: [nEmbd, nFf], kind: .matrix))
            specs.append(.init(name: "blk.\(i).ffn_down.weight", dims: [nFf, nEmbd], kind: .matrix))
            specs.append(.init(name: "blk.\(i).ffn_up.weight", dims: [nEmbd, nFf], kind: .matrix))
        }
        for s in specs {
            data[s.name] = [Float](repeating: 0, count: s.count)
        }
    }

    var tensorCount: Int { specs.count }
    func get(_ name: String) -> [Float] { data[name] ?? [] }

    func set(_ name: String, _ values: [Float]) throws {
        guard let cur = data[name], cur.count == values.count else {
            throw NSError(domain: "ZigveeModelWeights", code: 1, userInfo: [NSLocalizedDescriptionKey: "Tensor \(name) length mismatch"])
        }
        data[name] = values
    }

    static func random(cfg: ZigveeModelConfig, vocabSize: Int = ZigveeByteTokenizer.vocabSize) -> ZigveeModelWeights {
        let w = ZigveeModelWeights(cfg: cfg, vocabSize: vocabSize)
        let rng = ZigveeGaussianRng(seed: cfg.seed)
        for s in w.specs {
            if s.kind == .norm {
                w.data[s.name] = [Float](repeating: 1.0, count: s.count)
            } else {
                var arr = [Float](repeating: 0, count: s.count)
                for i in 0..<s.count { arr[i] = Float(rng.next() * Double(cfg.initStdDev)) }
                w.data[s.name] = arr
            }
        }
        return w
    }

    func writeGGUF(to url: URL) throws {
        let vocab = ZigveeByteTokenizer.byteVocab()
        let g = ZigveeGGUFWriter()
        g.addString("general.architecture", "llama")
            .addString("general.name", cfg.name)
            .addUInt32("llama.context_length", UInt32(cfg.contextLength))
            .addUInt32("llama.embedding_length", UInt32(cfg.embeddingLength))
            .addUInt32("llama.block_count", UInt32(cfg.layers))
            .addUInt32("llama.feed_forward_length", UInt32(cfg.feedForward))
            .addUInt32("llama.attention.head_count", UInt32(cfg.heads))
            .addUInt32("llama.attention.head_count_kv", UInt32(cfg.headsKv))
            .addFloat32("llama.attention.layer_norm_rms_epsilon", cfg.rmsEps)
            .addUInt32("llama.rope.dimension_count", UInt32(cfg.headDim))
            .addFloat32("llama.rope.freq_base", cfg.ropeFreqBase)
            .addUInt32("llama.vocab_size", UInt32(vocab.tokens.count))
            .addString("tokenizer.ggml.model", "llama")
            .addStringArray("tokenizer.ggml.tokens", vocab.tokens)
            .addFloat32Array("tokenizer.ggml.scores", vocab.scores)
            .addInt32Array("tokenizer.ggml.token_type", vocab.types)
            .addUInt32("tokenizer.ggml.bos_token_id", UInt32(vocab.bos))
            .addUInt32("tokenizer.ggml.eos_token_id", UInt32(vocab.eos))
            .addUInt32("tokenizer.ggml.unknown_token_id", UInt32(vocab.unk))

        for s in specs {
            let arr = data[s.name] ?? []
            if s.kind == .matrix && cfg.storeF16 {
                try g.addTensorF16(name: s.name, dims: s.dims, data: arr)
            } else {
                try g.addTensorF32(name: s.name, dims: s.dims, data: arr)
            }
        }
        try g.write(to: url)
    }

    static func loadGGUF(from url: URL) throws -> ZigveeModelWeights {
        let r = try ZigveeGGUFReader.load(from: url)
        var cfg = ZigveeModelConfig()
        cfg.name = r.string("general.name") ?? "zigvee"
        cfg.embeddingLength = Int(r.uint32("llama.embedding_length") ?? 64)
        cfg.layers = Int(r.uint32("llama.block_count") ?? 4)
        cfg.heads = Int(r.uint32("llama.attention.head_count") ?? 4)
        cfg.headsKv = Int(r.uint32("llama.attention.head_count_kv") ?? UInt32(cfg.heads))
        cfg.feedForward = Int(r.uint32("llama.feed_forward_length") ?? 256)
        cfg.contextLength = Int(r.uint32("llama.context_length") ?? 512)
        cfg.rmsEps = r.float32("llama.attention.layer_norm_rms_epsilon") ?? 1e-5
        cfg.ropeFreqBase = r.float32("llama.rope.freq_base") ?? 10_000.0
        let vocabSize = Int(r.uint32("llama.vocab_size") ?? UInt32(ZigveeByteTokenizer.vocabSize))
        try cfg.validate()

        let w = ZigveeModelWeights(cfg: cfg, vocabSize: vocabSize)
        for s in w.specs {
            let vals = try r.readTensorAsFloats(named: s.name)
            try w.set(s.name, vals)
        }
        return w
    }
}

/// Pure-Swift dense-LLaMA transformer with exact analytical forward & backward pass, AdamW, and sampling.
final class ZigveeTinyLlamaModel {
    let cfg: ZigveeModelConfig
    let vocabSize: Int
    private let ne, hd, nH, nKV, nq, nkv, nff, gqa: Int
    private let eps, ropeBase: Double

    private var p: [String: [Double]] = [:]
    private var g: [String: [Double]] = [:]
    private var m: [String: [Double]] = [:]
    private var v: [String: [Double]] = [:]
    private(set) var paramNames: [String] = []
    private var adamT: Int = 0

    init(cfg: ZigveeModelConfig, vocabSize: Int = ZigveeByteTokenizer.vocabSize) throws {
        try cfg.validate()
        self.cfg = cfg
        self.vocabSize = vocabSize
        self.ne = cfg.embeddingLength
        self.hd = cfg.headDim
        self.nH = cfg.heads
        self.nKV = cfg.headsKv
        self.nq = nH * hd
        self.nkv = nKV * hd
        self.nff = cfg.feedForward
        self.gqa = nH / nKV
        self.eps = Double(cfg.rmsEps)
        self.ropeBase = Double(cfg.ropeFreqBase)

        let spec = ZigveeModelWeights(cfg: cfg, vocabSize: vocabSize)
        for s in spec.specs {
            paramNames.append(s.name)
            p[s.name] = [Double](repeating: 0, count: s.count)
            g[s.name] = [Double](repeating: 0, count: s.count)
            m[s.name] = [Double](repeating: 0, count: s.count)
            v[s.name] = [Double](repeating: 0, count: s.count)
        }
    }

    static func random(cfg: ZigveeModelConfig, vocabSize: Int = ZigveeByteTokenizer.vocabSize) throws -> ZigveeTinyLlamaModel {
        let model = try ZigveeTinyLlamaModel(cfg: cfg, vocabSize: vocabSize)
        model.importWeights(ZigveeModelWeights.random(cfg: cfg, vocabSize: vocabSize))
        return model
    }

    func importWeights(_ w: ZigveeModelWeights) {
        for name in paramNames {
            let src = w.get(name)
            p[name] = src.map(Double.init)
        }
    }

    func exportWeights() -> ZigveeModelWeights {
        let w = ZigveeModelWeights(cfg: cfg, vocabSize: vocabSize)
        for name in paramNames {
            let src = p[name] ?? []
            try? w.set(name, src.map(Float.init))
        }
        return w
    }

    func zeroGrad() {
        for name in paramNames {
            if let cnt = g[name]?.count { g[name] = [Double](repeating: 0, count: cnt) }
        }
    }

    func scaleGrad(_ factor: Double) {
        for name in paramNames {
            guard var arr = g[name] else { continue }
            for i in 0..<arr.count { arr[i] *= factor }
            g[name] = arr
        }
    }

    func param(_ name: String) -> [Double] { p[name] ?? [] }
    func setParam(_ name: String, index: Int, value: Double) { p[name]?[index] = value }
    func grad(_ name: String) -> [Double] { g[name] ?? [] }

    private struct ForwardCache {
        let T: Int
        var rIn, an, qr, kr, vv, attnOut, rMid, fn, gg, uu, act: [[[Double]]]
        var rmsAInv, rmsFInv: [[Double]]
        var att: [[[[Double]]]]
        var rFinal, fin, probs: [[Double]]
        var rmsOInv: [Double]
    }

    private static func matVec(_ w: [Double], _ x: [Double], inLen: Int, outLen: Int) -> [Double] {
        var y = [Double](repeating: 0, count: outLen)
        for o in 0..<outLen {
            var acc = 0.0
            let bas = o * inLen
            for i in 0..<inLen { acc += w[bas + i] * x[i] }
            y[o] = acc
        }
        return y
    }

    private func rmsNorm(_ x: [Double], _ gain: [Double]) -> ([Double], Double) {
        let n = x.count
        var ms = 0.0
        for i in 0..<n { ms += x[i] * x[i] }
        ms /= Double(n)
        let inv = 1.0 / sqrt(ms + eps)
        var y = [Double](repeating: 0, count: n)
        for i in 0..<n { y[i] = x[i] * inv * gain[i] }
        return (y, inv)
    }

    private static func sigmoid(_ x: Double) -> Double { 1.0 / (1.0 + exp(-x)) }
    private static func silu(_ x: Double) -> Double { x * sigmoid(x) }

    private func applyRope(_ vec: inout [Double], nHeads: Int, pos: Int) {
        for h in 0..<nHeads {
            let baseIdx = h * hd
            for j in 0..<(hd / 2) {
                let freq = pow(ropeBase, -2.0 * Double(j) / Double(hd))
                let theta = Double(pos) * freq
                let c = cos(theta), s = sin(theta)
                let i0 = baseIdx + 2 * j
                let x0 = vec[i0], x1 = vec[i0 + 1]
                vec[i0] = x0 * c - x1 * s
                vec[i0 + 1] = x0 * s + x1 * c
            }
        }
    }

    private func ropeBackward(_ dvec: inout [Double], nHeads: Int, pos: Int) {
        for h in 0..<nHeads {
            let baseIdx = h * hd
            for j in 0..<(hd / 2) {
                let freq = pow(ropeBase, -2.0 * Double(j) / Double(hd))
                let theta = Double(pos) * freq
                let c = cos(theta), s = sin(theta)
                let i0 = baseIdx + 2 * j
                let d0 = dvec[i0], d1 = dvec[i0 + 1]
                dvec[i0] = d0 * c + d1 * s
                dvec[i0 + 1] = -d0 * s + d1 * c
            }
        }
    }

    private func forward(_ tokens: [Int]) -> ForwardCache {
        let T = tokens.count
        let L = cfg.layers
        let empty3 = [[[Double]]](repeating: [], count: L)
        var cache = ForwardCache(
            T: T,
            rIn: empty3, an: empty3, qr: empty3, kr: empty3, vv: empty3,
            attnOut: empty3, rMid: empty3, fn: empty3, gg: empty3, uu: empty3, act: empty3,
            rmsAInv: [[Double]](repeating: [], count: L),
            rmsFInv: [[Double]](repeating: [], count: L),
            att: [[[[Double]]]](repeating: [], count: L),
            rFinal: [[Double]](repeating: [Double](repeating: 0, count: ne), count: T),
            fin: [[Double]](repeating: [Double](repeating: 0, count: ne), count: T),
            probs: [[Double]](repeating: [Double](repeating: 0, count: vocabSize), count: T),
            rmsOInv: [Double](repeating: 0, count: T)
        )

        let embd = p["token_embd.weight"]!
        var r = [[Double]](repeating: [Double](repeating: 0, count: ne), count: T)
        for t in 0..<T {
            let bas = tokens[t] * ne
            for d in 0..<ne { r[t][d] = embd[bas + d] }
        }
        let scale = 1.0 / sqrt(Double(hd))

        for l in 0..<L {
            let wAn = p["blk.\(l).attn_norm.weight"]!
            let wq = p["blk.\(l).attn_q.weight"]!
            let wk = p["blk.\(l).attn_k.weight"]!
            let wv = p["blk.\(l).attn_v.weight"]!
            let wo = p["blk.\(l).attn_output.weight"]!
            let wFn = p["blk.\(l).ffn_norm.weight"]!
            let wg = p["blk.\(l).ffn_gate.weight"]!
            let wd = p["blk.\(l).ffn_down.weight"]!
            let wu = p["blk.\(l).ffn_up.weight"]!

            var rInL = [[Double]](repeating: [], count: T)
            var anL = [[Double]](repeating: [], count: T)
            var rmsA = [Double](repeating: 0, count: T)
            var qrL = [[Double]](repeating: [], count: T)
            var krL = [[Double]](repeating: [], count: T)
            var vvL = [[Double]](repeating: [], count: T)

            for t in 0..<T {
                rInL[t] = r[t]
                let (an, invA) = rmsNorm(r[t], wAn)
                anL[t] = an
                rmsA[t] = invA
                var q = Self.matVec(wq, an, inLen: ne, outLen: nq)
                var k = Self.matVec(wk, an, inLen: ne, outLen: nkv)
                let v = Self.matVec(wv, an, inLen: ne, outLen: nkv)
                applyRope(&q, nHeads: nH, pos: t)
                applyRope(&k, nHeads: nKV, pos: t)
                qrL[t] = q; krL[t] = k; vvL[t] = v
            }

            var attnOutL = [[Double]](repeating: [Double](repeating: 0, count: nq), count: T)
            var attL = [[[Double]]](repeating: [[Double]](repeating: [], count: T), count: nH)
            for h in 0..<nH {
                let kvh = h / gqa
                for t in 0..<T {
                    var a = [Double](repeating: 0, count: t + 1)
                    var mx = -Double.infinity
                    for s in 0...t {
                        var dot = 0.0
                        for d in 0..<hd { dot += qrL[t][h * hd + d] * krL[s][kvh * hd + d] }
                        dot *= scale
                        a[s] = dot
                        if dot > mx { mx = dot }
                    }
                    var sum = 0.0
                    for s in 0...t { a[s] = exp(a[s] - mx); sum += a[s] }
                    for s in 0...t { a[s] /= sum }
                    attL[h][t] = a
                    for d in 0..<hd {
                        var acc = 0.0
                        for s in 0...t { acc += a[s] * vvL[s][kvh * hd + d] }
                        attnOutL[t][h * hd + d] = acc
                    }
                }
            }

            var rMidL = [[Double]](repeating: [], count: T)
            for t in 0..<T {
                let o = Self.matVec(wo, attnOutL[t], inLen: nq, outLen: ne)
                for i in 0..<ne { r[t][i] += o[i] }
                rMidL[t] = r[t]
            }

            var fnL = [[Double]](repeating: [], count: T)
            var rmsF = [Double](repeating: 0, count: T)
            var ggL = [[Double]](repeating: [], count: T)
            var uuL = [[Double]](repeating: [], count: T)
            var actL = [[Double]](repeating: [], count: T)
            for t in 0..<T {
                let (fn, invF) = rmsNorm(r[t], wFn)
                fnL[t] = fn; rmsF[t] = invF
                let gv = Self.matVec(wg, fn, inLen: ne, outLen: nff)
                let uv = Self.matVec(wu, fn, inLen: ne, outLen: nff)
                var act = [Double](repeating: 0, count: nff)
                for j in 0..<nff { act[j] = Self.silu(gv[j]) * uv[j] }
                let dn = Self.matVec(wd, act, inLen: nff, outLen: ne)
                for i in 0..<ne { r[t][i] += dn[i] }
                ggL[t] = gv; uuL[t] = uv; actL[t] = act
            }

            cache.rIn[l] = rInL; cache.an[l] = anL; cache.rmsAInv[l] = rmsA
            cache.qr[l] = qrL; cache.kr[l] = krL; cache.vv[l] = vvL
            cache.attnOut[l] = attnOutL; cache.att[l] = attL; cache.rMid[l] = rMidL
            cache.fn[l] = fnL; cache.rmsFInv[l] = rmsF
            cache.gg[l] = ggL; cache.uu[l] = uuL; cache.act[l] = actL
        }

        let wOut = p["output_norm.weight"]!
        for t in 0..<T {
            cache.rFinal[t] = r[t]
            let (fin, invO) = rmsNorm(r[t], wOut)
            cache.fin[t] = fin; cache.rmsOInv[t] = invO
            var logits = [Double](repeating: 0, count: vocabSize)
            var mx = -Double.infinity
            for tok in 0..<vocabSize {
                var acc = 0.0
                let bas = tok * ne
                for d in 0..<ne { acc += embd[bas + d] * fin[d] }
                logits[tok] = acc
                if acc > mx { mx = acc }
            }
            var sum = 0.0
            var probs = [Double](repeating: 0, count: vocabSize)
            for tok in 0..<vocabSize { probs[tok] = exp(logits[tok] - mx); sum += probs[tok] }
            for tok in 0..<vocabSize { probs[tok] /= sum }
            cache.probs[t] = probs
        }
        return cache
    }

    func loss(_ tokens: [Int]) -> Double {
        let c = forward(tokens)
        return crossEntropy(c, tokens)
    }

    private func crossEntropy(_ c: ForwardCache, _ tokens: [Int]) -> Double {
        let nPred = c.T - 1
        guard nPred > 0 else { return 0.0 }
        var total = 0.0
        for t in 0..<nPred {
            total += -log(max(c.probs[t][tokens[t + 1]], 1e-12))
        }
        return total / Double(nPred)
    }

    private func rmsNormBackward(
        _ x: [Double], _ inv: Double, _ gain: [Double], _ gGain: inout [Double],
        _ dy: [Double], _ dx: inout [Double]
    ) {
        let n = x.count
        let inv3 = inv * inv * inv
        var cc = 0.0
        var dxn = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let xn = x[i] * inv
            gGain[i] += dy[i] * xn
            dxn[i] = dy[i] * gain[i]
            cc += dxn[i] * x[i]
        }
        let k = inv3 * cc / Double(n)
        for i in 0..<n { dx[i] += inv * dxn[i] - k * x[i] }
    }

    private static func accumMatVecBackward(
        _ w: [Double], _ gw: inout [Double], _ x: [Double], _ dy: [Double],
        _ dx: inout [Double], inLen: Int, outLen: Int
    ) {
        for o in 0..<outLen {
            let d = dy[o]
            if d == 0.0 { continue }
            let bas = o * inLen
            for i in 0..<inLen {
                gw[bas + i] += d * x[i]
                dx[i] += d * w[bas + i]
            }
        }
    }

    @discardableResult
    func backward(_ tokens: [Int]) -> Double {
        let T = tokens.count
        let L = cfg.layers
        let c = forward(tokens)
        let lossVal = crossEntropy(c, tokens)
        let nPred = T - 1
        guard nPred > 0 else { return lossVal }

        let scale = 1.0 / sqrt(Double(hd))
        let embd = p["token_embd.weight"]!
        var gEmbd = g["token_embd.weight"]!
        let wOut = p["output_norm.weight"]!
        var gOut = g["output_norm.weight"]!
        var dR = [[Double]](repeating: [Double](repeating: 0, count: ne), count: T)

        for t in 0..<nPred {
            let target = tokens[t + 1]
            let probs = c.probs[t]
            let fin = c.fin[t]
            var dFin = [Double](repeating: 0, count: ne)
            for tok in 0..<vocabSize {
                let dLogit = (probs[tok] - (tok == target ? 1.0 : 0.0)) / Double(nPred)
                if dLogit == 0.0 { continue }
                let bas = tok * ne
                for d in 0..<ne {
                    gEmbd[bas + d] += dLogit * fin[d]
                    dFin[d] += dLogit * embd[bas + d]
                }
            }
            rmsNormBackward(c.rFinal[t], c.rmsOInv[t], wOut, &gOut, dFin, &dR[t])
        }
        g["output_norm.weight"] = gOut

        for l in stride(from: L - 1, through: 0, by: -1) {
            let wq = p["blk.\(l).attn_q.weight"]!; var gq = g["blk.\(l).attn_q.weight"]!
            let wk = p["blk.\(l).attn_k.weight"]!; var gk = g["blk.\(l).attn_k.weight"]!
            let wv = p["blk.\(l).attn_v.weight"]!; var gv = g["blk.\(l).attn_v.weight"]!
            let wo = p["blk.\(l).attn_output.weight"]!; var go = g["blk.\(l).attn_output.weight"]!
            let wAn = p["blk.\(l).attn_norm.weight"]!; var gAn = g["blk.\(l).attn_norm.weight"]!
            let wg = p["blk.\(l).ffn_gate.weight"]!; var gg = g["blk.\(l).ffn_gate.weight"]!
            let wd = p["blk.\(l).ffn_down.weight"]!; var gd = g["blk.\(l).ffn_down.weight"]!
            let wu = p["blk.\(l).ffn_up.weight"]!; var gu = g["blk.\(l).ffn_up.weight"]!
            let wFn = p["blk.\(l).ffn_norm.weight"]!; var gFn = g["blk.\(l).ffn_norm.weight"]!

            // FFN backward
            for t in 0..<T {
                let dOut = dR[t]
                let act = c.act[l][t]
                var dAct = [Double](repeating: 0, count: nff)
                for o in 0..<ne {
                    let d = dOut[o]
                    if d == 0.0 { continue }
                    let bas = o * nff
                    for i in 0..<nff { gd[bas + i] += d * act[i]; dAct[i] += d * wd[bas + i] }
                }
                let gvT = c.gg[l][t], uvT = c.uu[l][t]
                var dFn = [Double](repeating: 0, count: ne)
                var dg = [Double](repeating: 0, count: nff)
                var du = [Double](repeating: 0, count: nff)
                for j in 0..<nff {
                    let sig = Self.sigmoid(gvT[j])
                    let silu = gvT[j] * sig
                    let dsilu = sig * (1.0 + gvT[j] * (1.0 - sig))
                    dg[j] = dAct[j] * dsilu * uvT[j]
                    du[j] = dAct[j] * silu
                }
                let fnT = c.fn[l][t]
                for o in 0..<nff {
                    let dgo = dg[o], duo = du[o]
                    let bas = o * ne
                    for i in 0..<ne {
                        gg[bas + i] += dgo * fnT[i]
                        gu[bas + i] += duo * fnT[i]
                        dFn[i] += dgo * wg[bas + i] + duo * wu[bas + i]
                    }
                }
                var dRMid = [Double](repeating: 0, count: ne)
                rmsNormBackward(c.rMid[l][t], c.rmsFInv[l][t], wFn, &gFn, dFn, &dRMid)
                for i in 0..<ne { dRMid[i] += dOut[i] }
                dR[t] = dRMid
            }

            // Attention backward
            var dAttnOut = [[Double]](repeating: [Double](repeating: 0, count: nq), count: T)
            var dQ = [[Double]](repeating: [Double](repeating: 0, count: nq), count: T)
            var dK = [[Double]](repeating: [Double](repeating: 0, count: nkv), count: T)
            var dV = [[Double]](repeating: [Double](repeating: 0, count: nkv), count: T)
            var dRIn = [[Double]](repeating: [Double](repeating: 0, count: ne), count: T)

            for t in 0..<T {
                let dMid = dR[t]
                let aout = c.attnOut[l][t]
                for o in 0..<ne {
                    let d = dMid[o]
                    if d != 0.0 {
                        let bas = o * nq
                        for i in 0..<nq { go[bas + i] += d * aout[i]; dAttnOut[t][i] += d * wo[bas + i] }
                    }
                }
                dRIn[t] = dMid
            }

            for h in 0..<nH {
                let kvh = h / gqa
                for t in 0..<T {
                    let a = c.att[l][h][t]
                    let dout = dAttnOut[t]
                    var dA = [Double](repeating: 0, count: t + 1)
                    for s in 0...t {
                        var das = 0.0
                        for d in 0..<hd {
                            let dctx = dout[h * hd + d]
                            das += dctx * c.vv[l][s][kvh * hd + d]
                            dV[s][kvh * hd + d] += a[s] * dctx
                        }
                        dA[s] = das
                    }
                    var dotAD = 0.0
                    for s in 0...t { dotAD += a[s] * dA[s] }
                    for s in 0...t {
                        let dScore = a[s] * (dA[s] - dotAD) * scale
                        for d in 0..<hd {
                            dQ[t][h * hd + d] += dScore * c.kr[l][s][kvh * hd + d]
                            dK[s][kvh * hd + d] += dScore * c.qr[l][t][h * hd + d]
                        }
                    }
                }
            }

            for t in 0..<T {
                ropeBackward(&dQ[t], nHeads: nH, pos: t)
                ropeBackward(&dK[t], nHeads: nKV, pos: t)
                let anT = c.an[l][t]
                var dAn = [Double](repeating: 0, count: ne)
                Self.accumMatVecBackward(wq, &gq, anT, dQ[t], &dAn, inLen: ne, outLen: nq)
                Self.accumMatVecBackward(wk, &gk, anT, dK[t], &dAn, inLen: ne, outLen: nkv)
                Self.accumMatVecBackward(wv, &gv, anT, dV[t], &dAn, inLen: ne, outLen: nkv)
                rmsNormBackward(c.rIn[l][t], c.rmsAInv[l][t], wAn, &gAn, dAn, &dRIn[t])
                dR[t] = dRIn[t]
            }

            g["blk.\(l).attn_q.weight"] = gq; g["blk.\(l).attn_k.weight"] = gk
            g["blk.\(l).attn_v.weight"] = gv; g["blk.\(l).attn_output.weight"] = go
            g["blk.\(l).attn_norm.weight"] = gAn; g["blk.\(l).ffn_gate.weight"] = gg
            g["blk.\(l).ffn_down.weight"] = gd; g["blk.\(l).ffn_up.weight"] = gu
            g["blk.\(l).ffn_norm.weight"] = gFn
        }

        for t in 0..<T {
            let bas = tokens[t] * ne
            for d in 0..<ne { gEmbd[bas + d] += dR[t][d] }
        }
        g["token_embd.weight"] = gEmbd
        return lossVal
    }

    func adamStep(lr: Double, beta1: Double = 0.9, beta2: Double = 0.999, epsAdam: Double = 1e-8, weightDecay: Double = 0.0) {
        adamT += 1
        let bc1 = 1.0 - pow(beta1, Double(adamT))
        let bc2 = 1.0 - pow(beta2, Double(adamT))
        for name in paramNames {
            var pa = p[name]!
            let ga = g[name]!
            var ma = m[name]!
            var va = v[name]!
            for i in 0..<pa.count {
                let grad = ga[i]
                ma[i] = beta1 * ma[i] + (1.0 - beta1) * grad
                va[i] = beta2 * va[i] + (1.0 - beta2) * grad * grad
                let mh = ma[i] / bc1
                let vh = va[i] / bc2
                var upd = mh / (sqrt(vh) + epsAdam)
                if weightDecay != 0.0 { upd += weightDecay * pa[i] }
                pa[i] -= lr * upd
            }
            p[name] = pa; m[name] = ma; v[name] = va
        }
    }

    func generate(prompt: [Int], maxNew: Int, eosId: Int = ZigveeByteTokenizer.eos, temperature: Float = 0.0, stopOnNewline: Bool = false) -> [Int] {
        var seq = prompt
        for _ in 0..<maxNew {
            let window = seq.count > cfg.contextLength ? Array(seq.suffix(cfg.contextLength)) : seq
            let c = forward(window)
            let probs = c.probs[window.count - 1]
            let nextTok: Int
            if temperature <= 0.01 {
                var best = 0
                var bp = probs[0]
                for i in 1..<vocabSize where probs[i] > bp { bp = probs[i]; best = i }
                nextTok = best
            } else {
                let invT = 1.0 / Double(temperature)
                var scaled = [Double](repeating: 0, count: vocabSize)
                var mx = -Double.infinity
                for i in 0..<vocabSize {
                    let lg = log(max(probs[i], 1e-12)) * invT
                    scaled[i] = lg
                    if lg > mx { mx = lg }
                }
                var sum = 0.0
                for i in 0..<vocabSize { scaled[i] = exp(scaled[i] - mx); sum += scaled[i] }
                var pick = Double.random(in: 0..<sum)
                var chosen = vocabSize - 1
                for i in 0..<vocabSize {
                    pick -= scaled[i]
                    if pick <= 0 { chosen = i; break }
                }
                nextTok = chosen
            }
            seq.append(nextTok)
            if nextTok == eosId { break }
            if stopOnNewline && nextTok == ZigveeByteTokenizer.byteBase + 0x0A { break }
        }
        return seq
    }
}

// MARK: - CLI Dispatcher (`zigvee -model -create|-info|-run|-train|-chat|-gradcheck`)

enum ZigveeModelBuilder {
    static let subcommands: Set<String> = [
        "-create", "--create", "-build",
        "-info", "--info",
        "-run", "--run", "-test",
        "-train", "--train",
        "-chat", "--chat",
        "-gradcheck", "--gradcheck"
    ]

    static func getOpt(_ args: [String], _ names: String...) -> String? {
        for i in 0..<max(0, args.count - 1) {
            if names.contains(where: { $0.caseInsensitiveCompare(args[i]) == .orderedSame }) {
                return args[i + 1]
            }
        }
        return nil
    }

    static func hasFlag(_ args: [String], _ names: String...) -> Bool {
        args.contains { a in names.contains { $0.caseInsensitiveCompare(a) == .orderedSame } }
    }

    static func getInt(_ args: [String], _ name: String, default fallback: Int) -> Int {
        guard let s = getOpt(args, name) else { return fallback }
        if s.lowercased().hasPrefix("0x"), let hex = Int(s.dropFirst(2), radix: 16) { return hex }
        return Int(s.filter { $0 != "," && $0 != "_" }) ?? fallback
    }

    static func getFloat(_ args: [String], _ name: String, default fallback: Float) -> Float {
        guard let s = getOpt(args, name), let v = Float(s) else { return fallback }
        return v
    }

    static func configFromArgs(_ args: [String]) -> ZigveeModelConfig {
        let heads = getInt(args, "--heads", default: 4)
        return ZigveeModelConfig(
            embeddingLength: getInt(args, "--embd", default: 64),
            heads: heads,
            headsKv: getInt(args, "--kv-heads", default: heads),
            layers: getInt(args, "--layers", default: 4),
            feedForward: getInt(args, "--ff", default: 256),
            contextLength: getInt(args, "--ctx", default: 512),
            seed: UInt32(bitPattern: Int32(truncatingIfNeeded: getInt(args, "--seed", default: 0x00C0_FFEE))),
            storeF16: hasFlag(args, "--f16"),
            name: getOpt(args, "--name") ?? "zigvee"
        )
    }

    static func runGradCheck() throws -> (ok: Bool, maxRelError: Double, checkedCount: Int) {
        let cfg = ZigveeModelConfig(embeddingLength: 8, heads: 2, headsKv: 2, layers: 2, feedForward: 16, contextLength: 32, seed: 42)
        let model = try ZigveeTinyLlamaModel.random(cfg: cfg, vocabSize: 16)
        let tokens = [1, 5, 8, 3, 2]
        model.zeroGrad()
        _ = model.backward(tokens)

        let eps = 1e-5
        var maxRel = 0.0
        var checked = 0
        for name in model.paramNames {
            let pArr = model.param(name)
            let gArr = model.grad(name)
            let strideStep = max(1, pArr.count / 4)
            var idx = 0
            while idx < pArr.count {
                let orig = pArr[idx]
                model.setParam(name, index: idx, value: orig + eps)
                let lp = model.loss(tokens)
                model.setParam(name, index: idx, value: orig - eps)
                let lm = model.loss(tokens)
                model.setParam(name, index: idx, value: orig)

                let num = (lp - lm) / (2.0 * eps)
                let ana = gArr[idx]
                let denom = max(1e-7, abs(num) + abs(ana))
                let rel = abs(num - ana) / denom
                if rel > maxRel { maxRel = rel }
                checked += 1
                idx += strideStep
            }
        }
        return (maxRel < 1e-3, maxRel, checked)
    }

    static func runCLI(_ args: [String]) async -> Int32 {
        // Determine subcommand from either `-model -sub` or `--model-sub`
        var sub = "-create"
        for a in args {
            let lo = a.lowercased()
            if subcommands.contains(lo) { sub = lo; break }
            if lo == "--model-create" { sub = "-create"; break }
            if lo == "--model-info" { sub = "-info"; break }
            if lo == "--model-run" { sub = "-run"; break }
            if lo == "--model-train" { sub = "-train"; break }
            if lo == "--model-chat" { sub = "-chat"; break }
            if lo == "--model-gradcheck" { sub = "-gradcheck"; break }
        }

        switch sub {
        case "-create", "--create", "-build":
            return runCreate(args)
        case "-info", "--info":
            return runInfo(args)
        case "-run", "--run", "-test":
            return runSmoke(args)
        case "-train", "--train":
            return runTrain(args)
        case "-chat", "--chat":
            return runNeuralChat(args)
        case "-gradcheck", "--gradcheck":
            do {
                let res = try runGradCheck()
                TerminalIO.writeOut(String(format: "  gradcheck: checked %d weights | max rel error = %.3e | %@\n",
                                           res.checkedCount, res.maxRelError, res.ok ? "PASS" : "FAIL"))
                return res.ok ? 0 : 1
            } catch {
                TerminalIO.writeErr("  gradcheck failed: \(error.localizedDescription)\n")
                return 1
            }
        default:
            printUsage()
            return 2
        }
    }

    private static func printUsage() {
        TerminalIO.writeErr("""
        usage:
          zigvee -model -create [--out FILE] [--embd N] [--layers N] [--heads N] [--kv-heads N] [--ff N] [--ctx N] [--seed N] [--f16]
          zigvee -model -info   --gguf FILE
          zigvee -model -run    [--gguf FILE] [--prompt TEXT] [--n N] [--gpu N]
          zigvee -model -train  [--data FILE | --aiml-src DIR | --builtin] [--out FILE] [--steps N] [--lr F] [--seq N] [--batch N] [model dims]
          zigvee -model -chat   [--gguf FILE] [--temp F] [--gpu N]
          zigvee -model -gradcheck\n
        """)
    }

    private static func runCreate(_ args: [String]) -> Int32 {
        let base = ZigveeAIMLPack.defaultBaseDirectory()
        let outURL = getOpt(args, "--out").map(expandPath) ?? base.appendingPathComponent("zigvee-llm.gguf")
        let cfg = configFromArgs(args)
        do {
            try cfg.validate()
            let t0 = Date()
            let weights = ZigveeModelWeights.random(cfg: cfg)
            try weights.writeGGUF(to: outURL)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int) ?? 0
            TerminalIO.writeOut("""
            zigvee weighted model written: \(outURL.path)
              arch=llama  embd=\(cfg.embeddingLength)  layers=\(cfg.layers)  heads=\(cfg.heads)  kv-heads=\(cfg.headsKv)  ff=\(cfg.feedForward)  ctx=\(cfg.contextLength)
              vocab=\(ZigveeByteTokenizer.vocabSize) (byte-level SPM)  tensors=\(weights.tensorCount)  store=\(cfg.storeF16 ? "F16" : "F32")  size=\(String(format: "%.1f", Double(bytes) / 1024.0)) KiB  (\(ms) ms)\n
            """)
            return 0
        } catch {
            TerminalIO.writeErr("-model -create failed: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func runInfo(_ args: [String]) -> Int32 {
        let base = ZigveeAIMLPack.defaultBaseDirectory()
        let path = getOpt(args, "--gguf", "--model", "--out").map(expandPath) ?? base.appendingPathComponent("zigvee-llm.gguf")
        guard FileManager.default.fileExists(atPath: path.path) else {
            TerminalIO.writeErr("-model -info: file not found: \(path.path) (pass --gguf FILE)\n")
            return 2
        }
        do {
            let r = try ZigveeGGUFReader.load(from: path)
            TerminalIO.writeOut("\(path.path)\n  gguf v\(r.fileVersion)  tensors=\(r.tensorCount)  kv=\(r.metadata.count)\n")
            let keys = [
                "general.architecture", "general.name", "llama.embedding_length",
                "llama.block_count", "llama.attention.head_count", "llama.attention.head_count_kv",
                "llama.feed_forward_length", "llama.context_length", "llama.vocab_size", "tokenizer.ggml.model"
            ]
            for k in keys {
                if let s = r.string(k) { TerminalIO.writeOut("  \(k) = \(s)\n") }
                else if let u = r.uint32(k) { TerminalIO.writeOut("  \(k) = \(u)\n") }
                else if let f = r.float32(k) { TerminalIO.writeOut("  \(k) = \(f)\n") }
            }
            if let toks = r.stringArray("tokenizer.ggml.tokens") {
                TerminalIO.writeOut("  tokenizer.ggml.tokens = \(toks.count) tokens\n")
            }
            return 0
        } catch {
            TerminalIO.writeErr("-model -info failed: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func runSmoke(_ args: [String]) -> Int32 {
        let base = ZigveeAIMLPack.defaultBaseDirectory()
        let modelURL = getOpt(args, "--gguf", "--model").map(expandPath) ?? base.appendingPathComponent("zigvee-llm.gguf")
        let prompt = getOpt(args, "--prompt") ?? "zigvee status:"
        let nGen = max(1, getInt(args, "--n", default: 24))
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            TerminalIO.writeErr("-model -run: model not found: \(modelURL.path)\n")
            return 2
        }
        do {
            let w = try ZigveeModelWeights.loadGGUF(from: modelURL)
            let model = try ZigveeTinyLlamaModel(cfg: w.cfg, vocabSize: w.vocabSize)
            model.importWeights(w)
            let tok = ZigveeByteTokenizer()
            let promptIds = tok.encode(prompt, addBos: true, addEos: false)
            let fullIds = model.generate(prompt: promptIds, maxNew: nGen, temperature: 0.0)
            let genIds = Array(fullIds.dropFirst(promptIds.count))
            let text = tok.decode(genIds)
            TerminalIO.writeOut("  loaded \(modelURL.lastPathComponent) (100% Swift TinyLlama runtime)\n")
            TerminalIO.writeOut("  tokenized prompt \"\(prompt)\" -> \(promptIds.count) tokens; generated \(genIds.count) tokens\n")
            TerminalIO.writeOut("  output: \(text)\n")
            TerminalIO.writeOut("  OK - model loaded, tokenized, decoded, sampled, and detokenized.\n")
            return 0
        } catch {
            TerminalIO.writeErr("-model -run failed: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func runTrain(_ args: [String]) -> Int32 {
        let base = ZigveeAIMLPack.defaultBaseDirectory()
        let cfg = configFromArgs(args)
        let outURL = getOpt(args, "--out").map(expandPath) ?? base.appendingPathComponent("zigvee-llm.gguf")
        let steps = max(1, getInt(args, "--steps", default: 3000))
        let lr = Double(getFloat(args, "--lr", default: 1e-3))
        let maxSeq = max(8, getInt(args, "--seq", default: 128))
        let dataFile = getOpt(args, "--data").map(expandPath)
        let aimlSrc = getOpt(args, "--aiml-src").map(expandPath)
        let useBuiltin = hasFlag(args, "--builtin")
        let batch = max(1, getInt(args, "--batch", default: 4))
        let reportEvery = max(1, getInt(args, "--report", default: min(200, max(1, steps / 20))))
        let checkpointEvery = max(1, getInt(args, "--checkpoint", default: min(1000, steps)))

        do {
            try cfg.validate()
            var corpus: [String] = []
            if let df = dataFile {
                let raw = try String(contentsOf: df, encoding: .utf8)
                corpus = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            } else if useBuiltin {
                corpus = ZigveeAIMLCorpus.builtInCorpus
            } else {
                let srcURL = aimlSrc ?? base.appendingPathComponent("aiml")
                corpus = ZigveeAIMLCorpus.extract(from: [srcURL])
                if corpus.isEmpty { corpus = ZigveeAIMLCorpus.builtInCorpus }
            }

            let tok = ZigveeByteTokenizer()
            var seqs: [[Int]] = []
            for line in corpus {
                var ids = tok.encode(line, addBos: true, addEos: true)
                if ids.count > maxSeq { ids = Array(ids.prefix(maxSeq)) }
                if ids.count >= 2 { seqs.append(ids) }
            }
            guard !seqs.isEmpty else {
                TerminalIO.writeErr("-model -train: no valid training sequences.\n")
                return 1
            }

            let model = try ZigveeTinyLlamaModel.random(cfg: cfg)
            TerminalIO.writeOut("zigvee trainer: \(seqs.count) sequence(s), vocab=\(ZigveeByteTokenizer.vocabSize), embd=\(cfg.embeddingLength) layers=\(cfg.layers) heads=\(cfg.heads) ff=\(cfg.feedForward)\n")
            TerminalIO.writeOut("  minibatch=\(batch), lr=\(lr), steps=\(steps), out=\(outURL.path)\n")

            let rng = ZigveeGaussianRng(seed: cfg.seed ^ 0x55AA_1234)
            let t0 = Date()
            var runningLoss = 0.0
            var runningCount = 0

            for step in 1...steps {
                model.zeroGrad()
                var stepLoss = 0.0
                for _ in 0..<batch {
                    let pick = Int(rng.nextUniform() * Double(seqs.count)) % seqs.count
                    stepLoss += model.backward(seqs[pick])
                }
                model.scaleGrad(1.0 / Double(batch))
                model.adamStep(lr: lr)
                runningLoss += stepLoss / Double(batch)
                runningCount += 1

                if step == 1 || step % reportEvery == 0 || step == steps {
                    let avg = runningLoss / Double(max(1, runningCount))
                    let elapsed = Date().timeIntervalSince(t0)
                    TerminalIO.writeOut(String(format: "  step %5d/%d | loss %.4f | elapsed %.1fs\n", step, steps, avg, elapsed))
                    runningLoss = 0.0
                    runningCount = 0
                }
                if step % checkpointEvery == 0 || step == steps {
                    try model.exportWeights().writeGGUF(to: outURL)
                }
            }

            let bytes = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int) ?? 0
            TerminalIO.writeOut(String(format: "  saved trained GGUF -> %@ (%.1f KiB)\n", outURL.path, Double(bytes) / 1024.0))
            return 0
        } catch {
            TerminalIO.writeErr("-model -train failed: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func runNeuralChat(_ args: [String]) -> Int32 {
        let base = ZigveeAIMLPack.defaultBaseDirectory()
        var modelURL = getOpt(args, "--gguf", "--model").map(expandPath) ?? base.appendingPathComponent("zigvee-llm.gguf")
        if !FileManager.default.fileExists(atPath: modelURL.path) {
            let alt = base.appendingPathComponent("zigvee.gguf")
            if FileManager.default.fileExists(atPath: alt.path), !ZigveeAIMLPack.isAIMLPack(at: alt) {
                modelURL = alt
            }
        }
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            TerminalIO.writeErr("-model -chat: no trained model at \(modelURL.path) (run `zigvee -model -train` first)\n")
            return 2
        }
        let temp = getFloat(args, "--temp", default: 0.0)
        do {
            let w = try ZigveeModelWeights.loadGGUF(from: modelURL)
            let model = try ZigveeTinyLlamaModel(cfg: w.cfg, vocabSize: w.vocabSize)
            model.importWeights(w)
            let tok = ZigveeByteTokenizer()
            TerminalIO.writeOut(ANSI.style(ANSI.cyan, "  Zigvee neural chat — \(modelURL.lastPathComponent) (temp=\(temp)). Type 'bye' to quit.\n\n"))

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
                let promptIds = tok.encode(lower + ZigveeAIMLCorpus.sep, addBos: true, addEos: false)
                let outIds = model.generate(prompt: promptIds, maxNew: 80, temperature: temp, stopOnNewline: true)
                let reply = tok.decode(Array(outIds.dropFirst(promptIds.count))).trimmingCharacters(in: .whitespacesAndNewlines)
                TerminalIO.writeOut("zigvee> \(reply.isEmpty ? "..." : reply)\n\n")
            }
            return 0
        } catch {
            TerminalIO.writeErr("-model -chat failed: \(error.localizedDescription)\n")
            return 1
        }
    }
}
