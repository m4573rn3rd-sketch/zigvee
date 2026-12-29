import Foundation

/// Supported chat prompt templates auto-detected from GGUF model metadata.
enum ChatTemplateFamily: String, Equatable {
    case qwenChatML
    case gemma
    case phi4
    case llama3

    static func detect(architecture: String?, template: String?) -> ChatTemplateFamily {
        let arch = (architecture ?? "").lowercased()
        let tmpl = (template ?? "").lowercased()

        if tmpl.contains("<start_of_turn>") || arch.contains("gemma") {
            return .gemma
        }
        if tmpl.contains("<|system|>") && tmpl.contains("<|end|>") {
            return .phi4
        }
        if tmpl.contains("<|start_header_id|>") {
            return .llama3
        }
        if tmpl.contains("<|im_start|>") || arch.contains("qwen") {
            return .qwenChatML
        }
        if arch.contains("phi") {
            return .phi4
        }
        return .qwenChatML
    }

    var usesQwenThinkingPrefill: Bool {
        self == .qwenChatML
    }
}

/// Formats ChatML / Qwen3.5, Google Gemma, Microsoft Phi-4, and Llama 3 prompts, and parses `<think>` / `<tool_call>` blocks.
enum QwenChatFormatter {
    static let toolInstructions = """
    If you choose to call a function ONLY reply in the following format with NO suffix:

    <tool_call>
    <function=example_function_name>
    <parameter=example_parameter_1>
    value_1
    </parameter>
    <parameter=example_parameter_2>
    This is the value for the second parameter
    that can span
    multiple lines
    </parameter>
    </function>
    </tool_call>

    <IMPORTANT>
    Reminder:
    - Function calls MUST follow the specified format: an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags
    - Required parameters MUST be specified
    - You may provide optional reasoning for your function call in natural language BEFORE the function call, but NOT after
    - If there is no function call available, answer the question like normal with your current knowledge and do not tell the user about function calls
    </IMPORTANT>
    """

    static func formatPrompt(
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        enableThinking: Bool,
        family: ChatTemplateFamily = .qwenChatML
    ) -> String {
        switch family {
        case .qwenChatML:
            return formatQwenChatML(messages: messages, tools: tools, enableThinking: enableThinking)
        case .gemma:
            return formatGemma(messages: messages, tools: tools)
        case .phi4:
            return formatPhi4(messages: messages, tools: tools)
        case .llama3:
            return formatLlama3(messages: messages, tools: tools)
        }
    }

