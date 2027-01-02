//
//  HarnHostServer+Permissions.swift
//  BurinCore
//
//  `session/request_permission` handling. Lives in an extension so the
//  main `HarnHostServer` type body stays under SwiftLint's 500-line
//  ceiling.
//

import Foundation

extension HarnHostServer {
    /// Canonical ACP v0.12.2 `session/request_permission` (#2639).
    /// Request: `{ sessionId, toolCall: { toolCallId, title, kind, rawInput,
    /// _meta.harn: { toolName, approvalRequest, policyDecision } },
    /// options: [{ optionId, name, kind }] }`.
    /// Response echoes an offered option ID. Grants may select only
    /// `allow_once`; denials select `reject` when offered and otherwise cancel.
    func handleSessionRequestPermission(params: ACPValue?) async -> ACPValue {
        let request = PermissionApprovalRequest(params: params)
        let options = ACPPermissionOptions(params: params)
        let toolName = request.toolName
        let toolCallId = request.toolCallId
        guard !toolName.isEmpty else {
            return permissionRejected(reason: "approval request missing toolName", options: options)
        }
        let args = request.rawArguments
        if let denyReason = denyReasonForToolUse(name: toolName, args: args, annotations: request.toolAnnotations) {
            writeToStandardError("[session/request_permission] deny tool=\(toolName) reason=\(denyReason)\n")
            // Issue #445: surface deterministic deny decisions as a
            // first-class supervision event so the user understands why
            // their command never ran. Without this the agent sees the
            // refusal as a generic tool failure.
            appendSupervisionEvent(
                kind: .denied,
                toolName: toolName,
                toolCallId: toolCallId,
                reason: denyReason,
                labels: request.riskLabels + ["host_policy"]
            )
            return permissionRejected(reason: denyReason, options: options)
        }
        // Held only on folder trust: a question about the folder, which no
        // remembered per-call answer may stand in for.
        if request.isWorkspaceTrustAsk {
            return await answerWorkspaceTrustAsk(request, options: options)
        }
        let policyStore = PermissionPolicyStore(projectRoot: environment.projectRoot)
        if let remembered = policyStore.rememberedDecision(for: request) {
            if remembered.approved, options.allowOnceOptionId == nil {
                return permissionMissingAllowOnce(request: request, options: options)
            }
            appendSupervisionEvent(
                kind: remembered.approved ? .granted : .denied,
                toolName: toolName,
                toolCallId: toolCallId,
                reason: remembered.reason ?? request.policyReason ?? request.displaySummary,
                labels: request.riskLabels + ["approval_memory"]
            )
            return permissionResponse(for: remembered, options: options)
        }
        // Pre-decision request entry — gives the user transcript-side
        // visibility on what's awaiting their response.
        appendSupervisionEvent(
            kind: .requested,
            toolName: toolName,
            toolCallId: toolCallId,
            reason: request.policyReason ?? request.displaySummary,
            labels: request.riskLabels
        )
        let decision = await delegate.agentShouldExecuteTool(request)
        if traceACP {
            writeToStandardError(
                "[session/request_permission] \(decision.approved ? "grant" : "deny") tool=\(toolName)\n"
            )
        }
        if decision.approved {
            guard options.allowOnceOptionId != nil else {
                return permissionMissingAllowOnce(request: request, options: options)
            }
            appendSupervisionEvent(
                kind: .granted,
                toolName: toolName,
                toolCallId: toolCallId,
                reason: decision.reason ?? "User approved \(toolName)",
                labels: request.riskLabels
            )
            return permissionResponse(for: decision, options: options)
        }
        appendSupervisionEvent(
            kind: .denied,
            toolName: toolName,
            toolCallId: toolCallId,
            reason: decision.reason ?? "User denied \(toolName)",
            labels: request.riskLabels + ["user_denied"]
        )
        return permissionRejected(reason: decision.reason ?? "Denied by user", options: options)
    }

    /// Whether the person would see a card about this very call. A card about
    /// trusting the folder is not one.
    func permissionShowsCard(params: ACPValue) async -> Bool {
        let request = PermissionApprovalRequest(params: params)
        let policyStore = PermissionPolicyStore(projectRoot: environment.projectRoot)
        guard !request.isWorkspaceTrustAsk, policyStore.rememberedDecision(for: request) == nil else { return false }
        return await delegate.agentShowsCard(for: request)
    }

    private func answerWorkspaceTrustAsk(
        _ request: PermissionApprovalRequest,
        options: ACPPermissionOptions
    ) async -> ACPValue {
        let decision = await delegate.agentShouldTrustWorkspace(for: request)
        appendSupervisionEvent(
            kind: decision.approved ? .granted : .denied,
            toolName: request.toolName,
            toolCallId: request.toolCallId,
            reason: decision.reason ?? request.displaySummary,
            labels: request.riskLabels + ["workspace_trust"]
        )
        if decision.approved, options.allowOnceOptionId == nil {
            return permissionMissingAllowOnce(request: request, options: options)
        }
        return permissionResponse(for: decision, options: options)
    }

    private func permissionMissingAllowOnce(
        request: PermissionApprovalRequest,
        options: ACPPermissionOptions
    ) -> ACPValue {
        let reason = "approval request did not offer allow_once"
        appendSupervisionEvent(
            kind: .denied,
            toolName: request.toolName,
            toolCallId: request.toolCallId,
            reason: reason,
            labels: request.riskLabels + ["malformed_permission_options"]
        )
        return permissionRejected(reason: reason, options: options)
    }

    private func permissionResponse(
        for decision: AgentToolApprovalDecision,
        options: ACPPermissionOptions
    ) -> ACPValue {
        guard decision.approved else {
            return permissionRejected(reason: decision.reason, options: options)
        }
        guard options.allowOnceOptionId != nil else {
            return permissionRejected(
                reason: "approval request did not offer allow_once",
                options: options
            )
        }
        guard case .object(var response) = options.outcome(granted: true) else { return .null }
        if let reason = decision.reason, !reason.isEmpty {
            response["reason"] = .string(reason)
        }
        if let args = decision.args {
            response["args"] = .object(args.mapValues { $0.toACPValue() })
        }
        return .object(response)
    }

    private func permissionRejected(reason: String?, options: ACPPermissionOptions) -> ACPValue {
        guard case .object(var response) = options.outcome(granted: false) else { return .null }
        if let reason, !reason.isEmpty {
            response["reason"] = .string(reason)
        }
        return .object(response)
    }
}
