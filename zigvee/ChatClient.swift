import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct ToolCallItem {
    var id: String
    var type: String
    var name: String
    var arguments: String
    var thoughtSignature: String? = nil

    func toJSON() -> [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "type": type,
            "function": [
                "name": name,
                "arguments": arguments
            ]
        ]
        if let sig = thoughtSignature, !sig.isEmpty {
            obj["thought_signature"] = sig
        }
        return obj
    }
}

struct StreamTurnResult {
    let content: String
    let toolCalls: [ToolCallItem]
    let timings: [String: Any]?
    let interrupted: Bool
}

final class ChatClient: ChatBackend {
    let baseURL: URL
    var temperature: Double
    var maxTokens: Int
    var showThinking: Bool
    var enableThinking: Bool
    var enableTools: Bool

    /// Model id sent to servers that host several models (e.g. Ollama needs it; llama-server ignores it).
    var modelName: String?

    private let session: URLSession

    init(
        baseURL: URL,
        temperature: Double = 0.7,
        maxTokens: Int = 2048,
        showThinking: Bool = true,
        enableThinking: Bool = true,
        enableTools: Bool = true,
        modelName: String? = nil,
        session: URLSession? = nil
    ) {
        self.baseURL = baseURL
        self.modelName = modelName
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.showThinking = showThinking
        self.enableThinking = enableThinking
        self.enableTools = enableTools

        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 300
            config.timeoutIntervalForResource = 3600
            self.session = URLSession(configuration: config)
        }
    }

    func streamOnce(
        messages: [[String: Any]],
        printPrefix: Bool
    ) async throws -> StreamTurnResult {
        var payload: [String: Any] = [
            "messages": messages,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "stream": true,
            "chat_template_kwargs": ["enable_thinking": enableThinking]
        ]
        if enableTools {
            payload["tools"] = LocalTools.activeSchema
            payload["tool_choice"] = "auto"
        }
        if let modelName, !modelName.isEmpty {
            payload["model"] = modelName
        }

        let endpoint = baseURL.appendingPathComponent("v1/chat/completions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])

        #if canImport(Darwin)
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var errData = Data()
            for try await b in bytes { errData.append(b) }
            let msg = String(data: errData, encoding: .utf8) ?? ""
            throw NSError(
                domain: "ChatClient",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode): \(msg)"]
            )
        }
        #else
        let (rawData, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let msg = String(data: rawData, encoding: .utf8) ?? ""
            throw NSError(
                domain: "ChatClient",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode): \(msg)"]
            )
        }
        let linuxLines = (String(data: rawData, encoding: .utf8) ?? "").components(separatedBy: .newlines)
        #endif

        var contentParts: [String] = []
        var toolCallsByIndex: [Int: ToolCallItem] = [:]
        var inThinking = false
        var sawAnyContent = false
        var timings: [String: Any]?
        var interrupted = false

        func processSSELine(_ rawLine: String) throws -> Bool {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("data:") else { return true }
            let dataStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if dataStr == "[DONE]" {
                return false
            }
            guard let jsonData = dataStr.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                return true
            }

            if let errObj = event["error"] {
                let errMessage: String
                if let dict = errObj as? [String: Any], let msg = dict["message"] as? String {
                    errMessage = msg
                } else {
                    errMessage = String(describing: errObj)
                }
                throw NSError(
                    domain: "ChatClient",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "llama-server error: \(errMessage)"]
                )
            }

            if let t = event["timings"] as? [String: Any] {
                timings = t
            }

            guard let choices = event["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let delta = first["delta"] as? [String: Any] else {
                return true
            }

            if let reasoning = delta["reasoning_content"] as? String, !reasoning.isEmpty {
                if showThinking {
                    if !inThinking {
                        if printPrefix {
                            TerminalIO.writeOut(ANSI.style(ANSI.dim, "thinking... "))
                        }
                        inThinking = true
                    }
                    TerminalIO.writeOut(ANSI.style(ANSI.dim, reasoning))
                }
            }

            if let text = delta["content"] as? String, !text.isEmpty {
                if inThinking {
                    TerminalIO.writeOut("\n\n")
                    inThinking = false
                }
                let textToPrint: String
                if !sawAnyContent {
                    if printPrefix {
                        TerminalIO.writeOut(ANSI.style("\(ANSI.bold);\(ANSI.green)", "AI> "))
                    }
                    textToPrint = contentParts.isEmpty ? text.replacingOccurrences(of: #"^\n+"#, with: "", options: .regularExpression) : text
                    sawAnyContent = true
                } else {
                    textToPrint = text
                }
                contentParts.append(text)
                TerminalIO.writeOut(textToPrint)
            }

            if let deltaTCs = delta["tool_calls"] as? [[String: Any]] {
                for tc in deltaTCs {
                    let idx = (tc["index"] as? Int) ?? 0
                    var entry = toolCallsByIndex[idx] ?? ToolCallItem(
                        id: "call_\(idx)",
                        type: "function",
                        name: "",
                        arguments: ""
                    )
                    if let id = tc["id"] as? String, !id.isEmpty {
                        entry.id = id
                    }
                    if let type = tc["type"] as? String, !type.isEmpty {
                        entry.type = type
                    }
                    if let fn = tc["function"] as? [String: Any] {
                        if let name = fn["name"] as? String {
                            entry.name += name
                        }
                        if let args = fn["arguments"] as? String {
                            entry.arguments += args
                        }
                    }
                    toolCallsByIndex[idx] = entry
                }
            }
            return true
        }

        do {
            #if canImport(Darwin)
            for try await rawLine in bytes.lines {
                if Task.isCancelled {
                    interrupted = true
                    break
                }
                if !(try processSSELine(rawLine)) {
                    break
                }
            }
            #else
            for rawLine in linuxLines {
                if Task.isCancelled {
                    interrupted = true
                    break
                }
                if !(try processSSELine(rawLine)) {
                    break
                }
            }
            #endif
        } catch is CancellationError {
            interrupted = true
            TerminalIO.writeOut(ANSI.style(ANSI.yellow, "\n[generation stopped]"))
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            interrupted = true
            TerminalIO.writeOut(ANSI.style(ANSI.yellow, "\n[generation stopped]"))
        }

        if sawAnyContent || inThinking || interrupted {
            TerminalIO.writeOut("\n")
        }

        let orderedCalls = toolCallsByIndex.keys.sorted().compactMap { toolCallsByIndex[$0] }
        return StreamTurnResult(
            content: contentParts.joined().trimmingCharacters(in: .whitespacesAndNewlines),
            toolCalls: orderedCalls,
            timings: timings,
            interrupted: interrupted
        )
    }
}