    private static func buildSystemWithTools(baseSystem: String, tools: [[String: Any]]?) -> String {
        guard let tools, !tools.isEmpty else { return baseSystem }
        var out = baseSystem.isEmpty ? "" : "\(baseSystem)\n\n"
        out += "# Optional Tools\n\nOnly call a function if the user's request clearly needs one. Otherwise reply normally in plain text.\n\n<tools>"
        for tool in tools {
            if let data = try? JSONSerialization.data(withJSONObject: tool, options: [.sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                out += "\n\(json)"
            }
        }
        out += "\n</tools>\n\n"
        out += toolInstructions
        return out
    }

    private static func formatToolCallBlock(content: String, toolCalls: [[String: Any]]) -> String {
        var out = content
        for (tcIdx, tc) in toolCalls.enumerated() {
            let fn = (tc["function"] as? [String: Any]) ?? tc
            let name = (fn["name"] as? String) ?? ""
            let rawArgs = (fn["arguments"] as? String) ?? "{}"
            let argsDict: [String: Any]
            if let data = rawArgs.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                argsDict = parsed
            } else {
                argsDict = [:]
            }

            if tcIdx == 0 {
                out += content.isEmpty ? "<tool_call>\n" : "\n\n<tool_call>\n"
            } else {
                out += "\n<tool_call>\n"
            }
            out += "<function=\(name)>\n"
            for key in argsDict.keys.sorted() {
                let value = argsDict[key]
                let valStr: String
                if let s = value as? String {
                    valStr = s
                } else if let v = value,
                          JSONSerialization.isValidJSONObject(v),
                          let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]),
                          let j = String(data: d, encoding: .utf8) {
                    valStr = j
                } else if let v = value {
                    valStr = String(describing: v)
                } else {
                    valStr = ""
                }
                out += "<parameter=\(key)>\n\(valStr)\n</parameter>\n"
            }
            out += "</function>\n</tool_call>"
        }
        return out
    }

    /// Official Google Gemma (Gemma 2 / 3 / 3n / 4) `<start_of_turn>` prompt format.
    private static func formatGemma(messages: [[String: Any]], tools: [[String: Any]]?) -> String {
        let firstIsSystem = (messages.first?["role"] as? String) == "system"
        let baseSys = firstIsSystem
            ? ((messages.first?["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        var pendingSystem = buildSystemWithTools(baseSystem: baseSys, tools: tools)

        var out = ""
        var idx = firstIsSystem ? 1 : 0
        while idx < messages.count {
            let msg = messages[idx]
            let role = (msg["role"] as? String) ?? ""
            let content = ((msg["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if role == "user" {
                let body = pendingSystem.isEmpty ? content : "\(pendingSystem)\n\n\(content)"
                pendingSystem = ""
                out += "<start_of_turn>user\n\(body)<end_of_turn>\n"
                idx += 1
            } else if role == "assistant" {
                let body: String
                if let toolCalls = msg["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                    body = formatToolCallBlock(content: content, toolCalls: toolCalls)
                } else {
                    body = content
                }
                out += "<start_of_turn>model\n\(body)<end_of_turn>\n"
                idx += 1
            } else if role == "tool" {
                var toolBody = ""
                while idx < messages.count, (messages[idx]["role"] as? String) == "tool" {
                    let tc = ((messages[idx]["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    toolBody += "<tool_response>\n\(tc)\n</tool_response>\n"
                    idx += 1
                }
                out += "<start_of_turn>user\n\(toolBody.trimmingCharacters(in: .whitespacesAndNewlines))<end_of_turn>\n"
            } else {
                idx += 1
            }
        }
        if !pendingSystem.isEmpty {
            out += "<start_of_turn>user\n\(pendingSystem)<end_of_turn>\n"
        }
        out += "<start_of_turn>model\n"
        return out
    }

    /// Official Microsoft Phi-4-mini Instruct `<|system|>` / `<|user|>` / `<|assistant|>` / `<|end|>` format.
    private static func formatPhi4(messages: [[String: Any]], tools: [[String: Any]]?) -> String {
        let firstIsSystem = (messages.first?["role"] as? String) == "system"
        let baseSys = firstIsSystem
            ? ((messages.first?["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let fullSys = buildSystemWithTools(baseSystem: baseSys, tools: tools)

        var out = ""
        if !fullSys.isEmpty {
            out += "<|system|>\n\(fullSys)<|end|>\n"
        }

        var idx = firstIsSystem ? 1 : 0
        while idx < messages.count {
            let msg = messages[idx]
            let role = (msg["role"] as? String) ?? ""
            let content = ((msg["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if role == "user" {
                out += "<|user|>\n\(content)<|end|>\n"
                idx += 1
            } else if role == "assistant" {
                let body: String
                if let toolCalls = msg["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                    body = formatToolCallBlock(content: content, toolCalls: toolCalls)
                } else {
                    body = content
                }
                out += "<|assistant|>\n\(body)<|end|>\n"
                idx += 1
            } else if role == "tool" {
                var toolBody = ""
                while idx < messages.count, (messages[idx]["role"] as? String) == "tool" {
                    let tc = ((messages[idx]["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    toolBody += "<tool_response>\n\(tc)\n</tool_response>\n"
                    idx += 1
                }
                out += "<|user|>\n\(toolBody.trimmingCharacters(in: .whitespacesAndNewlines))<|end|>\n"
            } else {
                idx += 1
            }
        }
        out += "<|assistant|>\n"
        return out
    }

    /// Official Llama 3 / 3.2 `<|start_header_id|>` format.
    private static func formatLlama3(messages: [[String: Any]], tools: [[String: Any]]?) -> String {
        let firstIsSystem = (messages.first?["role"] as? String) == "system"
        let baseSys = firstIsSystem
            ? ((messages.first?["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let fullSys = buildSystemWithTools(baseSystem: baseSys, tools: tools)

        var out = ""
        if !fullSys.isEmpty {
            out += "<|start_header_id|>system<|end_header_id|>\n\n\(fullSys)<|eot_id|>"
        }

        var idx = firstIsSystem ? 1 : 0
        while idx < messages.count {
            let msg = messages[idx]
            let role = (msg["role"] as? String) ?? ""
            let content = ((msg["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if role == "user" {
                out += "<|start_header_id|>user<|end_header_id|>\n\n\(content)<|eot_id|>"
                idx += 1
            } else if role == "assistant" {
                let body: String
                if let toolCalls = msg["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                    body = formatToolCallBlock(content: content, toolCalls: toolCalls)
                } else {
                    body = content
                }
                out += "<|start_header_id|>assistant<|end_header_id|>\n\n\(body)<|eot_id|>"
                idx += 1
            } else if role == "tool" {
                var toolBody = ""
                while idx < messages.count, (messages[idx]["role"] as? String) == "tool" {
                    let tc = ((messages[idx]["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    toolBody += "<tool_response>\n\(tc)\n</tool_response>\n"
                    idx += 1
                }
                out += "<|start_header_id|>user<|end_header_id|>\n\n\(toolBody.trimmingCharacters(in: .whitespacesAndNewlines))<|eot_id|>"
            } else {
                idx += 1
            }
        }
        out += "<|start_header_id|>assistant<|end_header_id|>\n\n"
        return out
    }

    private static func formatQwenChatML(
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        enableThinking: Bool
    ) -> String {
        var out = ""

        // 1. System header (+ tools schema when provided)
        let firstIsSystem = (messages.first?["role"] as? String) == "system"
        let systemContent = firstIsSystem
            ? ((messages.first?["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : ""

        if let tools, !tools.isEmpty {
            out += "<|im_start|>system\n"
            out += "# Tools\n\nYou have access to the following functions:\n\n<tools>"
            for tool in tools {
                if let data = try? JSONSerialization.data(withJSONObject: tool, options: [.sortedKeys]),
                   let json = String(data: data, encoding: .utf8) {
                    out += "\n\(json)"
                }
            }
            out += "\n</tools>\n\n"
            out += toolInstructions
            if !systemContent.isEmpty {
                out += "\n\n\(systemContent)"
            }
            out += "<|im_end|>\n"
        } else if firstIsSystem {
            out += "<|im_start|>system\n\(systemContent)<|im_end|>\n"
        }

        // 2. Conversation turns
        var idx = firstIsSystem ? 1 : 0
        while idx < messages.count {
            let msg = messages[idx]
            let role = (msg["role"] as? String) ?? ""
            let content = ((msg["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if role == "user" {
                out += "<|im_start|>user\n\(content)<|im_end|>\n"
                idx += 1
            } else if role == "assistant" {
                out += "<|im_start|>assistant\n\(content)"
                if let toolCalls = msg["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                    for (tcIdx, tc) in toolCalls.enumerated() {
                        let fn = (tc["function"] as? [String: Any]) ?? tc
                        let name = (fn["name"] as? String) ?? ""
                        let rawArgs = (fn["arguments"] as? String) ?? "{}"
                        let argsDict: [String: Any]
                        if let data = rawArgs.data(using: .utf8),
                           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            argsDict = parsed
                        } else {
                            argsDict = [:]
                        }

                        if tcIdx == 0 {
                            out += content.isEmpty ? "<tool_call>\n" : "\n\n<tool_call>\n"
                        } else {
                            out += "\n<tool_call>\n"
                        }
                        out += "<function=\(name)>\n"
                        for key in argsDict.keys.sorted() {
                            let value = argsDict[key]
                            let valStr: String
                            if let s = value as? String {
                                valStr = s
                            } else if let v = value,
                                      JSONSerialization.isValidJSONObject(v),
                                      let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]),
                                      let j = String(data: d, encoding: .utf8) {
                                valStr = j
                            } else if let v = value {
                                valStr = String(describing: v)
                            } else {
                                valStr = ""
                            }
                            out += "<parameter=\(key)>\n\(valStr)\n</parameter>\n"
                        }
                        out += "</function>\n</tool_call>"
                    }
                }
                out += "<|im_end|>\n"
                idx += 1
            } else if role == "tool" {
                out += "<|im_start|>user"
                while idx < messages.count, (messages[idx]["role"] as? String) == "tool" {
                    let toolContent = ((messages[idx]["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    out += "\n<tool_response>\n\(toolContent)\n</tool_response>"
                    idx += 1
                }
                out += "<|im_end|>\n"
            } else {
                idx += 1
            }
        }

        // 3. Generation prompt
        out += "<|im_start|>assistant\n"
        if enableThinking {
            out += "<think>\n"
        } else {
            out += "<think>\n\n</think>\n\n"
        }
        return out
    }

    /// Parses `<tool_call>` blocks from model output.
    /// Supports both Qwen3.5 XML (`<function=name><parameter=k>v</parameter></function>`)
    /// and Qwen2.5/Qwen3 JSON (`{"name": "...", "arguments": {...}}`) formats.
    static func extractToolCalls(from rawText: String) -> (visibleText: String, toolCalls: [ToolCallItem]) {
        guard let blockRegex = try? NSRegularExpression(
            pattern: #"<tool_call>\s*([\s\S]*?)\s*</tool_call>"#,
            options: []
        ) else {
            return (rawText.trimmingCharacters(in: .whitespacesAndNewlines), [])
        }

        let nsText = rawText as NSString
        let matches = blockRegex.matches(in: rawText, range: NSRange(location: 0, length: nsText.length))

        var toolCalls: [ToolCallItem] = []
        for (i, match) in matches.enumerated() {
            let inner = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let item = parseSingleToolCall(inner: inner, index: i) {
                toolCalls.append(item)
            }
        }

        var stripped = blockRegex.stringByReplacingMatches(
            in: rawText,
            range: NSRange(location: 0, length: nsText.length),
            withTemplate: ""
        )

        // Strip any truncated/unclosed <tool_call> block (e.g. when hitting max_tokens mid-tool-call)
        var hadTruncatedToolCall = false
        if let unclosedRange = stripped.range(of: "<tool_call>", options: .caseInsensitive) {
            stripped = String(stripped[..<unclosedRange.lowerBound])
            hadTruncatedToolCall = true
        }
        stripped = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        if hadTruncatedToolCall && toolCalls.isEmpty && stripped.isEmpty {
            stripped = "*(Response reached the max token limit while preparing a tool call. Increase Max Tokens in Model Controls or ask me to continue.)*"
        }

        return (stripped, toolCalls)
    }

    private static func parseSingleToolCall(inner: String, index: Int) -> ToolCallItem? {
        // Format 1: Qwen3.5 XML <function=name> ... <parameter=k>v</parameter> ... </function>
        if let fnRegex = try? NSRegularExpression(
            pattern: #"<function=([^>\s]+)>\s*([\s\S]*?)\s*</function>"#,
            options: []
        ) {
            let nsInner = inner as NSString
            if let fnMatch = fnRegex.firstMatch(in: inner, range: NSRange(location: 0, length: nsInner.length)) {
                let fnName = nsInner.substring(with: fnMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let body = nsInner.substring(with: fnMatch.range(at: 2))

                var args: [String: Any] = [:]
                if let paramRegex = try? NSRegularExpression(
                    pattern: #"<parameter=([^>\s]+)>\n?([\s\S]*?)\n?</parameter>"#,
                    options: []
                ) {
                    let nsBody = body as NSString
                    let pMatches = paramRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
                    for pm in pMatches {
                        let key = nsBody.substring(with: pm.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                        let rawVal = nsBody.substring(with: pm.range(at: 2))
                        args[key] = parseParameterValue(rawVal)
                    }
                }

                let argsJSON = LocalTools.jsonString(args)
                return ToolCallItem(id: "call_\(index)", type: "function", name: fnName, arguments: argsJSON)
            }
        }

        // Format 2: JSON {"name": "...", "arguments": {...}}
        if let data = inner.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let name = obj["name"] as? String {
            let argsString: String
            if let argsDict = obj["arguments"] as? [String: Any] {
                argsString = LocalTools.jsonString(argsDict)
            } else if let s = obj["arguments"] as? String {
                argsString = s
            } else {
                argsString = "{}"
            }
            return ToolCallItem(id: "call_\(index)", type: "function", name: name, arguments: argsString)
        }

        return nil
    }

    private static func parseParameterValue(_ raw: String) -> Any {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "true" { return true }
        if trimmed == "false" { return false }
        if let intVal = Int(trimmed), String(intVal) == trimmed { return intVal }
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
           let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            return parsed
        }
        return raw
    }
}

/// Incrementally splits a raw token stream into thinking vs. visible content, hiding `<tool_call>` blocks.
final class StreamTagSplitter {
    private var inThinking: Bool
    private var inToolCall = false
    private var buffer = ""
    private(set) var fullThinking = ""
    private(set) var fullResponse = ""

    private static let endThinkTag = "</think>"
    private static let startToolTag = "<tool_call>"

    init(startsInThinking: Bool) {
        self.inThinking = startsInThinking
    }

    func push(
        _ chunk: String,
        onThinking: (String) -> Void,
        onContent: (String) -> Void
    ) {
        buffer += chunk

        while !buffer.isEmpty {
            if inThinking {
                if let range = buffer.range(of: Self.endThinkTag) {
                    let thinkPart = String(buffer[..<range.lowerBound])
                    if !thinkPart.isEmpty {
                        fullThinking += thinkPart
                        onThinking(thinkPart)
                    }
                    buffer = String(buffer[range.upperBound...])
                    inThinking = false
                    // Strip leading blank lines immediately after </think>
                    while buffer.hasPrefix("\n") {
                        buffer.removeFirst()
                    }
                    continue
                }
                let keep = partialSuffixLength(buffer, tag: Self.endThinkTag)
                let emitCount = buffer.count - keep
                if emitCount > 0 {
                    let emit = String(buffer.prefix(emitCount))
                    fullThinking += emit
                    onThinking(emit)
                    buffer.removeFirst(emitCount)
                }
                break
            }

            if inToolCall {
                fullResponse += buffer
                buffer = ""
                break
            }

            if let range = buffer.range(of: Self.startToolTag) {
                let before = String(buffer[..<range.lowerBound])
                if !before.isEmpty {
                    fullResponse += before
                    onContent(before)
                }
                fullResponse += String(buffer[range.lowerBound...])
                buffer = ""
                inToolCall = true
                break
            }

            let keep = partialSuffixLength(buffer, tag: Self.startToolTag)
            let emitCount = buffer.count - keep
            if emitCount > 0 {
                let emit = String(buffer.prefix(emitCount))
                fullResponse += emit
                onContent(emit)
                buffer.removeFirst(emitCount)
            }
            break
        }
    }

    func finish(
        onThinking: (String) -> Void,
        onContent: (String) -> Void
    ) {
        guard !buffer.isEmpty else { return }
        if inThinking {
            fullThinking += buffer
            onThinking(buffer)
        } else if inToolCall {
            fullResponse += buffer
        } else {
            fullResponse += buffer
            onContent(buffer)
        }
        buffer = ""
    }

    private func partialSuffixLength(_ text: String, tag: String) -> Int {
        let maxLen = min(text.count, tag.count - 1)
        guard maxLen > 0 else { return 0 }
        for len in stride(from: maxLen, through: 1, by: -1) {
            if text.hasSuffix(String(tag.prefix(len))) {
                return len
            }
        }
        return 0
    }
}

extension QwenChatFormatter {
    static func sanitizeInput(_ input: String) -> String {
        // Remove any non-alphanumeric characters except spaces and punctuation
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " .,!?'\""))
        return input.components(separatedBy: allowedCharacters.inverted).joined()
    }
}

extension QwenChatFormatter {
    static func summarize(_ messages: [[String: Any]]) -> String {
        var summary = "Summary:\n"
        for message in messages {
            if let role = message["role"] as? String, let content = message["content"] as? String {
                summary += "Role: \(role)\nContent: \(content)\n"
            }
        }
        return summary
    }
}

extension QwenChatFormatter {
    /// Formats a chat message with a timestamp.
    /// - Parameters:
    ///   - message: The chat message to format.
    ///   - timestamp: The timestamp of the message.
    /// - Returns: A formatted string with the message and timestamp.
    static func formatMessageWithTimestamp(_ message: String, timestamp: Date) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let formattedTimestamp = dateFormatter.string(from: timestamp)
        return "[\(formattedTimestamp)] \(message)"
    }
}
