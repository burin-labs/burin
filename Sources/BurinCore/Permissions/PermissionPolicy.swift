//
//  PermissionPolicy.swift
//  BurinCore
//
//  Thin host-side support for Harn permission policies. Harn owns the
//  policy DSL and evaluator; Burin persists user/workspace rule memory
//  (see PermissionPolicyStore), passes the merged policy into agent
//  loops, and renders Harn's `policyDecision` receipt when the VM asks
//  for approval.
//
//  This file holds the public vocabulary (modes, layers, actions,
//  requests, rules, decision, error). The evaluator lives in
//  PermissionPolicyStore.swift; the request projection lives in
//  PermissionRequestContext.swift; helpers in PermissionPolicyHelpers.swift.
//

import Foundation

/// `CaseIterable` is load-bearing, not convenience: the cross-surface rung
/// census in `PermissionPolicyVocabularyContractTests` walks every case to prove
/// no tier is unreachable from the approval ladder. Without it the census could
/// only walk what the fixture already names, and a tier nobody can ask for would
/// read as agreement.
public enum PermissionApprovalMode: String, Sendable, Equatable, CaseIterable {
    case auto
    /// Editing this workspace runs without asking; running commands, reaching
    /// the network, deleting, moving, and controlling the desktop still ask.
    ///
    /// The same tier, spelled the same way, as `ApprovalMode::AutoEdit` in
    /// `crates/burin-tui/permissions`.
    case autoEdit = "auto-edit"
    case prompt
    case promptWrites = "prompt-writes"

    /// The one owner, on this surface, of the tier a session starts in when a
    /// person is present to answer a prompt.
    ///
    /// Its Rust twin is `DEFAULT_INTERACTIVE_APPROVAL_MODE`. Neither surface
    /// reads the other, so the tie is the shared vocabulary fixture
    /// (`Resources/approval-policy-vocabulary.fixture.json`), which names this
    /// id and is asserted against this constant by
    /// `PermissionPolicyVocabularyContractTests` and against the Rust constant
    /// by `approval_policy_fixture_matches_headless_projection`.
    public static let interactiveDefault: PermissionApprovalMode = .autoEdit
}

/// Who answers a call the rule set resolved to `ask`, projected to Harn as
/// `approval_resolver` beside the policy document.
///
/// The Rust twin is `ApprovalResolver` in `crates/burin-tui/permissions`; the
/// raw values are the wire spellings Burin's pipeline accepts.
public enum PermissionApprovalResolver: String, Sendable, Equatable, CaseIterable {
    /// A person, through the approval prompt.
    case host
    /// A reviewer model answers first. Harn leaves anything it declines at
    /// `ask`, so the person still decides it.
    case autoReview = "auto_review"
    /// Every `ask` is answered yes. The catastrophic floor still refuses.
    case allowAll = "allow_all"

    /// The resolver a session starts with when a person is present. Paired
    /// with `PermissionApprovalMode.interactiveDefault`, and held to the
    /// fixture's `defaultInteractiveRung` by
    /// `PermissionPolicyVocabularyContractTests`.
    public static let interactiveDefault: PermissionApprovalResolver = .autoReview
}

public enum PermissionPolicyLayer: Sendable, Equatable {
    case user
    case workspace
}

public enum PermissionPolicyAction: String, Sendable, Equatable {
    case allow
    case ask
    case deny
}

public struct AgentToolApprovalDecision: Sendable, Equatable {
    public let approved: Bool
    public let reason: String?
    public let args: [String: HarnValue]?

    public init(approved: Bool, reason: String? = nil, args: [String: HarnValue]? = nil) {
        self.approved = approved
        self.reason = reason
        self.args = args
    }
}

public struct PermissionPolicyMatch: Sendable, Equatable {
    public var fields: [String: HarnValue]

    public init(fields: [String: HarnValue]) {
        self.fields = fields
    }
}

public struct PermissionPolicyRule: Sendable, Equatable {
    public let id: String
    public let action: PermissionPolicyAction
    public let match: PermissionPolicyMatch
    public let reason: String?
    public let source: String?
    public let createdAt: String?
    public let approvalMemoryFamily: String?

    public init(
        id: String,
        action: PermissionPolicyAction,
        match: PermissionPolicyMatch,
        reason: String? = nil,
        source: String? = nil,
        createdAt: String? = nil,
        approvalMemoryFamily: String? = nil
    ) {
        self.id = id
        self.action = action
        self.match = match
        self.reason = reason
        self.source = source
        self.createdAt = createdAt
        self.approvalMemoryFamily = approvalMemoryFamily
    }

