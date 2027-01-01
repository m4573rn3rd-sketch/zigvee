import Foundation

struct MemoryFileInfo: Identifiable, Equatable {
    var id: String { name }
    let name: String      // e.g. "MEMORY.md" or "projects.md"
    let topic: String     // e.g. "memory" or "projects"
    let url: URL
    let bytes: Int
    let modifiedDate: Date
}

enum MemoryStoreError: LocalizedError {
    case invalidTopic(String)
    case emptyEntry
    case fileNotFound(String)

    var errorDescription: String? {
        switch self {
        case .invalidTopic(let raw):
            return "Invalid memory topic '\(raw)'. Use letters, numbers, spaces, hyphens, or underscores."
        case .emptyEntry:
            return "Memory entry cannot be empty."
        case .fileNotFound(let name):
            return "Memory file not found: \(name)"
        }
    }
}

/// Manages persistent Markdown memory notes stored inside `zigvee.db` (`memory_notes` table),
/// automatically migrating any legacy `.md` files from disk on first open.
final class MemoryStore {
    static let defaultMainFileName = "MEMORY.md"
    static let defaultMaxPromptChars = 2600

    /// Shared store backed by `zigvee.db` (`ZigveeDatabase.defaultDatabaseURL`),
    /// auto-migrating legacy Markdown files from `~/Documents/Zigvee/memory` (or override dir).
    static var shared: MemoryStore {
        if let env = ProcessInfo.processInfo.environment["LOCAL_AI_MEMORY_DIR"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let dir = expandPath(env)
            return MemoryStore(directory: dir, databaseURL: dir.appendingPathComponent("zigvee.db"))
        }
        #if os(macOS)
        if let saved = UserDefaults.standard.string(forKey: "zigvee_storage_memoryFiles"),
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let dir = expandPath(saved)
            return MemoryStore(directory: dir, databaseURL: ZigveeDatabase.defaultDatabaseURL)
        }
        #endif
        return MemoryStore(
            directory: expandPath("~/Documents/Zigvee/memory"),
            databaseURL: ZigveeDatabase.defaultDatabaseURL
        )
    }

    let directory: URL
    let databaseURL: URL
    private let databaseLock = NSLock()
    private var cachedDatabase: ZigveeDatabase?
    private var didMigrateLegacy = false

    init(directory: URL, databaseURL: URL? = nil) {
        self.directory = directory.standardizedFileURL
        self.databaseURL = (databaseURL ?? directory.appendingPathComponent("zigvee.db")).standardizedFileURL
    }

    /// Lazily opens `zigvee.db` and performs one-time import of any legacy `.md` files in `directory`.
    private func openDatabase() throws -> ZigveeDatabase {
        databaseLock.lock()
        defer { databaseLock.unlock() }
        let db: ZigveeDatabase
        if let existing = cachedDatabase {
            db = existing
        } else {
            db = try ZigveeDatabase.shared(at: databaseURL)
            cachedDatabase = db
        }
        if !didMigrateLegacy {
            didMigrateLegacy = true
            migrateLegacyMarkdownFilesIfNeeded(db: db)
        }
        return db
    }

    private func migrateLegacyMarkdownFilesIfNeeded(db: ZigveeDatabase) {
        let markerKey = "memory_md_\(directory.path)"
        if db.getKV(namespace: "migration", key: markerKey) != nil {
            return
        }
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in urls where url.pathExtension.lowercased() == "md" {
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                guard vals?.isRegularFile != false else { continue }
                let filename = url.lastPathComponent
                if db.getMemoryNote(topic: filename) == nil,
                   let text = try? String(contentsOf: url, encoding: .utf8) {
                    try? db.upsertMemoryNote(
                        topic: filename,
                        content: text,
                        updatedAt: vals?.contentModificationDate ?? Date()
                    )
                }
            }
        }
        try? db.setKV(namespace: "migration", key: markerKey, json: "true")
    }

    /// Ensures the database parent folder (and memory directory if needed) exists on disk.
    func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    /// Resolves a topic name to a safe `.md` note key strictly inside `directory`.
    /// Empty/`nil`/`"memory"` maps to `MEMORY.md`. Rejects path traversal (`..`, `/`, `\`).
    func resolveFileURL(topic: String?) throws -> URL {
        let raw = (topic ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            return directory.appendingPathComponent(Self.defaultMainFileName)
        }

        // Reject path traversal or nested directory attempts
        if raw.contains("..") || raw.contains("/") || raw.contains("\\") {
            throw MemoryStoreError.invalidTopic(raw)
        }

        var stem = raw
        if stem.lowercased().hasSuffix(".md") {
            stem = String(stem.dropLast(3))
        }
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)

        if stem.isEmpty || stem.lowercased() == "memory" {
            return directory.appendingPathComponent(Self.defaultMainFileName)
        }

        // Convert spaces/underscores to hyphens and keep only safe filename characters
        let lower = stem.lowercased()
        var slug = ""
        var lastWasDash = false
        for ch in lower {
            if ch.isLetter || ch.isNumber {
                slug.append(ch)
                lastWasDash = false
            } else if ch == " " || ch == "-" || ch == "_" {
                if !slug.isEmpty && !lastWasDash {
                    slug.append("-")
                    lastWasDash = true
                }
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }

        guard !slug.isEmpty else {
            throw MemoryStoreError.invalidTopic(raw)
        }

        let candidate = directory.appendingPathComponent("\(slug).md").standardizedFileURL
        let basePrefix = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        guard candidate.path.hasPrefix(basePrefix) else {
            throw MemoryStoreError.invalidTopic(raw)
        }
        return candidate
    }

    /// Lists all Markdown memory notes in `zigvee.db` (`MEMORY.md` first, then alphabetical).
    func listFiles() -> [MemoryFileInfo] {
        guard let db = try? openDatabase() else { return [] }
        let iso = ISO8601DateFormatter()
        return db.listMemoryNotes().map { row in
            let name = row.topic
            let url = directory.appendingPathComponent(name)
            let topic = name == Self.defaultMainFileName
                ? "memory"
                : url.deletingPathExtension().lastPathComponent
            return MemoryFileInfo(
                name: name,
                topic: topic,
                url: url,
                bytes: row.content.utf8.count,
                modifiedDate: iso.date(from: row.updatedAt) ?? .distantPast
            )
        }.sorted { a, b in
            if a.name == Self.defaultMainFileName && b.name != Self.defaultMainFileName {
                return true
            } else if a.name != Self.defaultMainFileName && b.name == Self.defaultMainFileName {
                return false
            } else {
                if a.modifiedDate != b.modifiedDate {
                    return a.modifiedDate > b.modifiedDate
                } else {
                    return a.name < b.name
                }
            }
        }
    }

    /// Reads the full Markdown contents of `MEMORY.md` or `<topic>.md` from `zigvee.db`.
    func read(topic: String? = nil) throws -> String {
        let url = try resolveFileURL(topic: topic)
        let db = try openDatabase()
        guard let note = db.getMemoryNote(topic: url.lastPathComponent) else {
            throw MemoryStoreError.fileNotFound(url.lastPathComponent)
        }
        return note.content
    }

    /// Appends a dated Markdown bullet entry to `MEMORY.md` (or `<topic>.md`) in `zigvee.db`.
    @discardableResult
    func appendEntry(topic: String? = nil, entry: String, date: Date = Date()) throws -> URL {
        let cleaned = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw MemoryStoreError.emptyEntry
        }

        let url = try resolveFileURL(topic: topic)
        let db = try openDatabase()

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let dateStamp = fmt.string(from: date)

        // Avoid double-bulleting if the model already prefixed with "- " or "* "
        let body = cleaned.hasPrefix("- ") || cleaned.hasPrefix("* ") ? String(cleaned.dropFirst(2)) : cleaned
        let bullet = "- [\(dateStamp)] \(body)\n"

        let updated: String
        if var existing = db.getMemoryNote(topic: url.lastPathComponent)?.content {
            // A fact that is already saved, on any date, is not saved again.
            let known = existing.components(separatedBy: "\n").contains { line in
                guard let stamp = line.range(of: #"^- \[\d{4}-\d{2}-\d{2}\] "#, options: .regularExpression) else { return false }
                return line[stamp.upperBound...].lowercased() == body.lowercased()
            }
            if known { return url }
            if !existing.isEmpty && !existing.hasSuffix("\n") {
                existing.append("\n")
            }
            existing.append(bullet)
            updated = existing
        } else {
            let heading = titleForFile(url.lastPathComponent)
            updated = "# \(heading)\n\n\(bullet)"
        }

        try db.upsertMemoryNote(topic: url.lastPathComponent, content: updated, updatedAt: date)
        return url
    }

    /// Overwrites a Markdown memory note with full edited content in `zigvee.db`.
    @discardableResult
    func writeFull(topic: String? = nil, content: String) throws -> URL {
        let url = try resolveFileURL(topic: topic)
        let db = try openDatabase()
        var text = content
        if !text.isEmpty && !text.hasSuffix("\n") {
            text.append("\n")
        }
        try db.upsertMemoryNote(topic: url.lastPathComponent, content: text)
        return url
    }

    /// Removes lines containing `query` (case-insensitive) from the memory note and returns how many lines were removed.
    @discardableResult
    func forget(topic: String? = nil, matching query: String) throws -> Int {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return 0 }

        let url = try resolveFileURL(topic: topic)
        let db = try openDatabase()
        guard let existing = db.getMemoryNote(topic: url.lastPathComponent)?.content else {
            throw MemoryStoreError.fileNotFound(url.lastPathComponent)
        }

        let lines = existing.components(separatedBy: .newlines)
        var kept: [String] = []
        var removed = 0

        for line in lines {
            // Never strip the top-level Markdown heading
            if line.range(of: "^#{1,6} ", options: .regularExpression) != nil {
                kept.append(line)
            } else if line.localizedCaseInsensitiveContains(q) {
                removed += 1
            } else {
                kept.append(line)
            }
        }

        if removed > 0 {
            let updated = kept.joined(separator: "\n")
            try db.upsertMemoryNote(topic: url.lastPathComponent, content: updated)
        }
        return removed
    }

    /// Deletes a memory note by topic (or filename) from `zigvee.db`.
    func deleteFile(topic: String?) throws {
        let url = try resolveFileURL(topic: topic)
        let db = try openDatabase()
        try db.deleteMemoryNote(topic: url.lastPathComponent)
    }

    /// Builds a compact Markdown memory block to inject into the system prompt so the model recalls saved notes.
    func systemPromptBlock(maxChars: Int = defaultMaxPromptChars) -> String? {
        let files = listFiles()
        guard !files.isEmpty else { return nil }

        var parts: [String] = []
        if let mainText = try? read(topic: nil) {
            let trimmed = mainText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let capped: String
                if trimmed.count > maxChars {
                    capped = "... [older memory truncated; call read_memory for full file]\n" + String(trimmed.suffix(maxChars))
                } else {
                    capped = trimmed
                }
                parts.append(capped)
            }
        }

        let extraTopics = files.filter { $0.name != Self.defaultMainFileName }.map(\.topic)
        if !extraTopics.isEmpty {
            parts.append("Additional topic memory files available via read_memory(topic): \(extraTopics.joined(separator: ", "))")
        }

        guard !parts.isEmpty else { return nil }
        return """
        \n\n## Persistent User Memory (\(databaseURL.path))
        \(parts.joined(separator: "\n\n"))
        """
    }

    private func titleForFile(_ filename: String) -> String {
        if filename == Self.defaultMainFileName {
            return "Zigvee Memory"
        }
        let stem = (filename as NSString).deletingPathExtension
        return stem
            .split(separator: "-")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

extension MemoryStore {
    static func sanitizeTopic(_ topic: String?) -> String? {
        guard let topic = topic else { return nil }
        let sanitized = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? nil : sanitized
    }
}
