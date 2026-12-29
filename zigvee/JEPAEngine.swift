import Foundation

// MARK: - 100% Pure-Swift Joint-Embedding Predictive Architecture (JEPA)
//
// Implements Yann LeCun's JEPA & Agentic World-Model stack natively in Swift
// (macOS Apple Silicon, Linux ARM64/x86_64, Windows x64 — zero external deps):
//
//  1. Perception Front-End:
//     Encodes text, code, structured state, or raw feature vectors into dense semantic
//     feature vectors using multi-scale word, bigram, and character trigram projections.
//  2. Context Encoder (Enc_theta):
//     Trainable 2-layer residual MLP (256 -> 96 -> 64, SiLU, L2-normalized latent sphere).
//  3. Target Encoder (Enc_bar_theta) with Strict Stop-Gradient + EMA:
//     Exact mirror of Context Encoder. Gradients are NEVER backpropagated through the
//     Target Encoder; weights update exclusively via Exponential Moving Average:
//       bar_theta <- tau * bar_theta + (1 - tau) * theta
//     paired with VICReg-style variance regularization to prevent representation collapse.
//  4. Action-Conditioned Predictor (Pred_phi):
//     Predicts future/masked target embeddings s_hat_y = Pred_phi(s_x, s_action) via a
//     residual latent transition network, enabling multi-step latent rollouts.
//  5. Agentic Framing Modules:
//     - Memory: SQLite-backed episodic latent trajectories (`jepa_memories`) + FTS5 RAG.
//     - Cost / Critic: Latent energy E(s_hat, s_y), grounding score, contradiction check,
//       and hallucination risk verdict (`grounded` | `caution` | `hallucination_risk`).
//     - Planning: Multi-step latent rollout planner ranking candidate action sequences
//       by terminal goal energy, path smoothness, constraint avoidance, and memory prior.

enum JEPAError: LocalizedError {
    case invalidInput(String)
    case dimensionMismatch(expected: Int, actual: Int)

    var errorDescription: String? {
        switch self {
        case .invalidInput(let m): return m
        case .dimensionMismatch(let exp, let act):
            return "JEPA vector dimension mismatch: expected \(exp), got \(act)."
        }
    }
}

struct JEPATrainingPair {
    let context: String
    let action: String
    let target: String
}

struct JEPACandidatePlan {
    let id: String
    let label: String
    let steps: [String]
}

final class JEPAEngine: @unchecked Sendable {
    static let inputDim = 256
    static let encoderHiddenDim = 96
    static let latentDim = 64
    static let predictorHiddenDim = 96

    // MARK: - Serializable Model Weights

    private struct EncoderWeights: Codable {
        // W1: [encoderHiddenDim * inputDim], b1: [encoderHiddenDim]
        var w1: [Double]
        var b1: [Double]
        // W2: [latentDim * encoderHiddenDim], b2: [latentDim]
        var w2: [Double]
        var b2: [Double]

        static func deterministicInit(seed: UInt64) -> EncoderWeights {
            var rng = SplitMix64(state: seed)
            let s1 = sqrt(2.0 / Double(inputDim + encoderHiddenDim)) * 0.55
            let s2 = sqrt(2.0 / Double(encoderHiddenDim + latentDim)) * 0.55
            let w1 = (0..<(encoderHiddenDim * inputDim)).map { _ in rng.nextGaussian() * s1 }
            let b1 = [Double](repeating: 0.0, count: encoderHiddenDim)
            let w2 = (0..<(latentDim * encoderHiddenDim)).map { _ in rng.nextGaussian() * s2 }
            let b2 = [Double](repeating: 0.0, count: latentDim)
            return EncoderWeights(w1: w1, b1: b1, w2: w2, b2: b2)
        }
    }

    private struct PredictorWeights: Codable {
        // Input is [s_context (64) || s_action (64)] = 128
        // W1: [predictorHiddenDim * (2 * latentDim)], b1: [predictorHiddenDim]
        var w1: [Double]
        var b1: [Double]
        // W2: [latentDim * predictorHiddenDim], b2: [latentDim]
        var w2: [Double]
        var b2: [Double]

        static func deterministicInit(seed: UInt64) -> PredictorWeights {
            var rng = SplitMix64(state: seed)
            let inDim = latentDim * 2
            let s1 = sqrt(2.0 / Double(inDim + predictorHiddenDim)) * 0.35
            let s2 = sqrt(2.0 / Double(predictorHiddenDim + latentDim)) * 0.20
            let w1 = (0..<(predictorHiddenDim * inDim)).map { _ in rng.nextGaussian() * s1 }
            let b1 = [Double](repeating: 0.0, count: predictorHiddenDim)
            let w2 = (0..<(latentDim * predictorHiddenDim)).map { _ in rng.nextGaussian() * s2 }
            let b2 = [Double](repeating: 0.0, count: latentDim)
            return PredictorWeights(w1: w1, b1: b1, w2: w2, b2: b2)
        }
    }

