#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation

enum LocalTools {
    static let maxToolRounds = 10
    static let maxOutputChars = 8000
    static let memoryToolNames: Set<String> = [
        "save_memory", "read_memory", "list_memories", "forget_memory", "search_knowledge"
    ]

    static let systemAddendum = """

    You have optional local tools on this computer (run_command, read_file, write_file, list_dir, \
    generate_image, save_memory, read_memory, list_memories, forget_memory). \
    CRITICAL RULES:
    - For greetings ("hi", "hello") and general knowledge questions (science, history, math, coding explanations), answer directly in plain text WITHOUT calling any tools.
    - When the user asks you to create, draw, or generate an image/picture, call generate_image with a vivid descriptive prompt.
    - ONLY call save_memory when the user explicitly asks you to remember something or shares a real personal preference/fact. NEVER invent or save placeholder text.
    - ONLY call read_memory or list_memories when the user specifically asks about saved memory notes (existing memory is already provided below when present).
    - Keep commands safe, concise, and focused on the user's request.
    """

    #if os(Windows)
    static let runCommandDescription = "Run a PowerShell command on this Windows machine and return its exit code, stdout, and stderr."
    #elseif os(macOS)
    static let runCommandDescription = "Run a shell command in zsh on this macOS machine and return its exit code, stdout, and stderr."
    #else
    static let runCommandDescription = "Run a shell command on this Linux machine and return its exit code, stdout, and stderr."
    #endif

