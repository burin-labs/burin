import Foundation

/// The admitted user input. The canonical session owns its durable copy;
/// native rows carry this projection so retry and rewind use the same input.
/// This intake boundary decodes authored blocks before transcript rendering.
public struct UserTurnContent: Codable, Sendable, Equatable {
    public let blocks: [ACPValue]

    public init(prompt: String, attachments: [HarnValue] = []) {
        blocks = attachments.map { $0.toACPValue() } + [
            .object(["type": .string("text"), "text": .string(prompt)])
        ]
    }

    private init(blocks: [ACPValue]) { self.blocks = blocks }

    /// Replace the authored prompt while retaining resource and attachment
    /// blocks that give the message its identity and context.
    public func replacingPrompt(_ prompt: String) -> UserTurnContent {
        let retainedBlocks = blocks.filter { $0["type"]?.stringValue != "text" }
        return UserTurnContent(blocks: retainedBlocks + [
            .object(["type": .string("text"), "text": .string(prompt)])
        ])
    }

    /// Recover authored input from the journal's model-facing projection.
    /// Harn retains structured resource sources; Burin marks its generated
    /// reading briefs so those instructions are expanded once on each send.
    public init?(canonicalContent: ACPValue) {
        if let text = canonicalContent.stringValue {
            self.init(prompt: text)
            return
        }
        guard let projected = canonicalContent.arrayValue else { return nil }
        self.init(blocks: projected.compactMap { block in
            if block["_meta"]?["burinAttachmentBrief"]?.boolValue == true { return nil }
            return block["_harn"]?["source_content"] ?? block
        })
    }

    public var prompt: String {
        blocks.compactMap { block in
            block["type"]?.stringValue == "text" ? block["text"]?.stringValue : nil
        }.joined(separator: "\n")
    }

    public var promptContent: [HarnValue] { blocks.map(HarnValue.fromACPValue) }

    public var historyMessage: [String: Any] {
        ["role": "user", "content": blocks.compactMap(\.jsonObject)]
    }
}
