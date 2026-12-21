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

/// Manages persistent Markdown (`.md`) memory files for both the CLI (`local-ai`) and macOS app (`Zigvee.app`).
final class MemoryStore {
    static let defaultMainFileName = "MEMORY.md"
    static let defaultMaxPromptChars = 2600

    /// Shared store defaulting to `~/Documents/Zigvee/memory` (or `LOCAL_AI_MEMORY_DIR` env / Settings override).
    static var shared: MemoryStore {
        if let env = ProcessInfo.processInfo.environment["LOCAL_AI_MEMORY_DIR"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return MemoryStore(directory: expandPath(env))
        }
        #if os(macOS)
        if let saved = UserDefaults.standard.string(forKey: "zigvee_storage_memoryFiles"),
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return MemoryStore(directory: expandPath(saved))
        }
        #endif
        return MemoryStore(directory: expandPath("~/Documents/Zigvee/memory"))
    }

    let directory: URL

    init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    /// Ensures the memory folder exists on disk.
    func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Resolves a topic name to a safe `.md` file URL strictly inside `directory`.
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

    /// Lists all `.md` memory files (`MEMORY.md` first, then alphabetical).
    func listFiles() -> [MemoryFileInfo] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let items: [MemoryFileInfo] = urls.compactMap { url in
            guard url.pathExtension.lowercased() == "md" else { return nil }
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard vals?.isRegularFile != false else { return nil }
            let name = url.lastPathComponent
            let topic = name == Self.defaultMainFileName
                ? "memory"
                : url.deletingPathExtension().lastPathComponent
            return MemoryFileInfo(
                name: name,
                topic: topic,
                url: url,
                bytes: vals?.fileSize ?? 0,
                modifiedDate: vals?.contentModificationDate ?? .distantPast
            )
        }

        return items.sorted { a, b in
            if a.name == Self.defaultMainFileName { return true }
            if b.name == Self.defaultMainFileName { return false }
            return a.name.lowercased() < b.name.lowercased()
        }
    }

    /// Reads the full Markdown contents of `MEMORY.md` or `<topic>.md`.
    func read(topic: String? = nil) throws -> String {
        let url = try resolveFileURL(topic: topic)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MemoryStoreError.fileNotFound(url.lastPathComponent)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Appends a dated Markdown bullet entry to `MEMORY.md` (or `<topic>.md`), creating the file if needed.
    @discardableResult
    func appendEntry(topic: String? = nil, entry: String, date: Date = Date()) throws -> URL {
        let cleaned = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw MemoryStoreError.emptyEntry
        }

        try ensureDirectory()
        let url = try resolveFileURL(topic: topic)
        let fm = FileManager.default

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let dateStamp = fmt.string(from: date)

        // Avoid double-bulleting if the model already prefixed with "- "
        let body = cleaned.hasPrefix("- ") ? String(cleaned.dropFirst(2)) : cleaned
        let bullet = "- [\(dateStamp)] \(body)\n"

        if fm.fileExists(atPath: url.path) {
            var existing = try String(contentsOf: url, encoding: .utf8)
            if !existing.isEmpty && !existing.hasSuffix("\n") {
                existing.append("\n")
            }
            existing.append(bullet)
            try existing.write(to: url, atomically: true, encoding: .utf8)
        } else {
            let heading = titleForFile(url.lastPathComponent)
            let initial = "# \(heading)\n\n\(bullet)"
            try initial.write(to: url, atomically: true, encoding: .utf8)
        }

        return url
    }

    /// Overwrites a `.md` memory file with full edited Markdown content.
    @discardableResult
    func writeFull(topic: String? = nil, content: String) throws -> URL {
        try ensureDirectory()
        let url = try resolveFileURL(topic: topic)
        var text = content
        if !text.isEmpty && !text.hasSuffix("\n") {
            text.append("\n")
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Removes lines containing `query` (case-insensitive) from the memory file and returns how many lines were removed.
    @discardableResult
    func forget(topic: String? = nil, matching query: String) throws -> Int {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return 0 }

        let url = try resolveFileURL(topic: topic)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MemoryStoreError.fileNotFound(url.lastPathComponent)
        }

        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines)
        var kept: [String] = []
        var removed = 0

        for line in lines {
            // Never strip the top-level Markdown heading
            if line.hasPrefix("# ") {
                kept.append(line)
            } else if line.localizedCaseInsensitiveContains(q) {
                removed += 1
            } else {
                kept.append(line)
            }
        }

        if removed > 0 {
            let updated = kept.joined(separator: "\n")
            try updated.write(to: url, atomically: true, encoding: .utf8)
        }
        return removed
    }

    /// Deletes a memory file by topic (or filename).
    func deleteFile(topic: String?) throws {
        let url = try resolveFileURL(topic: topic)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Builds a compact Markdown memory block to inject into the system prompt so the model recalls saved notes.
    func systemPromptBlock(maxChars: Int = defaultMaxPromptChars) -> String? {
        let files = listFiles()
        guard !files.isEmpty else { return nil }

        var parts: [String] = []
        let mainURL = directory.appendingPathComponent(Self.defaultMainFileName)
        if let mainText = try? String(contentsOf: mainURL, encoding: .utf8) {
            let trimmed = mainText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let capped: String
                if trimmed.count > maxChars {
                    capped = String(trimmed.prefix(maxChars)) + "\n... [memory truncated; call read_memory for full file]"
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
        \n\n## Persistent User Memory (\(directory.path))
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