    var harnValue: HarnValue {
        var dict: [String: HarnValue] = [
            "id": .string(id),
            "action": .string(action.rawValue),
            "match": .dict(match.fields)
        ]
        if let reason, !reason.isEmpty { dict["reason"] = .string(reason) }
        if let source, !source.isEmpty { dict["source"] = .string(source) }
        if let createdAt, !createdAt.isEmpty { dict["created_at"] = .string(createdAt) }
        if let approvalMemoryFamily { dict["approval_memory_family"] = .string(approvalMemoryFamily) }
        return .dict(dict)
    }
}

public struct PermissionApprovalRequest: Sendable, Equatable {
    public let sessionId: String?
    public let id: String?
    public let toolCallId: String?
    public let toolName: String
    public let rawArguments: [String: ACPValue]
    public let arguments: [String: HarnValue]
    public let approvalRequest: [String: ACPValue]
    public let policyDecision: [String: ACPValue]
    /// Catalog facts from the canonical Harn callback, decoded by Harn.
    public let toolAnnotations: ACPValue?

    public init(
        sessionId: String? = nil,
        id: String? = nil,
        toolCallId: String? = nil,
        toolName: String,
        rawArguments: [String: ACPValue],
        approvalRequest: [String: ACPValue] = [:],
        policyDecision: [String: ACPValue] = [:],
        toolAnnotations: ACPValue? = nil
    ) {
        self.sessionId = sessionId
        self.id = id
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.rawArguments = rawArguments
        self.arguments = rawArguments.mapValues { HarnValue.fromACPValue($0) }
        self.approvalRequest = approvalRequest
        self.policyDecision = policyDecision
        self.toolAnnotations = toolAnnotations
    }

    public init(params: ACPValue?) {
        // Canonical ACP v0.12.2 `session/request_permission` request (#2639,
        // harn v0.8.51+): the tool name is on `toolCall.title`, args on
        // `toolCall.rawInput`, and harn's vendor envelopes ride along under
        // `toolCall._meta.harn = { toolName, approvalRequest, policyDecision }`.
        // The legacy top-level `approvalRequest` / `policyDecision` and
        // `toolCall.toolName` were dropped by harn and are no longer read.
        let object = params?.objectValue ?? [:]
        let toolCall = object["toolCall"]?.objectValue ?? [:]
        let harnMeta = toolCall["_meta"]?.objectValue?["harn"]?.objectValue ?? [:]
        let approvalRequest = harnMeta["approvalRequest"]?.objectValue ?? [:]
        let policyDecision = harnMeta["policyDecision"]?.objectValue ?? [:]
        let rawArguments = toolCall["rawInput"]?.objectValue
            ?? approvalRequest["args"]?.objectValue
            ?? [:]
        let toolName = harnMeta["toolName"]?.stringValue
            ?? toolCall["title"]?.stringValue
            ?? approvalRequest["action"]?.stringValue
            ?? ""
        self.init(
            sessionId: object["sessionId"]?.stringValue,
            id: approvalRequest["id"]?.stringValue,
            toolCallId: toolCall["toolCallId"]?.stringValue ?? approvalRequest["id"]?.stringValue,
            toolName: toolName,
            rawArguments: rawArguments,
            approvalRequest: approvalRequest,
            policyDecision: policyDecision,
            toolAnnotations: harnMeta["toolAnnotations"]
        )
    }

    public var riskLabels: [String] {
        (policyDecision["risk_labels"]?.arrayValue ?? []).compactMap(\.stringValue)
    }

    /// True when the only thing holding this call is that the folder is not
    /// trusted, so the answer is a decision about the folder. Read from the
    /// authority Harn stamps on the untrusted-folder rule's required approval;
    /// a person's rule cannot claim it, and a reused rule id is not evidence.
    public var isWorkspaceTrustAsk: Bool {
        approvalMetadata["authority"]?.stringValue == PermissionPolicyStore.workspaceTrustAuthority
    }

    private var approvalMetadata: [String: ACPValue] {
        policyDecision["required_approval"]?.objectValue?["metadata"]?.objectValue ?? [:]
    }

    /// The one place that decides whether only the person may answer, each
    /// time: no remembered, automatic or default yes counts. Every authority a
    /// rule names counts, also one this app does not know, so a newer pipeline
    /// never gets a yes the person did not give. The folder question by itself
    /// is the exception: a trusted folder's ordinary rules answer the call.
    public var needsThePerson: Bool {
        guard let authority = approvalMetadata["authority"], authority != .null else { return false }
        return !isWorkspaceTrustAsk || approvalMetadata["mode"]?.stringValue != nil
    }