    static let builtInNames = Set(schema.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })

    /// Built-in tools plus any provided by hot-loaded `tool_*` modules.
    static var activeSchema: [[String: Any]] { schema + (ZigveeRuntime.active?.hotToolSchemas() ?? []) }

    static let schema: [[String: Any]] = [
        [
            "type": "function",
            "function": [
                "name": "run_command",
                "description": runCommandDescription,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "command": [
                            "type": "string",
                            "description": "The shell command to execute."
                        ],
                        "cwd": [
                            "type": "string",
                            "description": "Optional working directory path (defaults to current directory)."
                        ]
                    ],
                    "required": ["command"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "read_file",
                "description": "Read the text contents of a local file.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": [
                            "type": "string",
                            "description": "Path to the file to read (supports ~)."
                        ],
                        "start_line": [
                            "type": "integer",
                            "description": "Optional 1-based start line (inclusive)."
                        ],
                        "end_line": [
                            "type": "integer",
                            "description": "Optional 1-based end line (inclusive)."
                        ]
                    ],
                    "required": ["path"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "write_file",
                "description": "Create or overwrite a local text file with the given content.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": [
                            "type": "string",
                            "description": "Destination file path (supports ~; parent directories are created)."
                        ],
                        "content": [
                            "type": "string",
                            "description": "Full text content to write to the file."
                        ]
                    ],
                    "required": ["path", "content"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "list_dir",
                "description": "List files and directories at a given path.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": [
                            "type": "string",
                            "description": "Directory path to list (defaults to current directory)."
                        ]
                    ],
                    "required": []
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "save_memory",
                "description": "Save a persistent Markdown (.md) memory note in ~/Documents/Zigvee/memory/. Appends a dated bullet to MEMORY.md by default, or to <topic>.md when topic is given.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "entry": [
                            "type": "string",
                            "description": "Concise fact, preference, or note to remember."
                        ],
                        "topic": [
                            "type": "string",
                            "description": "Optional topic filename (e.g. 'projects', 'preferences'). Omit or use 'memory' for MEMORY.md."
                        ]
                    ],
                    "required": ["entry"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "read_memory",
                "description": "Read a persistent Markdown (.md) memory file (MEMORY.md by default, or <topic>.md).",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "topic": [
                            "type": "string",
                            "description": "Optional topic name (omit for MEMORY.md)."
                        ]
                    ],
                    "required": []
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "list_memories",
                "description": "List all saved Markdown (.md) memory files in ~/Documents/Zigvee/memory/.",
                "parameters": [
                    "type": "object",
                    "properties": [:],
                    "required": []
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "forget_memory",
                "description": "Remove memory lines matching a search phrase from MEMORY.md or <topic>.md.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": [
                            "type": "string",
                            "description": "Case-insensitive text matching the outdated memory line(s) to remove."
                        ],
                        "topic": [
                            "type": "string",
                            "description": "Optional topic name (omit for MEMORY.md)."
                        ]
                    ],
                    "required": ["query"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "search_knowledge",
                "description": "Search Zigvee's local SQLite FTS5 RAG knowledge base (past conversations, Markdown memory notes, and indexed workspace files) for relevant facts and citations.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": [
                            "type": "string",
                            "description": "Keywords or natural language question to search across zigvee.db."
                        ],
                        "source_type": [
                            "type": "string",
                            "enum": ["all", "memory", "chat", "file"],
                            "description": "Optional filter: 'memory', 'chat', 'file', or 'all' (default)."
                        ],
                        "limit": [
                            "type": "integer",
                            "description": "Maximum number of matching chunks to return (default 5, max 12)."
                        ]
                    ],
                    "required": ["query"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "generate_image",
                "description": "Generate an AI image using Nano Banana 3 (cloud), Local Metal Diffusion (offline), or a connected MCP Server, and save it to the Media Manager library (~/Documents/Zigvee/media/).",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "prompt": [
                            "type": "string",
                            "description": "Detailed visual description of the image to generate."
                        ],
                        "aspect_ratio": [
                            "type": "string",
                            "description": "Optional aspect ratio: '1:1', '16:9', '9:16', '4:3', or '3:2' (defaults to '1:1')."
                        ],
                        "backend": [
                            "type": "string",
                            "description": "Optional backend: 'auto' (default), 'nano_banana_3', 'local', or 'mcp'."
                        ]
                    ],
                    "required": ["prompt"]
                ]
            ]
        ]
    ]

    enum ConfirmationDecision {
        case allow
        case deny
        case quit
    }

    static func isErrorResult(_ resultStr: String, summary: String) -> Bool {
        let lowerSum = summary.lowercased()
        if lowerSum.hasPrefix("error:") || lowerSum.hasPrefix("not found:") || lowerSum.contains("failed:") {
            return true
        }
        if lowerSum.hasPrefix("exit ") && !lowerSum.hasPrefix("exit 0") {
            return true
        }
        if let data = resultStr.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if obj["error"] != nil { return true }
            if let code = obj["exit_code"] as? Int, code != 0 { return true }
        }
        return false
    }

    static func truncate(_ text: String, limit: Int = maxOutputChars) -> String {
        guard text.count > limit else { return text }
        let extra = text.count - limit
        return String(text.prefix(limit)) + "\n... [truncated \(extra) chars of \(text.count)]"
    }

    static func jsonString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"error\":\"Failed to serialize JSON\"}"
        }
        return str
    }

    static func formatPreview(name: String, args: [String: Any]) -> String {
        var lines: [String] = [ANSI.style("\(ANSI.bold);\(ANSI.yellow)", "Tool request: \(name)")]
        if let version = ZigveeRuntime.active?.hotToolVersion(name) {
            lines.append(ANSI.style(ANSI.yellow, "  runs hot-loaded module v\(version)\(builtInNames.contains(name) ? " instead of the built-in" : "")"))
        }
        switch name {
        case "run_command":
            let cmd = (args["command"] as? String) ?? ""
            if let cwd = args["cwd"] as? String, !cwd.isEmpty {
                lines.append(ANSI.style(ANSI.dim, "  cwd: \(cwd)"))
            }
            lines.append("  $ \(ANSI.style(ANSI.bold, cmd))")
        case "write_file":
            let path = (args["path"] as? String) ?? ""
            let content = (args["content"] as? String) ?? ""
            let contentLines = content.components(separatedBy: .newlines)
            lines.append("  path: \(ANSI.style(ANSI.bold, path)) (\(content.utf8.count) bytes, \(contentLines.count) lines)")
            for previewLine in contentLines.prefix(12) {
                lines.append(ANSI.style(ANSI.dim, "    | \(String(previewLine.prefix(120)))"))
            }
            if contentLines.count > 12 {
                lines.append(ANSI.style(ANSI.dim, "    | ... (\(contentLines.count - 12) more lines)"))
            }
        case "read_file":
            let path = (args["path"] as? String) ?? ""
            let start = args["start_line"] as? Int
            let end = args["end_line"] as? Int
            let range = (start != nil || end != nil)
                ? " (lines \(start ?? 1)-\(end.map(String.init) ?? "end"))"
                : ""
            lines.append("  path: \(ANSI.style(ANSI.bold, path))\(range)")
        case "list_dir":
            let path = (args["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "."
            lines.append("  path: \(ANSI.style(ANSI.bold, path))")
        case "save_memory":
            let topic = (args["topic"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "MEMORY.md"
            let entry = (args["entry"] as? String) ?? ""
            lines.append("  file: \(ANSI.style(ANSI.bold, topic.hasSuffix(".md") ? topic : (topic == "memory" ? "MEMORY.md" : "\(topic).md")))")
            lines.append("  note: \(ANSI.style(ANSI.dim, String(entry.prefix(160))))")
        case "read_memory":
            let topic = (args["topic"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "MEMORY.md"
            lines.append("  file: \(ANSI.style(ANSI.bold, topic))")
        case "list_memories":
            lines.append("  dir: \(ANSI.style(ANSI.bold, MemoryStore.shared.directory.path))")
        case "forget_memory":
            let topic = (args["topic"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "MEMORY.md"
            let query = (args["query"] as? String) ?? ""
            lines.append("  file: \(ANSI.style(ANSI.bold, topic))  remove matching: \"\(query)\"")
        case "search_knowledge":
            let query = (args["query"] as? String) ?? ""
            lines.append("  query: \(ANSI.style(ANSI.bold, String(query.prefix(160))))")
        case "generate_image":
            let prompt = (args["prompt"] as? String) ?? ""
            let ratio = (args["aspect_ratio"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "1:1"
            let backend = (args["backend"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "auto"
            lines.append("  backend: \(ANSI.style(ANSI.bold, backend))  aspect: \(ratio)")
            lines.append("  prompt: \(ANSI.style(ANSI.dim, String(prompt.prefix(200))))")
        default:
            lines.append("  args: \(jsonString(args))")
        }
        return lines.joined(separator: "\n")
    }

    static func confirm(
        name: String,
        args: [String: Any],
        autoApproveAll: Bool,
        approvedTools: inout Set<String>
    ) -> ConfirmationDecision {
        TerminalIO.writeOut("\n\(formatPreview(name: name, args: args))\n")

        if autoApproveAll || approvedTools.contains(name) {
            TerminalIO.writeOut(ANSI.style(ANSI.dim, "  [auto-approved]\n"))
            return .allow
        }

        let prompt = ANSI.style(ANSI.yellow, "  Allow \(name)? [y/N/a(lways)/q(uit)] ")
        guard let raw = TerminalIO.readConfirmationLine(prompt) else {
            TerminalIO.writeOut(
                ANSI.style(ANSI.yellow, "  [denied: no interactive terminal for confirmation; pass --yes to auto-approve]\n")
            )
            return .deny
        }

        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "y", "yes":
            return .allow
        case "a", "always":
            approvedTools.insert(name)
            TerminalIO.writeOut(ANSI.style(ANSI.dim, "  [will auto-approve '\(name)' for the rest of this session]\n"))
            return .allow
        case "q", "quit":
            return .quit
        default:
            return .deny
        }
    }

    static func execute(name: String, args: [String: Any]) -> (result: String, summary: String) {
        execute(name: name, args: args, memoryStore: .shared)
    }

    static func execute(
        name: String,
        args: [String: Any],
        memoryStore: MemoryStore
    ) -> (result: String, summary: String) {
        if let hot = ZigveeRuntime.existing(databaseURL: memoryStore.databaseURL)?.runHotTool(name: name, args: args) {
            return hot
        }
        switch name {
        case "run_command":
            return runCommand(args: args)
        case "read_file":
            return readFile(args: args)
        case "write_file":
            return writeFile(args: args)
        case "list_dir":
            return listDir(args: args)
        case "save_memory":
            return saveMemory(args: args, store: memoryStore)
        case "read_memory":
            return readMemory(args: args, store: memoryStore)
        case "list_memories":
            return listMemories(store: memoryStore)
        case "forget_memory":
            return forgetMemory(args: args, store: memoryStore)
        case "search_knowledge":
            return searchKnowledge(args: args, store: memoryStore)
        case "generate_image":
            return (
                jsonString(["error": "generate_image is handled natively inside Zigvee.app (Media Manager)."]),
                "generate_image requires Zigvee.app"
            )
        default:
            return (jsonString(["error": "Unknown tool: \(name)"]), "unknown tool: \(name)")
        }
    }

    private static func runCommand(args: [String: Any]) -> (String, String) {
        let command = ((args["command"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else {
            return (jsonString(["error": "Empty command"]), "error: empty command")
        }

        let process = Process()
        #if os(Windows)
        let shell = WindowsPlatform.shell(for: command)
        process.executableURL = shell.executable
        process.arguments = shell.arguments
        #else
        let shellPath = ["/bin/zsh", "/bin/bash", "/bin/sh"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        } ?? "/bin/sh"
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = shellPath.hasSuffix("/sh") ? ["-c", command] : ["-lc", command]
        #endif
        if let cwd = args["cwd"] as? String, !cwd.isEmpty {
            process.currentDirectoryURL = expandPath(cwd)
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return (jsonString(["error": error.localizedDescription]), "error: \(error.localizedDescription)")
        }

        // Drain both pipes while the command runs; otherwise a command that prints more than the pipe
        // buffer holds would block until the timeout.
        final class PipeDataBox: @unchecked Sendable {
            var out = Data()
            var err = Data()
        }

        let drained = DispatchGroup()
        let box = PipeDataBox()
        DispatchQueue.global().async(group: drained) { box.out = outPipe.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: drained) { box.err = errPipe.fileHandleForReading.readDataToEndOfFile() }

        let deadline = Date().addingTimeInterval(120)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            return (jsonString(["error": "Command timed out after 120 seconds"]), "timed out (120s)")
        }
        process.waitUntilExit()
        // A background grandchild can keep the pipe open after the command itself has exited: don't wait for it forever.
        guard drained.wait(timeout: .now() + 10) == .success else {
            return (jsonString(["exit_code": Int(process.terminationStatus), "stdout": "", "stderr": "Output not captured: a background process is still holding it open."]),
                    "exit \(process.terminationStatus)")
        }
        let outData = box.out
        let errData = box.err

        let stdout = truncate(String(decoding: outData, as: UTF8.self))
        let stderr = truncate(String(decoding: errData, as: UTF8.self))

        let payload: [String: Any] = [
            "exit_code": Int(process.terminationStatus),
            "stdout": stdout,
            "stderr": stderr
        ]
        let firstLine = (stdout.isEmpty ? stderr : stdout)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .first ?? ""
        let preview = firstLine.isEmpty ? "" : " — \(String(firstLine.prefix(100)))"
        return (jsonString(payload), "exit \(process.terminationStatus)\(preview)")
    }

    private static func readFile(args: [String: Any]) -> (String, String) {
        let rawPath = (args["path"] as? String) ?? ""
        let url = expandPath(rawPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (jsonString(["error": "File not found: \(url.path)"]), "not found: \(url.path)")
        }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let allLines = text.components(separatedBy: .newlines)
            let start = max(1, (args["start_line"] as? Int) ?? 1)
            let end = min(allLines.count, (args["end_line"] as? Int) ?? allLines.count)
            let selected = start <= end ? Array(allLines[(start - 1)..<end]) : []
            let numbered = selected.enumerated().map { "\(start + $0.offset): \($0.element)" }.joined(separator: "\n")
            let payload: [String: Any] = [
                "path": url.path,
                "total_lines": allLines.count,
                "content": truncate(numbered)
            ]
            return (jsonString(payload), selected.isEmpty ? "no lines in that range: \(url.path) has \(allLines.count) lines" : "read \(selected.count) lines from \(url.path)")
        } catch {
            return (jsonString(["error": error.localizedDescription]), "error: \(error.localizedDescription)")
        }
    }

    private static func writeFile(args: [String: Any]) -> (String, String) {
        let rawPath = (args["path"] as? String) ?? ""
        let content = (args["content"] as? String) ?? ""

        // Check if the path is empty after trimming whitespace
        guard !rawPath.trimmingCharacters(in: .whitespaces).isEmpty else {
            return (jsonString(["error": "No file path was given."]), "error: no file path was given")
        }

        let url = expandPath(rawPath)
        let parentDir = url.deletingLastPathComponent()
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &isDir), !isDir.boolValue {
            let msg = "Cannot create directory '\(parentDir.path)' because a regular file already exists at that path. Remove or rename that file first."
            return (jsonString(["error": msg]), "error: \(msg)")
        }
        do {
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true
            )
            try content.write(to: url, atomically: true, encoding: .utf8)
            let payload: [String: Any] = [
                "ok": true,
                "path": url.path,
                "bytes_written": content.utf8.count
            ]
            return (jsonString(payload), "wrote \(content.count) chars to \(url.path)")
        } catch {
            return (jsonString(["error": error.localizedDescription]), "error: \(error.localizedDescription)")
        }
    }

    private static func listDir(args: [String: Any]) -> (String, String) {
        let rawPath = (args["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "."
        let url = expandPath(rawPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return (jsonString(["error": "Directory not found: \(url.path)"]), "not found: \(url.path)")
        }
        do {
            let urls = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: []
            )
            let sorted = urls.sorted { a, b in
                let aDir = (try? a.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let bDir = (try? b.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if aDir != bDir { return aDir }
                return a.lastPathComponent.lowercased() < b.lastPathComponent.lowercased()
            }
            let entries: [[String: Any]] = sorted.prefix(200).map { entry in
                let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let dir = vals?.isDirectory ?? false
                return [
                    "name": entry.lastPathComponent,
                    "type": dir ? "dir" : "file",
                    "size": dir ? 0 : (vals?.fileSize ?? 0)
                ]
            }
            let payload: [String: Any] = [
                "path": url.path,
                "entries": entries,
                "total_entries": sorted.count
            ]
            let summary = entries.count < sorted.count ? "first \(entries.count) of \(sorted.count) entries in \(url.path)" : "\(sorted.count) entries in \(url.path)"
            return (jsonString(payload), summary)
        } catch {
            return (jsonString(["error": error.localizedDescription]), "error: \(error.localizedDescription)")
        }
    }

    private static func saveMemory(args: [String: Any], store: MemoryStore) -> (String, String) {
        let entry = ((args["entry"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = entry.lowercased()
        let isPlaceholder = lower.isEmpty
            || lower == "your detailed entry here."
            || lower == "your detailed entry here"
            || lower.contains("placeholder")
            || lower == "additional details to add to the memory note."
        if isPlaceholder {
            return (
                jsonString(["error": "Skipped saving placeholder memory entry. Only save real facts requested by the user."]),
                "skipped placeholder entry"
            )
        }
        let topic = args["topic"] as? String
        do {
            let url = try store.appendEntry(topic: topic, entry: entry)
            let payload: [String: Any] = [
                "ok": true,
                "file": url.lastPathComponent,
                "path": url.path
            ]
            return (jsonString(payload), "saved to \(url.lastPathComponent)")
        } catch {
            return (jsonString(["error": error.localizedDescription]), "error: \(error.localizedDescription)")
        }
    }

    private static func readMemory(args: [String: Any], store: MemoryStore) -> (String, String) {
        let topic = args["topic"] as? String
        do {
            let url = try store.resolveFileURL(topic: topic)
            let content: String
            do {
                content = try store.read(topic: topic)
            } catch MemoryStoreError.fileNotFound {
                let payload: [String: Any] = [
                    "file": url.lastPathComponent,
                    "content": "",
                    "note": "No memory saved yet. Reply directly to the user without saving placeholder text."
                ]
                return (jsonString(payload), "\(url.lastPathComponent) is empty")
            }
            let payload: [String: Any] = [
                "file": url.lastPathComponent,
                "path": url.path,
                "content": truncate(content)
            ]
            return (jsonString(payload), "read \(url.lastPathComponent) (\(GGUFInspector.formatByteCount(Int64(content.utf8.count))))")
        } catch {
            return (jsonString(["error": error.localizedDescription]), "error: \(error.localizedDescription)")
        }
    }

    private static func listMemories(store: MemoryStore) -> (String, String) {
        let files = store.listFiles()
        let entries: [[String: Any]] = files.map { f in
            [
                "file": f.name,
                "topic": f.topic,
                "path": f.url.path,
                "bytes": f.bytes
            ]
        }
        let payload: [String: Any] = [
            "directory": store.directory.path,
            "files": entries
        ]
        return (jsonString(payload), "\(entries.count) memory file\(entries.count == 1 ? "" : "s")")
    }

    private static func forgetMemory(args: [String: Any], store: MemoryStore) -> (String, String) {
        let query = (args["query"] as? String) ?? ""
        let topic = args["topic"] as? String
        do {
            let url = try store.resolveFileURL(topic: topic)
            let removed = try store.forget(topic: topic, matching: query)
            let payload: [String: Any] = [
                "ok": true,
                "file": url.lastPathComponent,
                "removed_lines": removed
            ]
            let message = removed == 0 ? "nothing matched \"\(query)\" in \(url.lastPathComponent)" : "removed \(removed) line\(removed == 1 ? "" : "s") from \(url.lastPathComponent)"
            return (jsonString(payload), message)
        } catch {
            return (jsonString(["error": error.localizedDescription]), "error: \(error.localizedDescription)")
        }
    }

    private static func searchKnowledge(args: [String: Any], store: MemoryStore) -> (String, String) {
        let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return (jsonString(["error": "Query cannot be empty."]), "empty search query")
        }
        let rawSource = (args["source_type"] as? String)?.lowercased()
        let sourceFilter: String? = (rawSource == nil || rawSource == "all" || rawSource == "") ? nil : rawSource
        let limit = max(1, min(12, (args["limit"] as? Int) ?? 5))
        guard let db = try? ZigveeDatabase.shared(at: store.databaseURL) else {
            return (jsonString(["error": "Could not open zigvee.db"]), "database unavailable")
        }
        _ = try? LocalRAG.syncDatabaseSources(database: db)
        let hits = LocalRAG.search(query: query, database: db, sourceType: sourceFilter, limit: limit)
        let payload: [String: Any] = [
            "query": query,
            "count": hits.count,
            "hits": hits.map { $0.toJSON() }
        ]
        return (jsonString(payload), hits.isEmpty ? "nothing found for \"\(query)\"" : "found \(hits.count) knowledge hit(s) in zigvee.db")
    }
}

extension LocalTools {
    static func sanitize(_ text: String) -> String {
        // Remove any characters that are not alphanumeric or whitespace
        return text.components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: " ")
    }
}

/// A value that several threads may read and write. Each access is locked on its own; a read followed by a write is not one step.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}
