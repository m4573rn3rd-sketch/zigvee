import Foundation

struct RAGSearchHit: Identifiable, Equatable, Sendable {
    let id: String
    let docId: String
    let sourceType: String // "memory", "chat", "file"
    let sourceId: String
    let title: String
    let path: String
    let snippet: String
    let content: String
    let score: Double
    let engine: String

    func toJSON() -> [String: Any] {
        [
            "docId": docId,
            "sourceType": sourceType,
            "sourceId": sourceId,
            "title": title,
            "path": path,
            "snippet": snippet,
            "content": content,
            "score": score,
            "engine": engine
        ]
    }
}

struct RAGIndexSummary: Equatable, Sendable {
    let memoryNotesIndexed: Int
    let conversationsIndexed: Int
    let filesIndexed: Int
    let totalDocuments: Int
    let totalChunks: Int
    let fts5Available: Bool

    func toJSON() -> [String: Any] {
        [
            "memoryNotesIndexed": memoryNotesIndexed,
            "conversationsIndexed": conversationsIndexed,
            "filesIndexed": filesIndexed,
            "totalDocuments": totalDocuments,
            "totalChunks": totalChunks,
            "fts5Available": fts5Available
        ]
    }
}

/// Cross-platform SQLite FTS5 + Local RAG engine backed by `zigvee.db`.
/// Indexes Markdown memory notes, past conversations, and local workspace files/folders
/// for instant BM25 full-text retrieval and cited prompt augmentation.
enum LocalRAG {
    static let indexableExtensions: Set<String> = [
        "md", "markdown", "txt", "swift", "py", "js", "ts", "tsx", "jsx",
        "json", "yaml", "yml", "toml", "html", "css", "sql", "sh", "zsh",
        "c", "h", "cpp", "hpp", "rs", "go", "java", "kt", "rb", "csv", "xml"
    ]

    static let ignoredDirectories: Set<String> = [
        ".git", ".build", ".swiftpm", "node_modules", "DerivedData", "Pods",
        "__pycache__", ".venv", "venv", "dist", "build", ".Trash"
    ]

    /// Splits text into overlapping chunks preferring paragraph (`\n\n`) and line (`\n`) boundaries.
    static func chunkText(_ text: String, maxChars: Int = 900, overlap: Int = 140) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let limit = max(120, maxChars)
        let safeOverlap = max(0, min(overlap, limit / 3))
        if trimmed.count <= limit { return [trimmed] }

        let chars = Array(trimmed)
        var chunks: [String] = []
        var start = 0