    private struct PersistedCheckpoint: Codable {
        var contextEncoder: EncoderWeights
        var targetEncoder: EncoderWeights
        var predictor: PredictorWeights
        var emaDecay: Double
        var trainingSteps: Int
        var avgEnergy: Double
    }

    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func nextUnit() -> Double {
            Double(next() >> 11) / Double(1 << 53)
        }
        mutating func nextGaussian() -> Double {
            let u1 = max(1e-12, nextUnit())
            let u2 = nextUnit()
            return sqrt(-2.0 * log(u1)) * cos(2.0 * Double.pi * u2)
        }
    }

    // MARK: - State

    private let lock = NSRecursiveLock()
    private let database: ZigveeDatabase?
    private let modelID: String
    private var contextEncoder: EncoderWeights
    private var targetEncoder: EncoderWeights
    private var predictor: PredictorWeights
    private var emaDecay: Double = 0.99
    private var trainingSteps: Int = 0
    private var avgEnergy: Double = 0.0
    private var recentContextLatents: [[Double]] = []
    private let maxRecentLatents = 48

    init(database: ZigveeDatabase? = nil, modelID: String = "default") {
        self.database = database
        self.modelID = modelID
        let ctxInit = EncoderWeights.deterministicInit(seed: 0x5A16_EE01)
        self.contextEncoder = ctxInit
        self.targetEncoder = ctxInit // Target encoder starts as exact copy of Context encoder
        self.predictor = PredictorWeights.deterministicInit(seed: 0x5A16_EE02)
        hydrateFromDatabase()
    }

    private func hydrateFromDatabase() {
        guard let db = database, let saved = db.loadJEPAModel(modelID: modelID),
              let data = saved.weightsJSON.data(using: .utf8),
              let ckpt = try? JSONDecoder().decode(PersistedCheckpoint.self, from: data) else {
            return
        }
        lock.lock()
        self.contextEncoder = ckpt.contextEncoder
        self.targetEncoder = ckpt.targetEncoder
        self.predictor = ckpt.predictor
        self.emaDecay = ckpt.emaDecay
        self.trainingSteps = ckpt.trainingSteps
        self.avgEnergy = ckpt.avgEnergy
        lock.unlock()
    }

    /// Reloads weights when another process sharing this database has trained further.
    func refreshIfNewer() {
        guard let saved = database?.jepaTrainingSteps(modelID: modelID) else { return }
        lock.lock()
        let stale = saved > trainingSteps
        lock.unlock()
        if stale { hydrateFromDatabase() }
    }

    private func persistLocked() {
        guard let db = database else { return }
        let ckpt = PersistedCheckpoint(
            contextEncoder: contextEncoder,
            targetEncoder: targetEncoder,
            predictor: predictor,
            emaDecay: emaDecay,
            trainingSteps: trainingSteps,
            avgEnergy: avgEnergy
        )
        if let data = try? JSONEncoder().encode(ckpt),
           let json = String(data: data, encoding: .utf8) {
            try? db.saveJEPAModel(
                modelID: modelID,
                latentDim: Self.latentDim,
                emaDecay: emaDecay,
                trainingSteps: trainingSteps,
                avgEnergy: avgEnergy,
                weightsJSON: json
            )
        }
    }

    // MARK: - Perception: Text / State -> 256-dim Semantic Perceptual Vector

    private static let stopWords: Set<String> = [
        "the", "a", "an", "and", "or", "to", "of", "in", "on", "for", "at", "by", "with", "is", "are", "was", "were", "be", "been", "it", "this", "that"
    ]

    private static let negationTokens: Set<String> = [
        "not", "no", "never", "none", "cannot", "cant", "wont", "dont", "doesnt", "didnt", "isnt", "arent", "false", "impossible", "deny", "refuse", "without", "zero", "fail", "failed"
    ]

    static func fnv1a64(_ str: String) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for b in str.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return h
    }

    static func tokenize(_ text: String) -> [String] {
        let lower = text.lowercased()
        var tokens: [String] = []
        var current = ""
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    /// Deterministic multi-scale semantic feature projection (words + stems + bigrams + char 3-grams).
    static func perceive(_ text: String) -> [Double] {
        var vec = [Double](repeating: 0.0, count: inputDim)
        let rawTokens = tokenize(text)
        guard !rawTokens.isEmpty else { return vec }

        func addFeature(_ key: String, weight: Double) {
            let h = fnv1a64(key)
            let idx1 = Int(h % UInt64(inputDim))
            let sign1: Double = ((h >> 8) & 1) == 0 ? 1.0 : -1.0
            vec[idx1] += sign1 * weight
            // Second independent projection reduces hash collisions
            let h2 = h ^ (h >> 33) &* 0xFF51AFD7ED558CCD
            let idx2 = Int(h2 % UInt64(inputDim))
            let sign2: Double = ((h2 >> 7) & 1) == 0 ? 1.0 : -1.0
            vec[idx2] += sign2 * (weight * 0.5)
        }

        let contentTokens = rawTokens.filter { !stopWords.contains($0) }
        let activeTokens = contentTokens.isEmpty ? rawTokens : contentTokens

        for tok in activeTokens {
            let w = negationTokens.contains(tok) ? 1.6 : 1.25
            addFeature("w:\(tok)", weight: w)
            // Light prefix stem (first 4 chars) captures morphology (e.g., compile/compiled/compiling)
            if tok.count >= 5 {
                addFeature("s:\(tok.prefix(4))", weight: 0.7)
            }
            // Character trigrams preserve subword/code identifier similarity
            if tok.count >= 3 {
                let chars = Array(tok)
                for i in 0...(chars.count - 3) {
                    let tri = String(chars[i..<(i + 3)])
                    addFeature("3:\(tri)", weight: 0.25)
                }
            }
        }

        // Word bigrams capture phrase & state-transition structure
        if activeTokens.count >= 2 {
            for i in 0..<(activeTokens.count - 1) {
                addFeature("b:\(activeTokens[i])_\(activeTokens[i + 1])", weight: 0.85)
            }
        }

        return l2Normalize(vec)
    }

    /// Fold 256-dim perceptual vector into 64-dim skip vector preserving semantic cosine geometry on step 0.
    private static func foldSkip(_ x: [Double]) -> [Double] {
        var out = [Double](repeating: 0.0, count: latentDim)
        for i in 0..<inputDim {
            let bucket = i % latentDim
            let sign: Double = ((i / latentDim) % 2 == 0) ? 1.0 : -1.0
            out[bucket] += sign * x[i]
        }
        return l2Normalize(out)
    }

    // MARK: - Math Primitives

    @inline(__always)
    private static func silu(_ x: Double) -> Double {
        let clamped = max(-30.0, min(30.0, x))
        return x / (1.0 + exp(-clamped))
    }

    @inline(__always)
    private static func siluGrad(_ x: Double) -> Double {
        let clamped = max(-30.0, min(30.0, x))
        let sig = 1.0 / (1.0 + exp(-clamped))
        return sig * (1.0 + x * (1.0 - sig))
    }

    static func l2Norm(_ v: [Double]) -> Double {
        var s = 0.0
        for x in v { s += x * x }
        return sqrt(s)
    }

    static func l2Normalize(_ v: [Double]) -> [Double] {
        let n = l2Norm(v)
        guard n > 1e-12 else { return v }
        let inv = 1.0 / n
        return v.map { $0 * inv }
    }

    static func cosineSimilarity(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0.0 }
        var dot = 0.0
        var na = 0.0
        var nb = 0.0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = sqrt(na) * sqrt(nb)
        guard denom > 1e-12 else { return 0.0 }
        return max(-1.0, min(1.0, dot / denom))
    }

    /// JEPA latent energy E(s_hat, s_y) = 1 - cos(s_hat, s_y) in [0, 2] (0 = identical meaning).
    static func latentEnergy(_ predicted: [Double], _ target: [Double]) -> Double {
        max(0.0, 1.0 - cosineSimilarity(predicted, target))
    }

    // MARK: - Forward Passes (Context Encoder, Target Encoder, Predictor)

    private struct EncoderCache {
        let input: [Double]
        let z1: [Double]
        let h1: [Double]
        let preNorm: [Double]
        let norm: Double
        let latent: [Double]
    }

    private struct PredictorCache {
        let concatInput: [Double]
        let contextLatent: [Double]
        let z1: [Double]
        let h1: [Double]
        let preNorm: [Double]
        let norm: Double
        let predicted: [Double]
    }

    private static func forwardEncoder(_ x: [Double], weights w: EncoderWeights) -> EncoderCache {
        var z1 = w.b1
        var h1 = [Double](repeating: 0.0, count: encoderHiddenDim)
        for r in 0..<encoderHiddenDim {
            var sum = w.b1[r]
            let rowOff = r * inputDim
            for c in 0..<inputDim {
                sum += w.w1[rowOff + c] * x[c]
            }
            z1[r] = sum
            h1[r] = silu(sum)
        }

        let skip = foldSkip(x)
        var preNorm = [Double](repeating: 0.0, count: latentDim)
        for r in 0..<latentDim {
            var sum = w.b2[r]
            let rowOff = r * encoderHiddenDim
            for c in 0..<encoderHiddenDim {
                sum += w.w2[rowOff + c] * h1[c]
            }
            // Residual skip keeps step-0 semantic geometry intact while MLP refines the manifold
            preNorm[r] = sum + 0.85 * skip[r]
        }
        let norm = max(1e-8, l2Norm(preNorm))
        let inv = 1.0 / norm
        let latent = preNorm.map { $0 * inv }
        return EncoderCache(input: x, z1: z1, h1: h1, preNorm: preNorm, norm: norm, latent: latent)
    }

    private static func forwardPredictor(
        contextLatent sX: [Double],
        actionLatent sA: [Double],
        weights w: PredictorWeights
    ) -> PredictorCache {
        let inDim = latentDim * 2
        var concat = [Double](repeating: 0.0, count: inDim)
        for i in 0..<latentDim {
            concat[i] = sX[i]
            concat[latentDim + i] = sA[i]
        }

        var z1 = [Double](repeating: 0.0, count: predictorHiddenDim)
        var h1 = [Double](repeating: 0.0, count: predictorHiddenDim)
        for r in 0..<predictorHiddenDim {
            var sum = w.b1[r]
            let rowOff = r * inDim
            for c in 0..<inDim {
                sum += w.w1[rowOff + c] * concat[c]
            }
            z1[r] = sum
            h1[r] = silu(sum)
        }

        var preNorm = [Double](repeating: 0.0, count: latentDim)
        for r in 0..<latentDim {
            var sum = w.b2[r]
            let rowOff = r * predictorHiddenDim
            for c in 0..<predictorHiddenDim {
                sum += w.w2[rowOff + c] * h1[c]
            }
            // Residual state transition: s_hat_{t+1} = norm(s_t + delta_phi(s_t, a_t))
            preNorm[r] = sX[r] + sum
        }
        let norm = max(1e-8, l2Norm(preNorm))
        let inv = 1.0 / norm
        let predicted = preNorm.map { $0 * inv }
        return PredictorCache(
            concatInput: concat,
            contextLatent: sX,
            z1: z1,
            h1: h1,
            preNorm: preNorm,
            norm: norm,
            predicted: predicted
        )
    }

    private func recordRecentLatentLocked(_ latent: [Double]) {
        recentContextLatents.append(latent)
        if recentContextLatents.count > maxRecentLatents {
            recentContextLatents.removeFirst(recentContextLatents.count - maxRecentLatents)
        }
    }

    // MARK: - Public API 1: Encode (Perception + Context / Target Encoder)

    func encode(text: String, role: String = "context", rawFeatures: [Double]? = nil) throws -> [String: Any] {
        let x: [Double]
        if let raw = rawFeatures, !raw.isEmpty {
            if raw.count == Self.inputDim {
                x = Self.l2Normalize(raw)
            } else {
                // Deterministically resample/project arbitrary raw vector into 256-dim perceptual space
                var proj = [Double](repeating: 0.0, count: Self.inputDim)
                for i in 0..<raw.count {
                    proj[i % Self.inputDim] += raw[i]
                }
                x = Self.l2Normalize(proj)
            }
        } else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw JEPAError.invalidInput("Provide non-empty 'text' or 'features' array.")
            }
            x = Self.perceive(trimmed)
        }

        let isTarget = role.lowercased() == "target"
        lock.lock()
        let cache = Self.forwardEncoder(x, weights: isTarget ? targetEncoder : contextEncoder)
        if !isTarget { recordRecentLatentLocked(cache.latent) }
        let steps = trainingSteps
        lock.unlock()

        let nearest = searchMemoriesInternal(queryLatent: cache.latent, limit: 3)
        return [
            "ok": true,
            "role": isTarget ? "target_ema_stop_grad" : "context",
            "latent_dim": Self.latentDim,
            "norm": Self.l2Norm(cache.latent),
            "training_steps": steps,
            "embedding": cache.latent,
            "nearest_memories": nearest
        ]
    }

    // MARK: - Public API 2: Predict (Context Encoder + Action-Conditioned Predictor)

    func predict(
        context: String,
        action: String = "",
        actualTarget: String? = nil,
        steps: [String] = []
    ) throws -> [String: Any] {
        let cleanCtx = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCtx.isEmpty else {
            throw JEPAError.invalidInput("Field 'context' is required.")
        }

        let xCtx = Self.perceive(cleanCtx)
        let actionSteps: [String] = !steps.isEmpty ? steps : [action]

        lock.lock()
        let encCtx = Self.forwardEncoder(xCtx, weights: contextEncoder)
        recordRecentLatentLocked(encCtx.latent)

        var currentLatent = encCtx.latent
        var trajectory: [[String: Any]] = []
        for (idx, stepAction) in actionSteps.enumerated() {
            let actClean = stepAction.trimmingCharacters(in: .whitespacesAndNewlines)
            let actLatent: [Double]
            if actClean.isEmpty {
                actLatent = [Double](repeating: 0.0, count: Self.latentDim)
            } else {
                actLatent = Self.forwardEncoder(Self.perceive(actClean), weights: contextEncoder).latent
            }
            let pred = Self.forwardPredictor(contextLatent: currentLatent, actionLatent: actLatent, weights: predictor)
            let shift = Self.latentEnergy(currentLatent, pred.predicted)
            currentLatent = pred.predicted
            trajectory.append([
                "step": idx + 1,
                "action": actClean.isEmpty ? "(masked/next-state)" : actClean,
                "state_shift_energy": Self.round4(shift)
            ])
        }

        var actualEval: [String: Any]? = nil
        if let actual = actualTarget?.trimmingCharacters(in: .whitespacesAndNewlines), !actual.isEmpty {
            // Actual target MUST be encoded by the stop-gradient EMA Target Encoder
            let targetLatent = Self.forwardEncoder(Self.perceive(actual), weights: targetEncoder).latent
            let cosSim = Self.cosineSimilarity(currentLatent, targetLatent)
            let energy = Self.latentEnergy(currentLatent, targetLatent)
            actualEval = [
                "target_encoder": "ema_stop_grad",
                "cosine_similarity": Self.round4(cosSim),
                "prediction_energy": Self.round4(energy)
            ]
        }
        lock.unlock()

        var out: [String: Any] = [
            "ok": true,
            "latent_dim": Self.latentDim,
            "steps_rolled_out": actionSteps.count,
            "context_embedding": encCtx.latent,
            "predicted_embedding": currentLatent,
            "trajectory": trajectory,
            "nearest_memories": searchMemoriesInternal(queryLatent: currentLatent, limit: 3)
        ]
        if let actualEval { out["target_comparison"] = actualEval }
        return out
    }

    // MARK: - Public API 3: Self-Supervised JEPA Training (Stop-Gradient + EMA + Anti-Collapse)

    func train(
        pairs: [JEPATrainingPair],
        epochs: Int = 1,
        learningRate: Double = 0.04,
        emaDecayOverride: Double? = nil,
        varianceWeight: Double = 0.08,
        persist: Bool = true
    ) throws -> [String: Any] {
        guard !pairs.isEmpty else {
            throw JEPAError.invalidInput("Provide at least one {context, target} training pair.")
        }
        let clampedEpochs = max(1, min(25, epochs))
        let lr = max(1e-4, min(0.25, learningRate))
        let tau = max(0.80, min(0.9999, emaDecayOverride ?? emaDecay))

        lock.lock()
        defer { lock.unlock() }
        self.emaDecay = tau

        var initialEnergySum = 0.0
        var finalEnergySum = 0.0
        var totalEMADelta = 0.0
        var stepsPerformed = 0

        for epoch in 0..<clampedEpochs {
            var batchLatents: [[Double]] = []
            for pair in pairs {
                let xCtx = Self.perceive(pair.context)
                let xTgt = Self.perceive(pair.target)
                let cleanAct = pair.action.trimmingCharacters(in: .whitespacesAndNewlines)

                // 1. Context Encoder forward (trainable theta)
                let ctxCache = Self.forwardEncoder(xCtx, weights: contextEncoder)
                batchLatents.append(ctxCache.latent)
                recordRecentLatentLocked(ctxCache.latent)

                // Optional Action encoding (stop-gradient conditioning vector)
                let actLatent: [Double] = cleanAct.isEmpty
                    ? [Double](repeating: 0.0, count: Self.latentDim)
                    : Self.forwardEncoder(Self.perceive(cleanAct), weights: contextEncoder).latent

                // 2. Predictor forward (trainable phi)
                let predCache = Self.forwardPredictor(
                    contextLatent: ctxCache.latent,
                    actionLatent: actLatent,
                    weights: predictor
                )

                // 3. Target Encoder forward — EXPLICIT STOP-GRADIENT (bar_theta NEVER receives gradients!)
                let tgtCache = Self.forwardEncoder(xTgt, weights: targetEncoder)
                let sY = tgtCache.latent // stop-gradient target representation

                let energy = Self.latentEnergy(predCache.predicted, sY)
                if epoch == 0 { initialEnergySum += energy }
                if epoch == clampedEpochs - 1 { finalEnergySum += energy }

                // 4. Backprop L_pred = 0.5 * ||s_hat - sg(s_y)||^2 through L2-norm Jacobian
                // dL / d(s_hat) = s_hat - s_y
                var dSHat = [Double](repeating: 0.0, count: Self.latentDim)
                var dotPred = 0.0
                for i in 0..<Self.latentDim {
                    dSHat[i] = predCache.predicted[i] - sY[i]
                    dotPred += dSHat[i] * predCache.predicted[i]
                }
                // Jacobian of u = v / ||v||: dL/dv = (dL/du - (dL/du . u) * u) / ||v||
                var dPredPre = [Double](repeating: 0.0, count: Self.latentDim)
                let invPredNorm = 1.0 / predCache.norm
                for i in 0..<Self.latentDim {
                    dPredPre[i] = (dSHat[i] - dotPred * predCache.predicted[i]) * invPredNorm
                }

                // Backprop through Predictor W2, b2
                let predInDim = Self.latentDim * 2
                var dPredH1 = [Double](repeating: 0.0, count: Self.predictorHiddenDim)
                for r in 0..<Self.latentDim {
                    let g = dPredPre[r]
                    let rowOff = r * Self.predictorHiddenDim
                    predictor.b2[r] -= lr * Self.clip(g)
                    for c in 0..<Self.predictorHiddenDim {
                        dPredH1[c] += predictor.w2[rowOff + c] * g
                        predictor.w2[rowOff + c] -= lr * Self.clip(g * predCache.h1[c])
                    }
                }

                // Backprop through Predictor SiLU + W1, b1 -> gradient into s_x
                var dSX = dPredPre // residual connection s_x -> preNorm
                for r in 0..<Self.predictorHiddenDim {
                    let gZ1 = dPredH1[r] * Self.siluGrad(predCache.z1[r])
                    let rowOff = r * predInDim
                    predictor.b1[r] -= lr * Self.clip(gZ1)
                    for c in 0..<predInDim {
                        if c < Self.latentDim {
                            dSX[c] += predictor.w1[rowOff + c] * gZ1
                        }
                        predictor.w1[rowOff + c] -= lr * Self.clip(gZ1 * predCache.concatInput[c])
                    }
                }

                // 5. Anti-collapse variance regularization push on Context Encoder latent (VICReg hinge)
                if varianceWeight > 0 && recentContextLatents.count >= 4 {
                    let dimStds = Self.perDimensionStd(recentContextLatents)
                    let dimMeans = Self.perDimensionMean(recentContextLatents)
                    let targetStd = 1.0 / sqrt(Double(Self.latentDim)) // ideal isotropic unit-sphere std (~0.125)
                    for j in 0..<Self.latentDim {
                        if dimStds[j] < targetStd {
                            // Push latent away from collapsing batch mean along under-dispersed dimensions
                            let push = -varianceWeight * (ctxCache.latent[j] - dimMeans[j]) / max(1e-4, dimStds[j])
                            dSX[j] += Self.clip(push, limit: 0.5)
                        }
                    }
                }

                // 6. Backprop into Context Encoder (theta ONLY; Target Encoder bar_theta is stop-gradient!)
                var dotCtx = 0.0
                for i in 0..<Self.latentDim { dotCtx += dSX[i] * ctxCache.latent[i] }
                var dCtxPre = [Double](repeating: 0.0, count: Self.latentDim)
                let invCtxNorm = 1.0 / ctxCache.norm
                for i in 0..<Self.latentDim {
                    dCtxPre[i] = (dSX[i] - dotCtx * ctxCache.latent[i]) * invCtxNorm
                }

                let ctxLR = lr * 0.5 // slightly gentler LR on context encoder for smooth EMA tracking
                var dCtxH1 = [Double](repeating: 0.0, count: Self.encoderHiddenDim)
                for r in 0..<Self.latentDim {
                    let g = dCtxPre[r]
                    let rowOff = r * Self.encoderHiddenDim
                    contextEncoder.b2[r] -= ctxLR * Self.clip(g)
                    for c in 0..<Self.encoderHiddenDim {
                        dCtxH1[c] += contextEncoder.w2[rowOff + c] * g
                        contextEncoder.w2[rowOff + c] -= ctxLR * Self.clip(g * ctxCache.h1[c])
                    }
                }
                for r in 0..<Self.encoderHiddenDim {
                    let gZ1 = dCtxH1[r] * Self.siluGrad(ctxCache.z1[r])
                    let rowOff = r * Self.inputDim
                    contextEncoder.b1[r] -= ctxLR * Self.clip(gZ1)
                    for c in 0..<Self.inputDim {
                        if ctxCache.input[c] != 0.0 {
                            contextEncoder.w1[rowOff + c] -= ctxLR * Self.clip(gZ1 * ctxCache.input[c])
                        }
                    }
                }

                // 7. Target Encoder EMA update: bar_theta <- tau * bar_theta + (1 - tau) * theta
                let delta = updateTargetEncoderEMALocked(tau: tau)
                totalEMADelta += delta
                trainingSteps += 1
                stepsPerformed += 1
                avgEnergy = trainingSteps == 1 ? energy : (0.9 * avgEnergy + 0.1 * energy)
            }
        }

        if persist {
            persistLocked()
            reembedMemoriesLocked()
        }

        let initAvg = initialEnergySum / Double(pairs.count)
        let finalAvg = finalEnergySum / Double(pairs.count)
        return [
            "ok": true,
            "pairs_count": pairs.count,
            "epochs": clampedEpochs,
            "steps_performed": stepsPerformed,
            "total_training_steps": trainingSteps,
            "ema_decay": tau,
            "target_encoder_stop_gradient": true,
            "initial_energy": Self.round4(initAvg),
            "final_energy": Self.round4(finalAvg),
            "energy_reduction": Self.round4(initAvg - finalAvg),
            "ema_weight_delta_l2": Self.round4(totalEMADelta / Double(max(1, stepsPerformed))),
            "collapse_diagnostics": collapseDiagnosticsLocked()
        ]
    }

    private func updateTargetEncoderEMALocked(tau: Double) -> Double {
        let oneMinus = 1.0 - tau
        var sqDelta = 0.0
        for i in 0..<targetEncoder.w1.count {
            let prev = targetEncoder.w1[i]
            let next = tau * prev + oneMinus * contextEncoder.w1[i]
            let d = next - prev
            sqDelta += d * d
            targetEncoder.w1[i] = next
        }
        for i in 0..<targetEncoder.b1.count {
            let prev = targetEncoder.b1[i]
            let next = tau * prev + oneMinus * contextEncoder.b1[i]
            sqDelta += (next - prev) * (next - prev)
            targetEncoder.b1[i] = next
        }
        for i in 0..<targetEncoder.w2.count {
            let prev = targetEncoder.w2[i]
            let next = tau * prev + oneMinus * contextEncoder.w2[i]
            sqDelta += (next - prev) * (next - prev)
            targetEncoder.w2[i] = next
        }
        for i in 0..<targetEncoder.b2.count {
            let prev = targetEncoder.b2[i]
            let next = tau * prev + oneMinus * contextEncoder.b2[i]
            sqDelta += (next - prev) * (next - prev)
            targetEncoder.b2[i] = next
        }
        return sqrt(sqDelta)
    }

    // MARK: - Public API 4: Agentic Cost / Critic & Hallucination Detector

    func evaluateCritic(
        context: String,
        candidate: String,
        action: String = "",
        evidence: [String] = [],
        useMemory: Bool = true
    ) throws -> [String: Any] {
        let cleanCtx = context.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCand = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCtx.isEmpty, !cleanCand.isEmpty else {
            throw JEPAError.invalidInput("Both 'context' and 'candidate' are required.")
        }

        lock.lock()
        let sCtx = Self.forwardEncoder(Self.perceive(cleanCtx), weights: contextEncoder).latent
        let sAct: [Double] = action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? [Double](repeating: 0.0, count: Self.latentDim)
            : Self.forwardEncoder(Self.perceive(action), weights: contextEncoder).latent
        let sPred = Self.forwardPredictor(contextLatent: sCtx, actionLatent: sAct, weights: predictor).predicted
        let sCand = Self.forwardEncoder(Self.perceive(cleanCand), weights: targetEncoder).latent
        recordRecentLatentLocked(sCtx)

        // Gather grounding references (explicit evidence + zigvee.db JEPA memories + LocalRAG FTS5 hits)
        var groundingSources: [(source: String, text: String, similarity: Double)] = []
        for (idx, ev) in evidence.enumerated() where !ev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let sEv = Self.forwardEncoder(Self.perceive(ev), weights: targetEncoder).latent
            groundingSources.append(("evidence[\(idx)]", String(ev.prefix(160)), Self.cosineSimilarity(sCand, sEv)))
        }
        lock.unlock()

        if useMemory {
            let memHits = searchMemoriesInternal(queryLatent: sCand, limit: 3)
            for hit in memHits {
                let text = ((hit["outcome"] as? String)?.isEmpty == false)
                    ? (hit["outcome"] as? String ?? "")
                    : (hit["state"] as? String ?? "")
                let sim = (hit["similarity"] as? Double) ?? 0.0
                if !text.isEmpty {
                    groundingSources.append(("jepa_memory:\(hit["id"] ?? "")", String(text.prefix(160)), sim))
                }
            }
            if let db = database {
                let ragHits = LocalRAG.search(query: cleanCand, database: db, limit: 3)
                lock.lock()
                for hit in ragHits {
                    let sHit = Self.forwardEncoder(Self.perceive(hit.snippet), weights: targetEncoder).latent
                    groundingSources.append(("rag:\(hit.title)", String(hit.snippet.prefix(160)), Self.cosineSimilarity(sCand, sHit)))
                }
                lock.unlock()
            }
        }

        let predSim = Self.cosineSimilarity(sPred, sCand)
        let predEnergy = Self.latentEnergy(sPred, sCand)
        let ctxAlign = Self.cosineSimilarity(sCtx, sCand)

        // Best grounding similarity across evidence/memory (with context alignment as floor when no explicit evidence conflicts)
        groundingSources.sort { $0.similarity > $1.similarity }
        let bestEvidenceSim = groundingSources.first?.similarity ?? ctxAlign
        let bestGroundingSim = evidence.isEmpty ? max(ctxAlign, bestEvidenceSim) : bestEvidenceSim
        let groundingEnergy = max(0.0, 1.0 - max(0.0, bestGroundingSim))

        // Polarity / Contradiction check: high lexical overlap with flipped negation polarity
        let contradictionPenalty = Self.contradictionPenalty(reference: cleanCtx + " " + evidence.joined(separator: " "), candidate: cleanCand)

        // Calibrated total critic cost in [0, 1]
        let rawCost = 0.45 * min(1.0, predEnergy) + 0.40 * min(1.0, groundingEnergy) + 0.15 * max(0.0, 1.0 - max(0.0, ctxAlign)) + contradictionPenalty
        let totalCost = max(0.0, min(1.0, rawCost))
        let confidence = max(0.0, min(1.0, 1.0 - totalCost))

        let verdict: String
        if totalCost < 0.45 {
            verdict = "grounded"
        } else if totalCost < 0.65 {
            verdict = "caution"
        } else {
            verdict = "hallucination_risk"
        }

        try? database?.insertJEPAEval(
            kind: "critic",
            contextPreview: cleanCtx,
            candidatePreview: cleanCand,
            predictionEnergy: predEnergy,
            groundingEnergy: groundingEnergy,
            totalCost: totalCost,
            verdict: verdict
        )

        return [
            "ok": true,
            "verdict": verdict,
            "total_cost": Self.round4(totalCost),
            "confidence": Self.round4(confidence),
            "prediction_energy": Self.round4(predEnergy),
            "prediction_similarity": Self.round4(predSim),
            "context_alignment": Self.round4(ctxAlign),
            "grounding_energy": Self.round4(groundingEnergy),
            "contradiction_penalty": Self.round4(contradictionPenalty),
            "grounding_matches": groundingSources.prefix(5).map {
                ["source": $0.source, "similarity": Self.round4($0.similarity), "preview": $0.text]
            }
        ]
    }

    private static func contradictionPenalty(reference: String, candidate: String) -> Double {
        let refTokens = Set(tokenize(reference))
        let candTokens = Set(tokenize(candidate))
        let refContent = refTokens.subtracting(stopWords).subtracting(negationTokens)
        let candContent = candTokens.subtracting(stopWords).subtracting(negationTokens)
        guard !refContent.isEmpty, !candContent.isEmpty else { return 0.0 }
        let overlap = Double(refContent.intersection(candContent).count) / Double(min(refContent.count, candContent.count))
        let refHasNeg = !refTokens.isDisjoint(with: negationTokens)
        let candHasNeg = !candTokens.isDisjoint(with: negationTokens)
        if overlap >= 0.35 && refHasNeg != candHasNeg {
            return 0.30
        }
        return 0.0
    }

    // MARK: - Public API 5: Multi-Step Latent Planner (World-Model Rollout + Critic)

    func plan(
        currentState: String,
        goalState: String,
        candidatePlans: [JEPACandidatePlan],
        constraints: [String] = []
    ) throws -> [String: Any] {
        let cleanCur = currentState.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGoal = goalState.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCur.isEmpty, !cleanGoal.isEmpty else {
            throw JEPAError.invalidInput("Both 'current_state' and 'goal_state' are required.")
        }
        guard !candidatePlans.isEmpty else {
            throw JEPAError.invalidInput("Provide at least one candidate plan in 'candidate_plans'.")
        }

        lock.lock()
        let s0 = Self.forwardEncoder(Self.perceive(cleanCur), weights: contextEncoder).latent
        let sGoal = Self.forwardEncoder(Self.perceive(cleanGoal), weights: targetEncoder).latent
        let constraintLatents: [(text: String, vec: [Double])] = constraints
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { ($0, Self.forwardEncoder(Self.perceive($0), weights: targetEncoder).latent) }
        lock.unlock()

        let baselineGoalEnergy = Self.latentEnergy(s0, sGoal)
        var evaluated: [[String: Any]] = []

        for plan in candidatePlans {
            let nonEmptySteps = plan.steps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !nonEmptySteps.isEmpty else { continue }

            var stateVec = s0
            var stepTraces: [[String: Any]] = []
            var maxConstraintPenalty = 0.0
            var memoryPriorSum = 0.0
            var actionGoalAlignmentSum = 0.0

            for (idx, stepText) in nonEmptySteps.enumerated() {
                lock.lock()
                let aVec = Self.forwardEncoder(Self.perceive(stepText), weights: contextEncoder).latent
                let nextVec = Self.forwardPredictor(contextLatent: stateVec, actionLatent: aVec, weights: predictor).predicted
                lock.unlock()

                let stepGoalEnergy = Self.latentEnergy(nextVec, sGoal)
                let directActionGoalSim = Self.cosineSimilarity(aVec, sGoal)
                actionGoalAlignmentSum += max(0.0, directActionGoalSim)

                // Check constraint proximity (high similarity to forbidden constraint -> penalty)
                var stepConstraintPen = 0.0
                for c in constraintLatents {
                    let simToForbidden = max(Self.cosineSimilarity(nextVec, c.vec), Self.cosineSimilarity(aVec, c.vec))
                    if simToForbidden > 0.35 {
                        stepConstraintPen = max(stepConstraintPen, (simToForbidden - 0.35) * 1.1)
                    }
                }
                maxConstraintPenalty = max(maxConstraintPenalty, stepConstraintPen)

                // Query episodic JEPA memory for similar past transitions
                let memHits = searchMemoriesInternal(queryLatent: aVec, limit: 2)
                var stepMemPrior = 0.0
                for m in memHits {
                    let sim = (m["similarity"] as? Double) ?? 0.0
                    let reward = (m["reward"] as? Double) ?? 0.0
                    if sim > 0.35 {
                        stepMemPrior += sim * reward * 0.15
                    }
                }
                memoryPriorSum += stepMemPrior

                stepTraces.append([
                    "step": idx + 1,
                    "action": stepText,
                    "goal_energy": Self.round4(stepGoalEnergy),
                    "action_goal_similarity": Self.round4(directActionGoalSim),
                    "constraint_penalty": Self.round4(stepConstraintPen),
                    "memory_prior": Self.round4(stepMemPrior)
                ])
                stateVec = nextVec
            }

            let terminalGoalEnergy = Self.latentEnergy(stateVec, sGoal)
            let avgActionGoalEnergy = 1.0 - (actionGoalAlignmentSum / Double(nonEmptySteps.count))
            // Combine world-model terminal latent distance, action-goal alignment, constraint penalty & memory prior
            let totalEnergy = max(0.0, 0.55 * terminalGoalEnergy + 0.45 * avgActionGoalEnergy + maxConstraintPenalty - memoryPriorSum)

            evaluated.append([
                "id": plan.id,
                "label": plan.label,
                "steps": nonEmptySteps,
                "total_energy": Self.round4(totalEnergy),
                "terminal_goal_energy": Self.round4(terminalGoalEnergy),
                "goal_progress": Self.round4(baselineGoalEnergy - terminalGoalEnergy),
                "constraint_penalty": Self.round4(maxConstraintPenalty),
                "memory_prior": Self.round4(memoryPriorSum),
                "trace": stepTraces
            ])
        }

        evaluated.sort { (($0["total_energy"] as? Double) ?? 99.0) < (($1["total_energy"] as? Double) ?? 99.0) }
        for i in 0..<evaluated.count {
            evaluated[i]["rank"] = i + 1
        }

        if let best = evaluated.first {
            try? database?.insertJEPAEval(
                kind: "plan",
                contextPreview: "\(cleanCur) -> \(cleanGoal)",
                candidatePreview: (best["label"] as? String) ?? "",
                predictionEnergy: (best["terminal_goal_energy"] as? Double) ?? 0,
                groundingEnergy: (best["constraint_penalty"] as? Double) ?? 0,
                totalCost: (best["total_energy"] as? Double) ?? 0,
                verdict: "best_plan:\(best["id"] ?? "")"
            )
        }

        return [
            "ok": true,
            "current_state": cleanCur,
            "goal_state": cleanGoal,
            "baseline_goal_energy": Self.round4(baselineGoalEnergy),
            "best_plan": evaluated.first ?? [:],
            "ranked_plans": evaluated
        ]
    }

    // MARK: - Public API 6: Semantic Episodic Memory (`jepa_memories`)

    func storeMemory(
        state: String,
        action: String = "",
        outcome: String = "",
        reward: Double = 0.0,
        tags: [String] = []
    ) throws -> [String: Any] {
        let cleanState = state.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanState.isEmpty else {
            throw JEPAError.invalidInput("Field 'state' is required.")
        }
        let id = "jmem-\(UUID().uuidString.prefix(8).lowercased())"
        lock.lock()
        let sVec = Self.forwardEncoder(Self.perceive(cleanState), weights: contextEncoder).latent
        let outClean = outcome.trimmingCharacters(in: .whitespacesAndNewlines)
        let oVec = outClean.isEmpty
            ? sVec
            : Self.forwardEncoder(Self.perceive(outClean), weights: targetEncoder).latent
        lock.unlock()

        let sJSON = Self.encodeVectorJSON(sVec)
        let oJSON = Self.encodeVectorJSON(oVec)
        let tagStr = tags.joined(separator: ",")
        try database?.upsertJEPAMemory(
            id: id,
            stateText: cleanState,
            actionText: action,
            outcomeText: outClean,
            reward: reward,
            tags: tagStr,
            stateVecJSON: sJSON,
            outcomeVecJSON: oJSON
        )

        return [
            "ok": true,
            "id": id,
            "state": cleanState,
            "action": action,
            "outcome": outClean,
            "reward": reward,
            "tags": tags,
            "latent_dim": Self.latentDim
        ]
    }

    func searchMemories(query: String, limit: Int = 5) throws -> [String: Any] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw JEPAError.invalidInput("Field 'query' is required.")
        }
        lock.lock()
        let qVec = Self.forwardEncoder(Self.perceive(clean), weights: contextEncoder).latent
        lock.unlock()
        let hits = searchMemoriesInternal(queryLatent: qVec, limit: max(1, min(50, limit)))
        return [
            "ok": true,
            "query": clean,
            "count": hits.count,
            "memories": hits
        ]
    }

    private func searchMemoriesInternal(queryLatent: [Double], limit: Int) -> [[String: Any]] {
        guard let db = database else { return [] }
        let rows = db.listJEPAMemories(limit: 200)
        var scored: [(sim: Double, item: [String: Any])] = []
        for row in rows {
            let sVec = Self.decodeVectorJSON((row["state_vec_json"] as? String) ?? "[]")
            let oVec = Self.decodeVectorJSON((row["outcome_vec_json"] as? String) ?? "[]")
            let simS = sVec.count == Self.latentDim ? Self.cosineSimilarity(queryLatent, sVec) : -1.0
            let simO = oVec.count == Self.latentDim ? Self.cosineSimilarity(queryLatent, oVec) : -1.0
            let bestSim = max(simS, simO)
            if bestSim > -0.5 {
                scored.append((bestSim, [
                    "id": row["id"] ?? "",
                    "state": row["state"] ?? "",
                    "action": row["action"] ?? "",
                    "outcome": row["outcome"] ?? "",
                    "reward": row["reward"] ?? 0.0,
                    "tags": row["tags"] ?? "",
                    "similarity": Self.round4(bestSim),
                    "created_at": row["created_at"] ?? ""
                ]))
            }
        }
        scored.sort { $0.sim > $1.sim }
        return scored.prefix(limit).map(\.item)
    }

    /// Stored vectors belong to the encoder that produced them, so recompute them whenever the weights change.
    private func reembedMemoriesLocked() {
        guard let db = database else { return }
        for row in db.listJEPAMemories(limit: 200) {
            guard let id = row["id"] as? String, let state = row["state"] as? String else { continue }
            let outcome = (row["outcome"] as? String) ?? ""
            let sVec = Self.forwardEncoder(Self.perceive(state), weights: contextEncoder).latent
            let oVec = outcome.isEmpty ? sVec : Self.forwardEncoder(Self.perceive(outcome), weights: targetEncoder).latent
            db.updateJEPAMemoryVectors(id: id, stateVecJSON: Self.encodeVectorJSON(sVec), outcomeVecJSON: Self.encodeVectorJSON(oVec))
        }
    }

    // MARK: - Runtime Integration (RAG reranking, outcome estimates, learning from episodes)

    /// Cosine similarity of each candidate to the query, or nil for an empty query.
    func similarities(query: String, candidates: [String]) -> [Double]? {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        lock.lock()
        let context = contextEncoder
        let target = targetEncoder
        lock.unlock()
        let q = Self.forwardEncoder(Self.perceive(clean), weights: context).latent
        return candidates.map { Self.cosineSimilarity(q, Self.forwardEncoder(Self.perceive($0), weights: target).latent) }
    }

    /// Similarity-weighted average reward of past episodes with this tag, or nil when nothing similar was recorded.
    func expectedReward(state: String, tag: String, minimumSimilarity: Double = 0.4) -> Double? {
        guard let found = try? searchMemories(query: state, limit: 20),
              let memories = found["memories"] as? [[String: Any]] else { return nil }
        var weight = 0.0
        var total = 0.0
        for m in memories {
            let sim = (m["similarity"] as? Double) ?? 0
            guard sim >= minimumSimilarity, ((m["tags"] as? String) ?? "").split(separator: ",").contains(Substring(tag)) else { continue }
            weight += sim
            total += sim * ((m["reward"] as? Double) ?? 0)
        }
        return weight > 0 ? total / weight : nil
    }

    static let minimumEpisodesToLearn = 15

    /// Trains on recorded episodes, holding out every fifth one. The new weights are kept only if they get better at
    /// telling a held-out episode's real outcome from the other outcomes; otherwise the old weights are restored.
    func learnFromEpisodes(limit: Int = 200, epochs: Int = 12, learningRate: Double = 0.25, varianceWeight: Double = 0.08) throws -> [String: Any] {
        guard let db = database else { throw JEPAError.invalidInput("JEPA has no database to learn from.") }
        var seen = Set<String>() // repeats would leak held-out episodes into training
        let pairs = db.listJEPAMemories(limit: limit).compactMap { row -> JEPATrainingPair? in
            guard let state = row["state"] as? String, let outcome = row["outcome"] as? String, !outcome.isEmpty else { return nil }
            let action = (row["action"] as? String) ?? ""
            guard seen.insert("\(state)\u{0}\(action)\u{0}\(outcome)").inserted else { return nil }
            return JEPATrainingPair(context: state, action: action, target: outcome)
        }
        guard pairs.count >= Self.minimumEpisodesToLearn else {
            return ["ok": true, "accepted": false, "episodes": pairs.count,
                    "reason": "needs at least \(Self.minimumEpisodesToLearn) different episodes to learn (have \(pairs.count))"]
        }
        let heldOut = pairs.enumerated().filter { $0.offset % 5 == 0 }.map(\.element)
        let training = pairs.enumerated().filter { $0.offset % 5 != 0 }.map(\.element)

        lock.lock()
        defer { lock.unlock() }
        let saved = (contextEncoder, targetEncoder, predictor, emaDecay, trainingSteps, avgEnergy)
        let before = marginLocked(heldOut)
        _ = try train(pairs: training, epochs: epochs, learningRate: learningRate, varianceWeight: varianceWeight, persist: false)
        let after = marginLocked(heldOut)
        let accepted = after > before
        if accepted {
            persistLocked()
            reembedMemoriesLocked()
        } else {
            (contextEncoder, targetEncoder, predictor, emaDecay, trainingSteps, avgEnergy) = saved
        }
        return [
            "ok": true, "accepted": accepted, "episodes": pairs.count, "held_out": heldOut.count,
            "margin_before": Self.round4(before), "margin_after": Self.round4(after), "total_training_steps": trainingSteps
        ]
    }

    /// Mean energy to mismatched outcomes minus energy to the real one. Unlike raw energy, collapse cannot improve it.
    private func marginLocked(_ pairs: [JEPATrainingPair]) -> Double {
        let targets = pairs.map { Self.forwardEncoder(Self.perceive($0.target), weights: targetEncoder).latent }
        var total = 0.0
        for (i, pair) in pairs.enumerated() {
            let ctx = Self.forwardEncoder(Self.perceive(pair.context), weights: contextEncoder).latent
            let act = pair.action.isEmpty
                ? [Double](repeating: 0, count: Self.latentDim)
                : Self.forwardEncoder(Self.perceive(pair.action), weights: contextEncoder).latent
            let predicted = Self.forwardPredictor(contextLatent: ctx, actionLatent: act, weights: predictor).predicted
            let energies = targets.map { Self.latentEnergy(predicted, $0) }
            let others = energies.enumerated().filter { $0.offset != i }.map(\.element)
            total += others.reduce(0, +) / Double(max(1, others.count)) - energies[i]
        }
        return total / Double(max(1, pairs.count))
    }

    // MARK: - Status & Anti-Collapse Diagnostics

    func statusSnapshot() -> [String: Any] {
        lock.lock()
        let steps = trainingSteps
        let tau = emaDecay
        let avgE = avgEnergy
        let diag = collapseDiagnosticsLocked()
        lock.unlock()

        let memCount = database?.tableCounts()["jepa_memories"] ?? 0
        let evals = database?.listJEPAEvals(limit: 10) ?? []
        return [
            "ok": true,
            "architecture": "JEPA (Joint-Embedding Predictive Architecture — 100% Swift)",
            "model_id": modelID,
            "input_dim": Self.inputDim,
            "latent_dim": Self.latentDim,
            "ema_decay": tau,
            "target_encoder_stop_gradient": true,
            "training_steps": steps,
            "avg_prediction_energy": Self.round4(avgE),
            "memory_episodes": memCount,
            "collapse_diagnostics": diag,
            "modules": [
                "perception": "256-dim multi-scale word/stem/bigram/trigram + raw vector projection",
                "context_encoder": "256 -> 96 (SiLU) -> 64 residual MLP (L2-normalized)",
                "target_encoder": "EMA mirror (stop-gradient, tau=\(tau))",
                "predictor": "Action-conditioned residual latent transition (128 -> 96 -> 64)",
                "memory": "SQLite zigvee.db jepa_memories + FTS5 LocalRAG",
                "cost_critic": "Latent prediction energy + grounding + contradiction detector",
                "planner": "Multi-step latent rollout planner with constraint & memory scoring"
            ],
            "recent_evals": evals
        ]
    }

    private func collapseDiagnosticsLocked() -> [String: Any] {
        guard recentContextLatents.count >= 2 else {
            return [
                "sample_count": recentContextLatents.count,
                "mean_dim_std": 0.0,
                "collapse_risk": "insufficient_samples"
            ]
        }
        let stds = Self.perDimensionStd(recentContextLatents)
        let meanStd = stds.reduce(0.0, +) / Double(stds.count)
        let minStd = stds.min() ?? 0.0
        let maxStd = stds.max() ?? 0.0
        let risk: String
        if meanStd >= 0.05 {
            risk = "low"
        } else if meanStd >= 0.02 {
            risk = "moderate"
        } else {
            risk = "high"
        }
        return [
            "sample_count": recentContextLatents.count,
            "mean_dim_std": Self.round4(meanStd),
            "min_dim_std": Self.round4(minStd),
            "max_dim_std": Self.round4(maxStd),
            "collapse_risk": risk
        ]
    }

    // MARK: - Helpers

    private static func perDimensionMean(_ batch: [[Double]]) -> [Double] {
        guard let first = batch.first else { return [] }
        let d = first.count
        var mean = [Double](repeating: 0.0, count: d)
        let inv = 1.0 / Double(batch.count)
        for v in batch {
            for i in 0..<d { mean[i] += v[i] * inv }
        }
        return mean
    }

    private static func perDimensionStd(_ batch: [[Double]]) -> [Double] {
        guard batch.count >= 2, let first = batch.first else {
            return [Double](repeating: 0.0, count: Self.latentDim)
        }
        let d = first.count
        let mean = perDimensionMean(batch)
        var variance = [Double](repeating: 0.0, count: d)
        let inv = 1.0 / Double(batch.count)
        for v in batch {
            for i in 0..<d {
                let diff = v[i] - mean[i]
                variance[i] += diff * diff * inv
            }
        }
        return variance.map { sqrt($0 + 1e-8) }
    }

    private static func clip(_ v: Double, limit: Double = 1.0) -> Double {
        max(-limit, min(limit, v))
    }

    private static func round4(_ v: Double) -> Double {
        (v * 10_000.0).rounded() / 10_000.0
    }

    private static func encodeVectorJSON(_ vec: [Double]) -> String {
        let rounded = vec.map { round4($0) }
        guard let d = try? JSONSerialization.data(withJSONObject: rounded),
              let s = String(data: d, encoding: .utf8) else {
            return "[]"
        }
        return s
    }

    private static func decodeVectorJSON(_ json: String) -> [Double] {
        guard let d = json.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [Double] else {
            return []
        }
        return arr
    }
}
