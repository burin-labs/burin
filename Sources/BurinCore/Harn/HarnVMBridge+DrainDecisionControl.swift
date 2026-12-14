//
//  HarnVMBridge+DrainDecisionControl.swift
//  BurinCore
//

import Foundation

public extension HarnVMBridge {
    /// Ask the active session to replace an unsettled drain decision at
    /// the next agent boundary.
    @discardableResult
    func sendDrainDecisionOverrideRequest(
        pipelineId: String,
        itemId: String,
        originalAction: String,
        requestedAction: String
    ) async throws -> String? {
        let directive = Self.drainDecisionOverrideDirective(
            pipelineId: pipelineId,
            itemId: itemId,
            originalAction: originalAction,
            requestedAction: requestedAction
        )
        guard !directive.isEmpty else { return nil }
        return try await deliverUserMessage(directive).insertedMessageId
    }

    /// Ask the active session to roll back a settled drain decision when
    /// the runtime still has enough state to do so.
    @discardableResult
    func sendDrainDecisionUndoRequest(
        pipelineId: String,
        itemId: String,
        originalAction: String
    ) async throws -> String? {
        let directive = Self.drainDecisionUndoDirective(
            pipelineId: pipelineId,
            itemId: itemId,
            originalAction: originalAction
        )
        guard !directive.isEmpty else { return nil }
        return try await deliverUserMessage(directive).insertedMessageId
    }

    static func drainDecisionOverrideDirective(
        pipelineId: String,
        itemId: String,
        originalAction: String,
        requestedAction: String
    ) -> String {
        let fields = drainDecisionFields(
            pipelineId: pipelineId,
            itemId: itemId,
            originalAction: originalAction,
            requestedAction: requestedAction
        )
        guard !fields.isEmpty else { return "" }
        return "Operator requested drain decision override. Dispatch `drain_override({\(fields)})`."
    }

    static func drainDecisionUndoDirective(
        pipelineId: String,
        itemId: String,
        originalAction: String
    ) -> String {
        let fields = drainDecisionFields(
            pipelineId: pipelineId,
            itemId: itemId,
            originalAction: originalAction,
            requestedAction: nil
        )
        guard !fields.isEmpty else { return "" }
        return "Operator requested drain decision undo. Dispatch `drain_undo({\(fields)})`."
    }
}

private func drainDecisionFields(
    pipelineId: String,
    itemId: String,
    originalAction: String,
    requestedAction: String?
) -> String {
    let pipelineId = pipelineId.trimmingCharacters(in: .whitespacesAndNewlines)
    let itemId = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
    let originalAction = originalAction.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !pipelineId.isEmpty, !itemId.isEmpty, !originalAction.isEmpty else {
        return ""
    }
    var fields = [
        "\"pipeline_id\": \(drainJSONStringLiteral(pipelineId))",
        "\"item_id\": \(drainJSONStringLiteral(itemId))",
        "\"original_action\": \(drainJSONStringLiteral(originalAction))"
    ]
    if let requestedAction = requestedAction?.trimmingCharacters(in: .whitespacesAndNewlines),
       !requestedAction.isEmpty {
        fields.append("\"requested_action\": \(drainJSONStringLiteral(requestedAction))")
    }
    return fields.joined(separator: ", ")
}

private func drainJSONStringLiteral(_ value: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(ACPValue.string(value)),
          let literal = String(data: data, encoding: .utf8) else {
        return "\"\""
    }
    return literal
}
