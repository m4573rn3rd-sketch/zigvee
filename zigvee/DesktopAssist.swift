import Foundation

/// Papers, internet lookups, model choice, earlier files and PDFs for the Linux and Windows window.
/// The work is in ChatAssist, DocumentText and PDFWriter; the page only shows buttons for it.
extension DesktopApp {
    /// What was added to a chat request, for the window to show under the reply.
    struct Assist {
        var body: [String: Any]
        var info: [String: Any] = [:]
        /// A ready stream event, or nil when nothing was added.
        var event: Data? {
            guard !info.isEmpty, let json = try? JSONSerialization.data(withJSONObject: ["zigvee": info]) else { return nil }
            return Data("data: ".utf8) + json + Data("\n\n".utf8)
        }
    }

    private static let lastLookup = LockedValue<(key: String, result: ChatAssist.Result)?>(nil)
    static let longestAttachment = 400_000

    static func lookupMode(_ value: Any?) -> LookupMode { (value as? String).flatMap(LookupMode.init(rawValue:)) ?? .auto }

    /// Picks the model and adds looked-up text to the newest question of this request only; the saved chat is not changed.
    /// `original` is the request before other context was added to it.
    func assist(_ body: [String: Any], original: [String: Any], settings: [String: Any]) -> Assist {
        var out = Assist(body: body)
        let provider = (body["provider"] as? String) ?? (settings["provider"] as? String) ?? "local"
        func isQuestion(_ message: [String: Any]) -> Bool { (message["role"] as? String) == "user" && (message["content"] as? String)?.hasPrefix("[Tool results]") != true }
        guard provider != "agy", provider != DesktopClaudeCLI.providerID,
              let asked = original["messages"] as? [[String: Any]], var messages = body["messages"] as? [[String: Any]], asked.count == messages.count,
              let index = asked.lastIndex(where: isQuestion), let prompt = asked[index]["content"] as? String, !prompt.isEmpty else { return out }

        let reasoning = (settings["reasoningModel"] as? String) ?? ""
        let hasPictures = (asked[index]["images"] as? [[String: Any]])?.isEmpty == false
        if (settings["autoModel"] as? Bool) == true, !reasoning.isEmpty, (settings["reasoningProvider"] as? String) == provider, !hasPictures,
           reasoning != (body["model"] as? String), ChatAssist.wantsReasoning(prompt) {
            out.body["model"] = reasoning
            out.info["model"] = reasoning
        }

        let papers = Self.lookupMode(settings["libraryMode"]), web = Self.lookupMode(settings["webMode"])
        // Each tool round sends the same question again: look things up once.
        let key = [papers.rawValue, web.rawValue, provider, prompt].joined(separator: "|")
        let result: ChatAssist.Result
        if let last = Self.lastLookup.value, last.key == key, messages.count > index + 1 { result = last.result } else {
            result = ChatAssist.lookUp(prompt: prompt, papers: papers, web: web, database: database, maxCharacters: provider == "local" ? 2400 : 12_000)
            Self.lastLookup.value = (key, result)
        }
        if !result.context.isEmpty {
            messages[index]["content"] = ((messages[index]["content"] as? String) ?? prompt) + result.context
            out.body["messages"] = messages
        }
        if !result.sources.isEmpty { out.info["sources"] = result.sources.map(\.json) }
        if !result.note.isEmpty { out.info["note"] = result.note }
        return out
    }