        while start < chars.count {
            let hardEnd = min(chars.count, start + limit)
            var end = hardEnd

            // Snap backward to a natural paragraph, newline, or space boundary when possible
            if hardEnd < chars.count {
                let minSnap = start + (limit * 2) / 3
                var snapped: Int? = nil
                var i = hardEnd
                while i > minSnap {
                    if i >= 2 && chars[i - 1] == "\n" && chars[i - 2] == "\n" {
                        snapped = i
                        break
                    }
                    i -= 1
                }
                if snapped == nil {
                    i = hardEnd
                    while i > minSnap {
                        if chars[i - 1] == "\n" || chars[i - 1] == " " {
                            snapped = i
                            break
                        }
                        i -= 1
                    }
                }
                if let s = snapped, s > start { end = s }
            }

            let piece = String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { chunks.append(piece) }
            if end >= chars.count { break }
            let nextStart = max(start + 1, end - safeOverlap)
            start = nextStart
        }
        return chunks
    }

    /// Extracts safe alphanumeric search tokens and formats a syntax-safe FTS5 MATCH expression.
    static func extractTerms(_ raw: String) -> [String] {
        let stopWords: Set<String> = [
            "the", "and", "for", "with", "that", "this", "from", "are", "was", "were",
            "have", "has", "had", "not", "but", "what", "how", "why", "who", "when", "where",
            "is", "it", "in", "on", "of", "to", "an", "do", "does", "can", "you", "your", "my", "me", "about", "which", "did", "will", "would", "could", "should", "please", "tell"
        ]
        var tokens: [String] = []
        var current = ""
        for ch in raw.lowercased() {
            if ch.isLetter || ch.isNumber || ch == "_" {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }

        var seen: Set<String> = []
        let filtered = tokens.filter { tok in
            guard tok.count >= 2 else { return false }
            return seen.insert(tok).inserted
        }
        let nonStop = filtered.filter { !stopWords.contains($0) }
        return nonStop.isEmpty ? filtered : nonStop
    }

    static func sanitizeFTS5Query(_ raw: String) -> String {
        let terms = extractTerms(raw).prefix(12)
        guard !terms.isEmpty else { return "" }
        // Quote each token with prefix wildcard for responsive partial matching (e.g. "sqlite"* OR "fts5"*)
        return terms.map { "\"\($0)\"*" }.joined(separator: " OR ")
    }

    private static func simpleHash(_ text: String) -> String {
        // Fast 64-bit FNV-1a hash for change detection
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }

    /// Indexes all Markdown memory notes and saved conversations currently stored inside `zigvee.db`.
    @discardableResult
    static func syncDatabaseSources(database: ZigveeDatabase) throws -> (memoryNotes: Int, conversations: Int) {
        var memCount = 0
        for note in database.listMemoryNotes() {
            let chunks = chunkText(note.content)
            guard !chunks.isEmpty else { continue }
            try database.upsertRAGDocument(
                docId: "memory:\(note.topic)",
                sourceType: "memory",
                sourceId: note.topic,
                title: "Memory: \(note.topic)",
                path: note.topic,
                contentHash: simpleHash(note.content),
                chunks: chunks
            )
            memCount += 1
        }

        var chatCount = 0
        for payload in database.listConversationPayloads() {
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? String else { continue }
            let title = (obj["title"] as? String) ?? "Chat \(id.prefix(8))"
            let messages = (obj["messages"] as? [[String: Any]]) ?? []
            var lines: [String] = []
            for m in messages {
                let role = (m["role"] as? String) ?? ""
                let content = (m["content"] as? String) ?? ""
                if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("\(role.uppercased()): \(content)")
                }
                if let subs = m["subMessages"] as? [[String: Any]] {
                    for sm in subs {
                        let sr = (sm["role"] as? String) ?? ""
                        let sc = (sm["content"] as? String) ?? ""
                        if !sc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            lines.append("  [\(sr.uppercased())]: \(sc)")
                        }
                    }
                }
            }
            let joined = lines.joined(separator: "\n\n")
            let chunks = chunkText(joined)
            guard !chunks.isEmpty else { continue }
            try database.upsertRAGDocument(
                docId: "chat:\(id)",
                sourceType: "chat",
                sourceId: id,
                title: title,
                path: "chat://\(id)",
                contentHash: simpleHash(joined),
                chunks: chunks
            )
            chatCount += 1
        }
        return (memCount, chatCount)
    }

    /// Recursively indexes readable text/code/markdown files from a local file or folder into `zigvee.db` FTS5.
    @discardableResult
    static func indexPath(
        _ url: URL,
        database: ZigveeDatabase,
        maxFileBytes: Int = 512 * 1024,
        maxFiles: Int = 400
    ) throws -> Int {
        let std = url.standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: std.path, isDirectory: &isDir) else { return 0 }

        var indexed = 0
        func processFile(_ fileURL: URL) {
            guard indexed < maxFiles else { return }
            let ext = fileURL.pathExtension.lowercased()
            let isDocument = ext == "pdf" || ext == "docx"
            guard isDocument || indexableExtensions.contains(ext) else { return }
            guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  let size = (attrs[.size] as? NSNumber)?.intValue,
                  size > 0, size <= (isDocument ? DocumentText.maxFileBytes : maxFileBytes) else { return }
            guard let text = isDocument ? try? DocumentText.extract(name: fileURL.lastPathComponent, data: Data(contentsOf: fileURL)) : try? String(contentsOf: fileURL, encoding: .utf8) else { return }
            let chunks = chunkText(text)
            guard !chunks.isEmpty else { return }
            let docId = "file:\(fileURL.path)"
            if (try? database.upsertRAGDocument(
                docId: docId,
                sourceType: "file",
                sourceId: fileURL.lastPathComponent,
                title: fileURL.lastPathComponent,
                path: fileURL.path,
                contentHash: simpleHash(text),
                chunks: chunks
            )) != nil {
                indexed += 1
            }
        }

        if !isDir.boolValue {
            processFile(std)
            return indexed
        }

        guard let enumerator = fm.enumerator(
            at: std,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        for case let itemURL as URL in enumerator {
            if indexed >= maxFiles { break }
            let vals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if vals?.isDirectory == true {
                if ignoredDirectories.contains(itemURL.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if vals?.isRegularFile == true {
                processFile(itemURL)
            }
        }
        return indexed
    }

    /// Re-indexes all DB sources (memory + chats) plus optional folder paths and returns full stats.
    @discardableResult
    static func rebuildIndex(database: ZigveeDatabase, folders: [URL] = []) throws -> RAGIndexSummary {
        let (mem, chats) = try syncDatabaseSources(database: database)
        var files = 0
        for folder in folders {
            files += try indexPath(folder, database: database)
        }
        let stats = database.ragStats()
        return RAGIndexSummary(
            memoryNotesIndexed: mem,
            conversationsIndexed: chats,
            filesIndexed: files,
            totalDocuments: stats.documents,
            totalChunks: stats.chunks,
            fts5Available: stats.fts5Available
        )
    }

    /// Runs instant BM25 FTS5 retrieval across `zigvee.db` (memory notes, conversations, and indexed files).
    static func search(
        query: String,
        database: ZigveeDatabase,
        sourceType: String? = nil,
        limit: Int = 8,
        autoSyncIfEmpty: Bool = true
    ) -> [RAGSearchHit] {
        if autoSyncIfEmpty && database.ragStats().chunks == 0 {
            _ = try? syncDatabaseSources(database: database)
        }
        let runtime = ZigveeRuntime.existing(databaseURL: database.databaseURL)
        let ftsQuery = sanitizeFTS5Query(query)
        let terms = extractTerms(query)
        let rows = database.searchRAGFTS(ftsQuery: ftsQuery, fallbackTerms: terms, sourceType: sourceType, limit: runtime == nil ? limit : max(limit, min(limit * 3, 40)))
        let hits = rows.enumerated().map { idx, row in
            RAGSearchHit(
                id: "\((row["docId"] as? String) ?? "doc")-\(idx)",
                docId: (row["docId"] as? String) ?? "",
                sourceType: (row["sourceType"] as? String) ?? "",
                sourceId: (row["sourceId"] as? String) ?? "",
                title: (row["title"] as? String) ?? "",
                path: (row["path"] as? String) ?? "",
                snippet: (row["snippet"] as? String) ?? "",
                content: (row["content"] as? String) ?? "",
                score: (row["score"] as? Double) ?? 0,
                engine: (row["engine"] as? String) ?? "fts5"
            )
        }
        return runtime?.rerank(query: query, hits: hits, limit: limit) ?? hits
    }

    /// Builds a cited RAG context block ready to inject into any LLM prompt.
    static func buildPromptContext(
        query: String,
        database: ZigveeDatabase,
        limit: Int = 5,
        maxChars: Int = 3200
    ) -> String? {
        let hits = search(query: query, database: database, limit: limit)
        guard !hits.isEmpty else { return nil }
        var lines: [String] = ["## Retrieved Local Knowledge (zigvee.db FTS5 RAG)"]
        var used = 0
        for (i, hit) in hits.enumerated() {
            let body = hit.content.count > 650 ? String(hit.content.prefix(650)) + "…" : hit.content
            let block = "[\(i + 1)] (\(hit.sourceType)) \(hit.title)\(hit.path.isEmpty ? "" : " — \(hit.path)")\n\(body)"
            if used + block.count > maxChars && i > 0 { break }
            lines.append(block)
            used += block.count
        }
        lines.append("## Total Hits: \(hits.count)") // Summary line
        return lines.joined(separator: "\n\n")
    }

    static func formatCitationSummary(_ hits: [RAGSearchHit]) -> String {
        if hits.isEmpty {
            return ""
        }
        var lines: [String] = []
        for (i, hit) in hits.enumerated() {
            lines.append("- [\(i + 1)] (\(hit.sourceType)) \(hit.title)\(hit.path.isEmpty ? "" : " — \(hit.path)")")
        }
        return "Sources:\n" + lines.joined(separator: "\n")
    }

    static func formatMarkdownHits(_ hits: [RAGSearchHit]) -> String {
        if hits.isEmpty {
            return "_No matching local documents._"
        } else {
            let lines = hits.map { hit in
                "- **\(hit.title)** (\(hit.sourceType)) — \(hit.snippet.split(whereSeparator: \.isWhitespace).joined(separator: " "))"
            }
            return lines.joined(separator: "\n")
        }
    }
}

extension LocalRAG {
    static func sanitizeForFTS5(_ raw: String) -> String {
        // Replace special characters that are not allowed in FTS5 queries
        let allowedCharacterSet = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let sanitized = raw.components(separatedBy: allowedCharacterSet.inverted).joined(separator: " ")
        return sanitized
    }
}
