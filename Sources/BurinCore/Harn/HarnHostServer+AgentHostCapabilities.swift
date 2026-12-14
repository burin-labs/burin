//
//  HarnHostServer+AgentHostCapabilities.swift
//  BurinCore
//

import Foundation

extension HarnHostServer {

    /// Vend the host server's LibrarianRegistry, populating it on first access
    /// with the BurinCore lanes unless the caller injected a richer registry.
    /// Query-style handlers use this facade; mutation and telemetry handlers
    /// stay on concrete stores.
    func librarianRegistry() async -> LibrarianRegistry {
        if let existing = lazyLibrarianRegistry {
            return existing
        }
        if let factory = librarianRegistryFactory {
            let registry = await factory()
            lazyLibrarianRegistry = registry
            librarianRegistryFactory = nil
            return registry
        }
        let registry = await LibrarianRegistryBuilder.makeCoreRegistry()
        lazyLibrarianRegistry = registry
        return registry
    }

    func agentHostHandlers() -> [String: HostInvokeHandler] {
        [
            "request_planner_question": { params in
                let question = params.objectValue?["question"]?.stringValue ?? ""
                let taskID = params.objectValue?["task_id"]?.stringValue ?? ""
                let type = taskID.isEmpty ? "planner" : "planner:\(taskID)"
                guard let answer = await self.delegate.agentDidAskQuestion(AgentQuestionRequest(question: question, type: type)) else {
                    return .object([:])
                }
                return .object([
                    "answer": .string(answer),
                    "answered_at": .string(ISO8601DateFormatter().string(from: Date()))
                ])
            },
            "emit_plan": { params in await self.handleAgentEmitPlan(params: params) }
        ]
    }

    // MARK: - Plan emission

    /// Receive a structured plan from the unified-loop plan-mode `emit_plan`
    /// tool, hand it to the delegate (IDE conversation manager / host prompt /
    /// TUI conversation store) for the plan-approval UI, and return an
    /// acknowledgement string the model echoes back as the tool result.
    /// The agent loop terminates after this call because plan mode wires
    /// `stop_after_successful_tools: ["emit_plan"]` in
    /// `lib/runtime/agent-loop.harn`.
    private func handleAgentEmitPlan(params: ACPValue) async -> ACPValue {
        let (plan, rawText) = decodeEmitPlanArgument(params)
        let accepted = await delegate.agentDidEmitPlan(plan: plan, rawText: rawText)
        if accepted {
            return .object([
                "accepted": .bool(true),
                "message": .string("Plan recorded. The host will surface it for approval. End the turn now.")
            ])
        }
        return .object([
            "accepted": .bool(false),
            "message": .string("Host did not accept the plan. End the turn; the user will follow up.")
        ])
    }

    /// Decode the payload from an `emit_plan` invocation. The model may pass
    /// the plan under `plan`, pass a JSON-encoded string, or use the
    /// single-step `{id,status}` shorthand for active day-plan status updates.
    /// All object shapes flatten to a `[String: Any]` dict and a canonical JSON
    /// string the host can replay through any plan parser.
    private func decodeEmitPlanArgument(_ params: ACPValue) -> ([String: Any], String) {
        let paramsObject = params.objectValue ?? [:]
        let planValue = paramsObject["plan"] ?? params
        if let dict = planValue.objectValue {
            let materialized = acpObjectToDict(dict)
            let raw = Self.encodePlanJSON(materialized)
            return (materialized, raw)
        }
        if let stringPayload = planValue.stringValue {
            let trimmed = stringPayload.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return ([:], "")
            }
            if let data = trimmed.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return (parsed, trimmed)
            }
            return ([:], trimmed)
        }
        return ([:], "")
    }

    private static func encodePlanJSON(_ dict: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

}