    /// True when the Auto review model judged this call before it reached the
    /// host, as opposed to declining to judge it.
    public var reviewerAnswered: Bool {
        policyDecision["auto_review"]?.objectValue?["reviewer_answered"]?.boolValue == true
    }

    /// The same call as an ordinary approval, once the folder is trusted.
    public func withoutWorkspaceTrustAsk() -> PermissionApprovalRequest {
        var decision = policyDecision
        // The trust rule's verdict, not this call's: dropped so an ordinary
        // card does not still say the folder is untrusted.
        for key in ["required_approval", "matched_rule", "reason"] { decision.removeValue(forKey: key) }
        // The mode still asks about the call itself.
        if let mode = approvalMetadata["mode"] {
            decision["required_approval"] = .object(["metadata": .object(["authority": .string("mode"), "mode": mode])])
        }
        return PermissionApprovalRequest(
            sessionId: sessionId, id: id, toolCallId: toolCallId, toolName: toolName,
            rawArguments: rawArguments, approvalRequest: approvalRequest,
            policyDecision: decision, toolAnnotations: toolAnnotations
        )
    }

    public var policyReason: String? {
        policyDecision["reason"]?.stringValue
            ?? approvalRequest["undo_metadata"]?.objectValue?["policy_decision"]?.objectValue?["reason"]?.stringValue
    }

    /// Why this call is held for a person: a lethal-trifecta confirmation, or
    /// the reason the reviewer model declined it. Same rule and wording as the
    /// TUI's `risk_reason` in `crates/burin-tui/protocol/src/permission.rs`.
    ///
    /// Harn records a reviewer that answered and declined on the decision
    /// receipt (`auto_review`), then puts the same call to the host. A review
    /// the reviewer could not answer (timeout, no reviewer) is not its verdict
    /// and says nothing.
    public var heldReason: String? {
        if riskLabels.contains("lethal_trifecta") {
            return policyDecision["reason"]?.stringValue
        }
        if needsThePerson {
            guard let mode = approvalMetadata["mode"]?.stringValue else { return policyReason }
            return String(format: NSLocalizedString(
                "%@ mode asks before every call to a connected server.",
                comment: "Approval card explanation; the placeholder is a mode's name, such as Ask or Plan."
            ), mode.prefix(1).uppercased() + mode.dropFirst())
        }
        guard let review = policyDecision["auto_review"]?.objectValue,
              review["reviewer_answered"]?.boolValue == true,
              review["approved"]?.boolValue == false
        else { return nil }
        if let rationale = review["rationale"]?.stringValue?.trimmedNonEmpty {
            return String(format: NSLocalizedString(
                "The reviewer did not approve this: %@",
                comment: "Approval card explanation; the reviewer's original rationale remains unchanged."
            ), rationale)
        }
        return NSLocalizedString("The reviewer did not approve this.", comment: "Approval card explanation")
    }

    public var displaySummary: String {
        let context = PermissionRequestContext(request: self)
        if let compositionSummary = context.compositionSummary {
            return compositionSummary
        }
        if let command = stringArgument("command") { return command }
        if let path = stringArgument("path") { return path }
        if let url = stringArgument("url") { return url }
        return policyReason ?? "Awaiting approval"
    }

    public var scopeDetails: [String] {
        let context = PermissionRequestContext(request: self)
        var lines = context.detailLines
        // Harn sends a masked copy for display. Keep nested fields and the end
        // of long messages visible in the same scroll area as the decision.
        if !context.mcpServers.isEmpty, !rawArguments.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(rawArguments) {
                lines.append(String(decoding: data, as: UTF8.self))
            }
        }
        return lines
    }

    public func stringArgument(_ key: String) -> String? {
        rawArguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

public enum PermissionPolicyError: Error, Equatable {
    case managedPolicy(layer: PermissionPolicyLayer)
    case workspaceAllowUnsupported
    case workspaceUntrusted
    case unsupportedMatcher(field: String)
    case invalidPolicy(path: String, problem: String)
}

extension PermissionPolicyError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .managedPolicy(let layer):
            return "The \(layer) permission policy is managed and cannot be edited locally."
        case .workspaceAllowUnsupported:
            return "Workspace allow rules are not supported; save allow rules to the user policy."
        case .workspaceUntrusted:
            return "The workspace permission policy is unavailable until you trust this folder."
        case .unsupportedMatcher(let field):
            return "Cannot remember a permission scoped by \(field) until every Burin runtime supports it. This request will continue to ask."
        case .invalidPolicy(let path, let problem):
            return "Permission policy at \(path) is invalid: \(problem). Fix or remove this file; Burin is denying tool calls until it is valid."
        }
    }
}
