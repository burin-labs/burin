//
//  RunModelCallSummary.swift
//  BurinApp
//

import BurinCore
import Foundation

/// What the call list shows for a model call; decoded when the run opens.
struct RunModelCallSummary: Identifiable, Sendable, Equatable {
    var id: UInt64 { seq }
    let seq: UInt64
    /// 1-based model call number.
    let index: Int
    /// Fingerprint of the exact request; a replayed call must match it.
    let requestID: String
    let response: RunStored<[String: HarnValue]>
    let attribution: RunCallAttribution?
    /// Harn's call role (`agent.main` for the agent's turn); nil when the request didn't record one.
    var role: String?

    /// A call Burin makes around the agent's turn, such as the task classifier,
    /// is not the agent's own call. A request with no role is the agent's.
    var isAgentTurn: Bool { role == nil || role == Self.agentRole }

    static let agentRole = "agent.main"

    var model: String? { response.value?["model"].flatMap(RunText.text) }
    var provider: String? { response.value?["provider"].flatMap(RunText.text) }
    var responseText: String? { response.value?["text"].flatMap(RunText.text) }
    var responseToolCalls: [HarnValue] { response.value?["tool_calls"]?.asList ?? [] }
    var inputTokens: Int? { response.value?["input_tokens"]?.asInt }
    var outputTokens: Int? { response.value?["output_tokens"]?.asInt }
    var stopReason: String? { response.value?["stop_reason"].flatMap(RunText.text) }
}

/// Only the call role of a recorded request (`mock_scope`, which Harn keeps equal to `call_role`).
struct RunRequestRole: Decodable {
    let role: String?
    private enum CodingKeys: String, CodingKey { case role = "mock_scope" }
}