    func handleAssist(method: String, segments: [String], query: [String: String], body: [String: Any]?, rawBody: Data, reply: (Int, String, [String: Any]) -> Void) -> Bool {
        func attempt(_ work: () throws -> [String: Any]) {
            do { reply(200, "OK", try work()) } catch { reply(400, "Bad Request", ["error": error.localizedDescription]) }
        }
        func library() throws -> ZigveeDatabase {
            guard let database else { throw StudioError(message: "The Zigvee database could not be opened.") }
            return database
        }
        let text = { (key: String) in (body?[key] as? String) ?? "" }
        switch (method, segments.first ?? "", segments.count) {
        case ("GET", "greeting", 1):
            reply(200, "OK", ["greeting": ChatAssist.greeting()])

        case ("POST", "document-text", 1):
            attempt {
                let full = try DocumentText.extract(name: query["name"] ?? "file", data: rawBody)
                return ["text": full.count > Self.longestAttachment ? full.prefix(Self.longestAttachment) + "\n… (the rest of the file was left out)" : full]
            }

        case ("GET", "papers", 1):
            attempt { try papersState(library()) }

        case ("POST", "papers", 1):
            attempt {
                let db = try library()
                try PaperLibrary.add(name: query["name"] ?? "", data: rawBody, database: db)
                DispatchQueue.global(qos: .utility).async { PaperLibrary.prepareMeanings(database: db) }
                return papersState(db)
            }

        case ("DELETE", "papers", 2):
            attempt {
                let db = try library()
                try PaperLibrary.remove(title: segments[1], database: db)
                return papersState(db)
            }

        case ("POST", "papers", 2) where segments[1] == "meaning":
            attempt {
                let db = try library()
                try MeaningModel.download()
                DispatchQueue.global(qos: .utility).async { PaperLibrary.prepareMeanings(database: db) }
                return papersState(db)
            }

        case ("GET", "past-files", 1):
            attempt { ["files": pastFiles()] }

        case ("GET", "past-files", 4):
            attempt {
                let messages = (loadConversation(id: segments[1])?["messages"] as? [[String: Any]]) ?? []
                guard let m = Int(segments[2]), messages.indices.contains(m), let files = messages[m]["files"] as? [[String: Any]],
                      let f = Int(segments[3]), files.indices.contains(f) else { throw StudioError(message: "That file is no longer in the chat.") }
                return ["name": files[f]["name"] ?? "file", "text": files[f]["text"] ?? ""]
            }

        case ("GET", "chat-pdf", 2):
            attempt {
                guard let convo = loadConversation(id: segments[1]) else { throw StudioError(message: "Send a message first, then save the chat.") }
                let made = Self.chatPDF(convo)
                return ["pdf": made.data.base64EncodedString(), "missing": made.missing]
            }

        case ("POST", "flyer", 1):
            attempt {
                let picture = text("picture")
                let made = try ZigveePDF.flyer(title: text("title"), body: text("body"), footer: text("footer"), colorHex: text("color"), picture: picture.isEmpty ? nil : Data(base64Encoded: picture))
                return ["pdf": made.data.base64EncodedString(), "missing": made.missing]
            }

        default:
            return false
        }
        return true
    }

    private func papersState(_ db: ZigveeDatabase) -> [String: Any] {
        ["papers": PaperLibrary.list(database: db),
         "meaning": ["supported": MeaningModel.isSupported, "ready": MeaningModel.isReady, "downloading": MeaningModel.isDownloading,
                     "waiting": db.chunksWithoutVectors(sourceType: PaperLibrary.sourceType, limit: 1_000_000).count]]
    }

    /// Text files attached in saved chats, newest chat first, each name once.
    func pastFiles() -> [[String: Any]] {
        var out: [[String: Any]] = [], seen = Set<String>()
        for summary in listConversations() where out.count < 200 {
            guard let id = summary["id"] as? String, let messages = loadConversation(id: id)?["messages"] as? [[String: Any]] else { continue }
            for (m, message) in messages.enumerated().reversed() {
                for (f, file) in ((message["files"] as? [[String: Any]]) ?? []).enumerated() {
                    guard let name = file["name"] as? String, let text = file["text"] as? String, seen.insert("\(name)|\(text.utf8.count)").inserted else { continue }
                    out.append(["conversationId": id, "message": m, "file": f, "name": name, "characters": text.count, "chat": summary["title"] ?? ""])
                }
            }
        }
        return out
    }

    static func chatPDF(_ convo: [String: Any]) -> (data: Data, missing: Int) {
        let date = DateFormatter()
        date.dateStyle = .long
        date.timeStyle = .short
        let when = double(convo["updatedAt"] ?? 0).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        let turns = ((convo["messages"] as? [[String: Any]]) ?? []).compactMap { message -> ZigveePDF.Turn? in
            guard let role = message["role"] as? String, role == "user" || role == "assistant" else { return nil }
            var text = ((message["content"] as? String) ?? "").replacingOccurrences(of: "(?s)<think>.*?(</think>|$)", with: "", options: .regularExpression)
            for file in (message["files"] as? [[String: Any]]) ?? [] { text += "\n[Attached file: \((file["name"] as? String) ?? "file")]" }
            if let pictures = message["images"] as? [[String: Any]], !pictures.isEmpty { text += "\n[\(pictures.count) picture\(pictures.count == 1 ? "" : "s") attached]" }
            for source in (message["sources"] as? [[String: Any]]) ?? [] {
                let link = (source["link"] as? String) ?? ""
                text += "\n[\(source["number"] ?? "")] \((source["title"] as? String) ?? "")\(link.isEmpty ? "" : " - " + link)"
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return ZigveePDF.Turn(speaker: role == "user" ? "You" : "Zigvee", text: text)
        }
        let model = (convo["model"] as? String) ?? ""
        return ZigveePDF.chat(title: (convo["title"] as? String) ?? "Chat", subtitle: date.string(from: when) + (model.isEmpty ? "" : " · " + model), turns: turns)
    }
}
