import XCTest

final class QwenChatFormatterTests: XCTestCase {
    func testFormatPromptWithThinkingEnabledAndDisabled() {
        let msgs: [[String: Any]] = [
            ["role": "system", "content": "Be concise."],
            ["role": "user", "content": "Hi"]
        ]

        let withThink = QwenChatFormatter.formatPrompt(messages: msgs, tools: nil, enableThinking: true)
        XCTAssertTrue(withThink.contains("<|im_start|>system\nBe concise.<|im_end|>\n"))
        XCTAssertTrue(withThink.contains("<|im_start|>user\nHi<|im_end|>\n"))
        XCTAssertTrue(withThink.hasSuffix("<|im_start|>assistant\n<think>\n"))

        let noThink = QwenChatFormatter.formatPrompt(messages: msgs, tools: nil, enableThinking: false)
        XCTAssertTrue(noThink.hasSuffix("<|im_start|>assistant\n<think>\n\n</think>\n\n"))
    }

    func testFormatPromptIncludesToolsAndToolResponses() {
        let msgs: [[String: Any]] = [
            ["role": "system", "content": "Helper."],
            ["role": "user", "content": "List /tmp"],
            [
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [
                    ["id": "call_0", "type": "function", "function": ["name": "list_dir", "arguments": "{\"path\":\"/tmp\"}"]]
                ]
            ],
            ["role": "tool", "tool_call_id": "call_0", "content": "{\"entries\":[]}"]
        ]

        let prompt = QwenChatFormatter.formatPrompt(
            messages: msgs,
            tools: LocalTools.schema,
            enableThinking: false
        )
        XCTAssertTrue(prompt.contains("<tools>"))
        XCTAssertTrue(prompt.contains("<function=list_dir>"))
        XCTAssertTrue(prompt.contains("<parameter=path>\n/tmp\n</parameter>"))
        XCTAssertTrue(prompt.contains("<tool_response>\n{\"entries\":[]}\n</tool_response>"))
    }

    func testExtractsQwen35XMLToolCall() throws {
        let raw = """
        Let me check that directory.
        <tool_call>
        <function=read_file>
        <parameter=path>
        ~/Code/zigvee/README.md
        </parameter>
        <parameter=start_line>
        1
        </parameter>
        </function>
        </tool_call>
        """

        let (visible, calls) = QwenChatFormatter.extractToolCalls(from: raw)
        XCTAssertEqual(visible, "Let me check that directory.")
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].name, "read_file")

        let data = try XCTUnwrap(calls[0].arguments.data(using: .utf8))
        let args = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(args["path"] as? String, "~/Code/zigvee/README.md")
        XCTAssertEqual(args["start_line"] as? Int, 1)
    }

    func testExtractsJSONFallbackToolCall() throws {
        let raw = """
        <tool_call>
        {"name": "run_command", "arguments": {"command": "echo hi"}}
        </tool_call>
        """
        let (visible, calls) = QwenChatFormatter.extractToolCalls(from: raw)
        XCTAssertEqual(visible, "")
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].name, "run_command")
        XCTAssertTrue(calls[0].arguments.contains("echo hi"))
    }

    func testStreamTagSplitterHandlesSplitTagsAndHidesToolCalls() {
        let splitter = StreamTagSplitter(startsInThinking: true)
        var streamedThink = ""
        var streamedContent = ""

        let chunks = ["Step 1.", " Step 2.</th", "ink>\n\nHello ", "there!<tool_", "call>\n<function=list_dir></function>\n</tool_call>"]
        for ch in chunks {
            splitter.push(ch, onThinking: { streamedThink += $0 }, onContent: { streamedContent += $0 })
        }
        splitter.finish(onThinking: { streamedThink += $0 }, onContent: { streamedContent += $0 })

        XCTAssertEqual(streamedThink, "Step 1. Step 2.")
        XCTAssertEqual(streamedContent, "Hello there!")
        XCTAssertTrue(splitter.fullResponse.contains("<tool_call>"))
    }

    func testChatTemplateFamilyAutoDetection() {
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "gemma3n", template: nil), .gemma)
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "llama", template: "<start_of_turn>user"), .gemma)
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "phi3", template: "<|system|>hi<|end|>"), .phi4)
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "llama", template: "<|start_header_id|>user<|end_header_id|>"), .llama3)
        XCTAssertEqual(ChatTemplateFamily.detect(architecture: "qwen35", template: "<|im_start|>user"), .qwenChatML)
    }

    func testFormatsGemmaPhi4AndLlama3Prompts() {
        let msgs: [[String: Any]] = [
            ["role": "system", "content": "Be brief."],
            ["role": "user", "content": "Hello"]
        ]

        let gemma = QwenChatFormatter.formatPrompt(messages: msgs, tools: nil, enableThinking: true, family: .gemma)
        XCTAssertTrue(gemma.contains("<start_of_turn>user\nBe brief.\n\nHello<end_of_turn>\n"))
        XCTAssertTrue(gemma.hasSuffix("<start_of_turn>model\n"))
        XCTAssertFalse(gemma.contains("<think>"))

        let phi4 = QwenChatFormatter.formatPrompt(messages: msgs, tools: nil, enableThinking: true, family: .phi4)
        XCTAssertTrue(phi4.contains("<|system|>\nBe brief.<|end|>\n"))
        XCTAssertTrue(phi4.contains("<|user|>\nHello<|end|>\n"))
        XCTAssertTrue(phi4.hasSuffix("<|assistant|>\n"))

        let llama3 = QwenChatFormatter.formatPrompt(messages: msgs, tools: nil, enableThinking: false, family: .llama3)
        XCTAssertTrue(llama3.contains("<|start_header_id|>system<|end_header_id|>\n\nBe brief.<|eot_id|>"))
        XCTAssertTrue(llama3.hasSuffix("<|start_header_id|>assistant<|end_header_id|>\n\n"))
    }
}
