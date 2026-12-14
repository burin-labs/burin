//
//  ConversationManager+RuleTools.swift
//  burin
//
//  Transcript actions for Harn rule-engine tool results.
//

import BurinCore

extension ConversationManager {
    func requestCodemodApplyFromTranscript(entry: ToolCallEntry, result: RuleCodemodResult) {
        guard let prompt = ruleCodemodApplyPrompt(entry: entry, result: result) else { return }
        chatMode = .agent
        sendMessage(prompt, displayText: "Apply codemod preview")
    }
}

func ruleCodemodApplyPrompt(entry: ToolCallEntry, result: RuleCodemodResult) -> String? {
    guard let arguments = result.applyArgumentsJSONString(from: entry.rawInput) else { return nil }
    return """
    Apply the reviewed codemod preview from transcript tool call \(entry.id) through the rule-engine gate.
    Call:
    run_codemod(\(arguments))
    Report the tool result if the gate blocks the apply.
    """
}
