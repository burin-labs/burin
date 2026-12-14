//
//  HarnHostServer+CommandConsent.swift
//  BurinCore
//
//  Host handler for `host_call("permission.request", ...)` — the bridge the
//  harn `command_policy` consent gate (`burin_command_consent` in
//  `run-policy.harn`) calls when a command lands on a `require_approval`
//  disposition. It routes the decision through the SAME approval path the
//  canonical ACP `session/request_permission` uses (`agentShouldExecuteTool` +
//  `PermissionPolicyStore` remembered decisions), and adds the user-configured
//  command allowlist as a pre-approval fast-path so a command the allowlist
//  wholly covers runs without prompting, after every deny has had its say.
//  The never-approvable catastrophic floor is enforced by the harn
//  primitive BEFORE this gate and is never routed here, so an
//  approving user can never let a catastrophic command run.
//

import Foundation

extension HarnHostServer {
    /// Handle `permission.request` — a command-policy consent query.
    ///
    /// Params: `{ tool, command, risk_labels?: [String], reason?: String }`.
    /// Returns: `{ approved: Bool, reason: String }`. A missing/empty command
    /// fails closed (not approved) so a malformed query never opens a command.
    func handleCommandPermissionRequest(params: ACPValue) async -> ACPValue {
        let obj = params.objectValue ?? [:]
        let command = obj["command"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let toolName = obj["tool"]?.stringValue ?? "run"
        let reason = obj["reason"]?.stringValue ?? "Command requires approval"
        let riskLabels = obj["risk_labels"]?.arrayValue?.compactMap(\.stringValue) ?? []

        guard !command.isEmpty else {
            return Self.consentResult(approved: false, reason: "empty command is not approvable")
        }

        let request = PermissionApprovalRequest(
            toolName: toolName,
            rawArguments: ["command": .string(command)],
            approvalRequest: ["action": .string(toolName)],
            policyDecision: [
                "reason": .string(reason),
                "risk_labels": .array(riskLabels.map(ACPValue.string))
            ]
        )

        // Deterministic host-policy deny (mirrors session/request_permission).
        if let denyReason = denyReasonForToolUse(name: toolName, args: request.rawArguments) {
            appendSupervisionEvent(
                kind: .denied,
                toolName: toolName,
                toolCallId: nil,
                reason: denyReason,
                labels: riskLabels + ["host_policy"]
            )
            return Self.consentResult(approved: false, reason: denyReason)
        }

        // Policy decision (PermissionPolicyStore). A deny answers first.
        let policyStore = PermissionPolicyStore(projectRoot: environment.projectRoot)
        let policyDecision = policyStore.decision(for: request)
        if let denied = policyDecision, !denied.approved {
            appendSupervisionEvent(
                kind: .denied,
                toolName: toolName,
                toolCallId: nil,
                reason: denied.reason ?? reason,
                labels: riskLabels + ["approval_memory"]
            )
            return Self.consentResult(approved: false, reason: denied.reason ?? reason)
        }

        // The person just allowed this exact command on its card. An ordinary
        // `run` rule or a different command approves nothing here (bc#9629).
        if await delegate.agentConsumeCardApproval(tool: toolName, command: command) {
            let event = "Approved by user on its card"
            return grantedConsent(toolName: toolName, event: event, labels: riskLabels, reason: event.lowercased())
        }

        // Explicit preapprovals apply only after every deterministic deny.
        if commandIsUserAllowlisted(command) {
            return grantedConsent(
                toolName: toolName,
                event: "Allowed by user command allowlist",
                labels: riskLabels + ["command_allowlist"],
                reason: "allowlisted by user settings"
            )
        }

        // A remembered allow (a remembered deny answered above).
        if let remembered = policyDecision {
            let granted = remembered.reason ?? reason
            let labels = riskLabels + ["approval_memory"]
            return grantedConsent(toolName: toolName, event: granted, labels: labels, reason: granted)
        }

        appendSupervisionEvent(
            kind: .requested,
            toolName: toolName,
            toolCallId: nil,
            reason: reason,
            labels: riskLabels
        )
        let decision = await delegate.agentShouldExecuteTool(request)
        appendSupervisionEvent(
            kind: decision.approved ? .granted : .denied,
            toolName: toolName,
            toolCallId: nil,
            reason: decision.reason ?? (decision.approved ? "User approved \(toolName)" : "User denied \(toolName)"),
            labels: riskLabels + (decision.approved ? [] : ["user_denied"])
        )
        return Self.consentResult(
            approved: decision.approved,
            reason: decision.reason ?? (decision.approved ? "approved" : "denied by user")
        )
    }

    private func grantedConsent(toolName: String, event: String, labels: [String], reason: String) -> ACPValue {
        appendSupervisionEvent(kind: .granted, toolName: toolName, toolCallId: nil, reason: event, labels: labels)
        return Self.consentResult(approved: true, reason: reason)
    }

    /// True when `command` matches the user's Settings command allowlist.
    private func commandIsUserAllowlisted(_ command: String) -> Bool {
        let allowlist = commandAllowlistProvider()
        return CommandAllowlist(commands: allowlist).covers(command)
    }

    private static func consentResult(approved: Bool, reason: String) -> ACPValue {
        .object([
            "approved": .bool(approved),
            "reason": .string(reason)
        ])
    }
}
