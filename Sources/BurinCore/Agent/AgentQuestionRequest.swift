import BurinHostCoreBindings
import Foundation

/// Product projection of interaction.ask. Permission approvals use
/// ApprovalQueue and never enter this question contract.
public struct AgentQuestionRequest: Codable, Sendable, Equatable {
    public let question: String
    public let type: String
    public let options: [String]
    public let multiple: Bool
    /// The options that mean yes. A question that names them takes one of its
    /// options as an answer and nothing else.
    public let yesOptions: [String]

    public init(question: String, type: String = "text", options: [String] = [], multiple: Bool = false, yesOptions: [String] = []) {
        self.question = question; self.type = type; self.options = options; self.multiple = multiple
        self.yesOptions = yesOptions
    }

    public init(arguments: [String: ACPValue]) {
        self.init(question: arguments["question"]?.stringValue ?? "",
                  type: arguments["type"]?.stringValue ?? "text",
                  options: arguments["options"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                  multiple: arguments["multiple"]?.boolValue ?? false,
                  yesOptions: arguments["yes_options"]?.arrayValue?.compactMap(\.stringValue) ?? [])
    }

    public func accepts(_ answer: String) -> Bool { yesOptions.isEmpty || options.contains(answer) }
}

extension AgentDelegate {
    /// The text the model reads: the person's answer, or that they gave none
    /// because they skipped the question or stopped the turn.
    func answer(to question: AgentQuestionRequest) async -> String {
        await agentDidAskQuestion(question) ?? questionNoAnswer()
    }
}
