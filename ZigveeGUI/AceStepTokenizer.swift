import Foundation

/// Pure-Swift Byte-Level BPE tokenizer compatible with Hugging Face `Qwen3-Embedding-0.6B/tokenizer.json`.
/// Handles special/added tokens (e.g. `<|endoftext|>`), GPT-2/Qwen3 byte-to-unicode mapping,
/// regex pre-tokenization, and BPE merge ranking with zero Python or external dependencies.
final class AceStepTokenizer: @unchecked Sendable {
    private let vocab: [String: Int32]
    private let mergeRanks: [String: Int]
    private let addedTokens: [(content: String, id: Int32)]
    private let byteToUnicode: [UInt8: Character]
    private let preTokenRegex: NSRegularExpression
    private var bpeCache: [String: [String]] = [:]
    private let cacheLock = NSLock()

    let eosTokenID: Int32

    init(tokenizerJSONURL: URL) throws {
        let data = try Data(contentsOf: tokenizerJSONURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let rawVocab = model["vocab"] as? [String: Any] else {
            throw NSError(
                domain: "AceStepTokenizer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid tokenizer.json at \(tokenizerJSONURL.path)"]
            )
        }

        var v: [String: Int32] = [:]
        v.reserveCapacity(rawVocab.count + 64)
        for (k, val) in rawVocab {
            if let num = val as? NSNumber {
                v[k] = num.int32Value
            }
        }

        var added: [(String, Int32)] = []
        if let rawAdded = root["added_tokens"] as? [[String: Any]] {
            for item in rawAdded {
                if let content = item["content"] as? String,
                   let id = (item["id"] as? NSNumber)?.int32Value,
                   !content.isEmpty {
                    added.append((content, id))
                    v[content] = id
                }
            }
        }
        // Longest special token first for greedy matching
        added.sort { $0.0.count > $1.0.count }

        var ranks: [String: Int] = [:]
        if let rawMerges = model["merges"] as? [Any] {
            ranks.reserveCapacity(rawMerges.count)
            for (idx, item) in rawMerges.enumerated() {
                if let pairStr = item as? String {
                    ranks[pairStr] = idx
                } else if let pairArr = item as? [String], pairArr.count == 2 {
                    ranks["\(pairArr[0]) \(pairArr[1])"] = idx
                }
            }
        }

        self.vocab = v
        self.mergeRanks = ranks
        self.addedTokens = added
        self.eosTokenID = v["<|endoftext|>"] ?? 151643
        self.byteToUnicode = Self.makeByteToUnicodeMap()

        // Qwen2 / Qwen3 GPT-4 style pre-tokenization pattern
        let pattern = #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#
        self.preTokenRegex = try NSRegularExpression(pattern: pattern, options: [])
    }

    /// Encodes text into Qwen3 token IDs, honoring special tokens and truncating to `maxLength`.
    func encode(_ text: String, maxLength: Int = 2048) -> [Int32] {
        guard !text.isEmpty, maxLength > 0 else { return [] }

        var result: [Int32] = []
        result.reserveCapacity(min(maxLength, max(16, text.count / 3)))

        // 1. Split text around added special tokens (e.g. `<|endoftext|>`)
        let segments = splitAroundAddedTokens(text)
        for seg in segments {
            if let specialID = seg.specialID {
                result.append(specialID)
                if result.count >= maxLength { break }
                continue
            }
            let chunk = seg.text
            let ns = chunk as NSString
            let matches = preTokenRegex.matches(in: chunk, options: [], range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let piece = ns.substring(with: m.range)
                let byteEncoded = encodeBytesToUnicode(piece)
                let tokens = bpe(byteEncoded)
                for tok in tokens {
                    if let id = vocab[tok] {
                        result.append(id)
                        if result.count >= maxLength { return result }
                    }
                }
            }
        }
        return result
    }

    private struct TextSegment {
        let text: String
        let specialID: Int32?
    }

    private func splitAroundAddedTokens(_ text: String) -> [TextSegment] {
        guard !addedTokens.isEmpty else { return [TextSegment(text: text, specialID: nil)] }

        var segments: [TextSegment] = []
        var cursor = text.startIndex
        var plainStart = cursor

        while cursor < text.endIndex {
            var matched: (String, Int32)? = nil
            for candidate in addedTokens {
                if text[cursor...].hasPrefix(candidate.content) {
                    matched = candidate
                    break
                }
            }
            if let m = matched {
                if plainStart < cursor {
                    segments.append(TextSegment(text: String(text[plainStart..<cursor]), specialID: nil))
                }
                segments.append(TextSegment(text: m.0, specialID: m.1))
                cursor = text.index(cursor, offsetBy: m.0.count)
                plainStart = cursor
            } else {
                cursor = text.index(after: cursor)
            }
        }
        if plainStart < text.endIndex {
            segments.append(TextSegment(text: String(text[plainStart..<text.endIndex]), specialID: nil))
        }
        return segments
    }

    private func encodeBytesToUnicode(_ s: String) -> String {
        var out = String()
        out.reserveCapacity(s.utf8.count)
        for b in s.utf8 {
            if let ch = byteToUnicode[b] {
                out.append(ch)
            }
        }
        return out
    }

    private func bpe(_ token: String) -> [String] {
        cacheLock.lock()
        if let cached = bpeCache[token] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var word = token.map { String($0) }
        if word.count <= 1 {
            return word
        }

        while word.count >= 2 {
            var bestRank = Int.max
            var bestIdx = -1
            for i in 0..<(word.count - 1) {
                let key = "\(word[i]) \(word[i + 1])"
                if let r = mergeRanks[key], r < bestRank {
                    bestRank = r
                    bestIdx = i
                }
            }
            if bestIdx == -1 { break }
            let mergedPair = word[bestIdx] + word[bestIdx + 1]
            let first = word[bestIdx]
            let second = word[bestIdx + 1]
            var nextWord: [String] = []
            nextWord.reserveCapacity(word.count)
            var i = 0
            while i < word.count {
                if i + 1 < word.count && word[i] == first && word[i + 1] == second {
                    nextWord.append(mergedPair)
                    i += 2
                } else {
                    nextWord.append(word[i])
                    i += 1
                }
            }
            word = nextWord
        }

        cacheLock.lock()
        if bpeCache.count < 20_000 {
            bpeCache[token] = word
        }
        cacheLock.unlock()
        return word
    }

    /// Standard GPT-2 / Qwen byte-to-unicode bijective mapping.
    private static func makeByteToUnicodeMap() -> [UInt8: Character] {
        var bs: [Int] = []
        bs.append(contentsOf: Int(UnicodeScalar("!").value)...Int(UnicodeScalar("~").value))
        bs.append(contentsOf: Int(UnicodeScalar("¡").value)...Int(UnicodeScalar("¬").value))
        bs.append(contentsOf: Int(UnicodeScalar("®").value)...Int(UnicodeScalar("ÿ").value))

        var cs = bs
        var n = 0
        for b in 0..<256 {
            if !bs.contains(b) {
                bs.append(b)
                cs.append(256 + n)
                n += 1
            }
        }
        var map: [UInt8: Character] = [:]
        for (b, c) in zip(bs, cs) {
            if let scalar = UnicodeScalar(c) {
                map[UInt8(b)] = Character(scalar)
            }
        }
        return map
    }
}
