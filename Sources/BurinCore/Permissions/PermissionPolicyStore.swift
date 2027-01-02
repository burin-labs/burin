//
//  PermissionPolicyStore.swift
//  BurinCore
//
//  Host-side coordinator for the Harn permission policy. Loads layered
//  policy documents (user → workspace → mode → base), evaluates incoming
//  approval requests, remembers user decisions, and exposes the merged
//  view to the agent loop.
//

import Foundation
import BurinHostCoreBindings

public struct PermissionPolicyStore: Sendable {
    public let projectRoot: String
    private let userPolicyPathOverride: String?
    private let workspaceTrustStore: WorkspaceTrustStore
    let workspaceTrust: WorkspaceTrustLevel
    private let wildcardRules: WildcardRuleLevel

    public init(
        projectRoot: String,
        userPolicyPath: String? = nil,
        workspaceTrust: WorkspaceTrustLevel? = nil,
        wildcardRules: WildcardRuleLevel? = nil,
        workspaceTrustStore: WorkspaceTrustStore = .shared
    ) {
        self.projectRoot = URL(fileURLWithPath: projectRoot).standardizedFileURL.path
        self.userPolicyPathOverride = userPolicyPath
        self.workspaceTrustStore = workspaceTrustStore
        self.workspaceTrust = WorkspaceTrustStore.effectiveTrustLevel(
            projectRoot: self.projectRoot,
            explicitTrust: workspaceTrust,
            store: workspaceTrustStore
        )
        self.wildcardRules = wildcardRules ?? PermissionsSettings.wildcardRulePolicy()
    }

    public static func userPolicyPath() -> String {
        // F17 mitigation: the env-var override exists for the test harness.
        // Honoring it in a release build would let any subprocess (or a
        // hostile .env loaded via F16) re-aim the user policy at an
        // attacker-controlled file that auto-approves every tool.
        // `TestOnlyOverridePolicy` is the shared owner of that rule;
        // it still means DEBUG or BURIN_TESTING=1.
        return userPolicyPath(
            environment: ProcessInfo.processInfo.environment,
            allowsTestOnlyOverrides: TestOnlyOverridePolicy.isAllowed()
        )
    }

    /// The user policy path as a pure function of explicit inputs, so the
    /// release-build direction is assertable.
    public static func userPolicyPath(
        environment: [String: String],
        allowsTestOnlyOverrides: Bool
    ) -> String {
        if allowsTestOnlyOverrides,
           let override = environment["BURIN_PERMISSION_POLICY_USER_PATH"],
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        return BurinPlatformPaths.burinFile("permission-policy.json")
    }

    public static func workspacePolicyPath(projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent(".burin/permission-policy.json")
    }

    public func policyPath(for layer: PermissionPolicyLayer) -> String {
        switch layer {
        case .user:
            return userPolicyPathOverride ?? Self.userPolicyPath()
        case .workspace:
            return Self.workspacePolicyPath(projectRoot: projectRoot)
        }
    }

    /// `asksToTrust` turns the untrusted-folder refusal into a question. Only a
    /// surface with a person answering approvals may pass it: a headless run
    /// cannot answer, and an answer-yes resolver would grant every call.
    public func effectiveApprovalPolicy(mode: PermissionApprovalMode, asksToTrust: Bool = false) -> HarnValue {
        let docs = [
            basePolicy(),
            untrustedWorkspacePolicy(asksToTrust: asksToTrust),
            modePolicy(mode),
            Self.gateWildcardAllows(
                policyForExecution(loadPolicy(at: policyPath(for: .user)), layer: .user),
                level: wildcardRules,
                workspaceIsTrusted: workspaceTrust.allowsProjectCapabilities
            ),
            workspacePolicy()
        ]
        return .dict(mergePolicies(docs))
    }

    /// The same Harn policy is injected into the VM and evaluated natively.
    /// Persistence metadata becomes Harn source authority and literal identity.
    public func harnApprovalPolicy(mode: PermissionApprovalMode, asksToTrust: Bool = false) -> HarnValue {
        var policy = effectiveApprovalPolicy(mode: mode, asksToTrust: asksToTrust).asDict ?? [:]
        // An external read root reaches Harn's workspace boundary, which admits
        // every tool under it, writes included. The TUI owns the grant (bc#9380):
        // it validates each root, widens the file and child-process read roots,
        // and adds the rule that keeps the root read-only. The IDE does none of
        // that yet, so shipping the list here would admit a write at the
        // boundary with nothing but the tool executor's root check behind it.
        // Withheld until the IDE adopts the whole grant.
        policy.removeValue(forKey: "external_roots")
        for key in ["version", "managed", "locked"] { policy.removeValue(forKey: key) }
        policy["rules"] = .list((policy["rules"]?.asList ?? [])
            .filter { $0.asDict?["approval_memory_family"] == nil }
            .map(harnWireRule))
        return .dict(policy)
    }

    /// Keep only the fields Harn's rule vocabulary accepts. Built by selection
    /// rather than by removing known-bad keys, so a future persisted field
    /// cannot leak onto the wire by default.
    private func harnWireRule(_ rule: HarnValue) -> HarnValue {
        guard let fields = rule.asDict else { return rule }
        var wire: [String: HarnValue] = [:]
        for key in ["id", "action", "match", "reason"] where fields[key] != nil {
            wire[key] = fields[key]
        }
        let authority = approvalRuleAuthority(source: fields["source"]?.asString)
        wire["source"] = .string(authority.source)
        if authority.literalIdentity {
            wire["identity_match"] = .string("literal")
        }
        // Lets the pipeline keep a resolver off the trust question by provenance,
        // not by an id a person's rule can reuse (#12386). The root names the
        // folder the hold is about, so a trust answer for one folder never
        // settles a hold on another.
        if fields["source"]?.asString == Self.untrustedWorkspaceRuleSource {
            wire["approval"] = .dict(["metadata": .dict([
                "authority": .string(Self.workspaceTrustAuthority),
                "root": .string(WorkspaceTrustStore.normalizedProjectRoot(projectRoot))
            ])])
        }
        return .dict(wire)
    }

    /// The only layer that authors the untrusted-folder rule stamps this source.
    static let untrustedWorkspaceRuleSource = "burin-workspace-trust"
    /// What the wire projection stamps on that rule's required approval.
    static let workspaceTrustAuthority = "workspace_trust"

    /// What the agent and the person read when the folder stays untrusted.
    public static let untrustedFolderRefusal = NSLocalizedString(
        "This folder isn't trusted, so Burin can't change files or run commands in it. Trust the folder to continue.",
        comment: "Refusal the agent and the person read when a folder stays untrusted"
    )

    /// What a trusted folder's policy decides for `request` under `mode`: the
    /// answer to a call Harn held only on trust, once the folder is trusted.
    /// `nil` means the call still needs a person, as any ordinary ask does.
    public func decisionOnceTrusted(
        for request: PermissionApprovalRequest,
        mode: PermissionApprovalMode
    ) -> AgentToolApprovalDecision? {
        let trusted = PermissionPolicyStore(
            projectRoot: projectRoot,
            userPolicyPath: userPolicyPathOverride,
            workspaceTrust: .trusted,
            wildcardRules: wildcardRules,
            workspaceTrustStore: workspaceTrustStore
        )
        guard let evaluation = trusted.evaluation(for: request.withoutWorkspaceTrustAsk(), mode: mode) else { return nil }
        switch evaluation.action {
        case .allow where request.needsThePerson: return nil
        case .allow: return AgentToolApprovalDecision(approved: true, reason: evaluation.reason)
        case .deny: return AgentToolApprovalDecision(approved: false, reason: evaluation.reason)
        case .ask: return nil
        }
    }

    /// Read for the separate command-consent host gate and parity diagnostics.
    /// Canonical ACP permission callbacks use `rememberedDecision`, because
    /// Harn already evaluated authored and mode rules before calling the host.
    func decision(for request: PermissionApprovalRequest) -> AgentToolApprovalDecision? {
        guard let evaluation = evaluation(for: request) else { return nil }
        return Self.approvalDecision(from: evaluation)
    }

    /// Only literal in-flow decisions may answer an ACP permission request
    /// after Harn has deferred it. Authored policy and mode rules were already
    /// evaluated by Harn; replaying them here creates a second decision core.
    func rememberedDecision(for request: PermissionApprovalRequest) -> AgentToolApprovalDecision? {
        guard let evaluation = evaluation(for: request),
              evaluation.action == .deny || (evaluation.source == "user" && !request.needsThePerson) else { return nil }
        return Self.approvalDecision(from: evaluation)
    }

    private static func approvalDecision(from evaluation: Evaluation) -> AgentToolApprovalDecision? {
        switch evaluation.action {
        case .allow:
            guard evaluation.ruleID != nil else { return nil }
            return AgentToolApprovalDecision(approved: true, reason: evaluation.reason)
        case .deny:
            return AgentToolApprovalDecision(approved: false, reason: evaluation.reason)
        case .ask:
            return nil
        }
    }

    /// Read the persisted rules for a layer, normalized through the same
    /// pipeline as `effectiveApprovalPolicy`. Used by the Settings UI to
    /// render the persistent allowlist editor without having to re-parse
    /// the JSON on the call site.
    public func storedRules(layer: PermissionPolicyLayer) throws -> [PermissionPolicyRule] {
        let doc = try policyForRead(loadPolicy(at: policyPath(for: layer)))
        return (doc["rules"]?.asList ?? []).compactMap(Self.storedRule)
    }

    /// Drop one rule from a layer's persisted document. Used by the
    /// Settings allowlist editor. Returns `true` if a rule was removed.
    @discardableResult
    public func deleteRule(id: String, layer: PermissionPolicyLayer) throws -> Bool {
        try removeStoredRule(id: id, layer: layer)
    }

    @discardableResult
    public func remember(
        request: PermissionApprovalRequest,
        action: PermissionPolicyAction,
        layer: PermissionPolicyLayer = .workspace
    ) throws -> PermissionPolicyRule {
        if layer == .workspace, !workspaceTrust.allowsProjectCapabilities {
            throw PermissionPolicyError.workspaceUntrusted
        }
        if layer == .workspace, action == .allow {
            throw PermissionPolicyError.workspaceAllowUnsupported
        }
        if PermissionRequestContext(request: request).extensionId != nil {
            throw PermissionPolicyError.unsupportedMatcher(field: "extension_id")
        }
        let proposed: PermissionPolicyRule
        if action == .ask {
            proposed = askRule(from: request)
        } else {
            proposed = try captureRule(request: request, action: action)
        }
        return try persistRule(proposed, layer: layer)
    }

    private func askRule(from request: PermissionApprovalRequest) -> PermissionPolicyRule {
        let context = PermissionRequestContext(request: request)
        let toolName = context.toolName
        var match: [String: HarnValue] = ["tool": .string(toolName)]
        addMatch(&match, key: "tool_kind", value: context.toolKind)
        addMatch(&match, key: "side_effect", value: context.sideEffects.first)
        addMatch(&match, key: "path", value: context.paths.first)
        addMatch(&match, key: "command", value: context.commands.first)
        addMatch(&match, key: "url", value: context.urls.first)
        addMatch(&match, key: "domain", value: context.domains.first)
        addMatch(&match, key: "mcp_server", value: context.mcpServers.first)
        addMatch(&match, key: "mcp_tool", value: context.mcpTools.first)
        addMatch(&match, key: "method", value: context.methods.first)
        addMatch(&match, key: "agent", value: context.agent)
        addMatch(&match, key: "persona", value: context.persona)
        addMatch(&match, key: "extension_id", value: context.extensionId)
        addMatch(&match, key: "mode", value: context.mode)
        addMatch(&match, key: "env_mode", value: context.envModes.first)
        addMatch(&match, key: "capability", value: context.capabilities.first)
        return PermissionPolicyRule(
            id: stableRuleID(action: .ask, match: match),
            action: .ask,
            match: PermissionPolicyMatch(fields: match),
            reason: "Ask before future \(toolName) calls matching this pattern.",
            source: Self.approvalMemorySource
        )
    }

    /// Source tag stamped on rules captured from a concrete user approval.
    /// These rules are remembered verbatim from a single invocation, so
    /// their identity fields (command / mcp_server / mcp_tool / …) must be
    /// compared with exact equality, never glob-expanded.
    static let approvalMemorySource = "burin-approval-memory"

    func captureRule(request: PermissionApprovalRequest, action: PermissionPolicyAction) throws -> PermissionPolicyRule {
        let json = try BurinHostCoreBindings.captureApprovalDecision(
            requestJson: hostRequestJSON(request), allow: action == .allow
        )
        let value = try JSONDecoder().decode(ACPValue.self, from: Data(json.utf8))
        guard let match = HarnValue.fromACPValue(value).asDict else {
            throw PermissionPolicyError.invalidPolicy(path: "Harn evaluator", problem: "Invalid remembered decision")
        }
        return PermissionPolicyRule(
            id: stableRuleID(action: action, match: match), action: action,
            match: PermissionPolicyMatch(fields: match),
            reason: "User \(action == .allow ? "approved" : "denied") this exact invocation.",
            source: Self.approvalMemorySource
        )
    }

    func sessionDecision(for request: PermissionApprovalRequest, rules: [PermissionPolicyRule]) -> AgentToolApprovalDecision? {
        guard !rules.isEmpty,
              let result = evaluation(for: request, sessionRules: rules),
              result.action == .deny || (result.source == "user" && !request.needsThePerson) else { return nil }
        return Self.approvalDecision(from: result)
    }

    private func addMatch(_ match: inout [String: HarnValue], key: String, value: String?) {
        guard let value else { return }
        match[key] = .string(value)
    }

    /// One evaluator verdict. `ruleID` names the rule that produced it so a
    /// parity harness can compare *which* rule fired, not merely the action —
    /// two evaluators agreeing on `allow` for different reasons is still a
    /// divergence (bc#6485).
    struct Evaluation {
        let action: PermissionPolicyAction
        let ruleID: String?
        let reason: String
        let receipt: [String: ACPValue]
        let source: String?
    }

    private func hostRequestJSON(_ request: PermissionApprovalRequest) throws -> String {
        var decision = request.policyDecision
        if let context = decision["context"], context.objectValue == nil {
            throw PermissionPolicyError.invalidPolicy(path: "approval request", problem: "context must be an object")
        }
        var context = decision["context"]?.objectValue ?? [:]
        if context["side_effect"] == nil && context["sideEffect"] == nil
            && context["requested_side_effect_level"] == nil && context["requestedSideEffectLevel"] == nil {
            context["side_effect"] = .string(PermissionRequestContext.undeclaredSideEffectLevel)
        }
        decision["context"] = .object(context)
        var fields: [String: ACPValue] = [
            "tool_name": .string(request.toolName),
            "arguments": .object(request.rawArguments),
            "policy_decision": .object(decision),
            "approval_request": .object(request.approvalRequest),
            "workspace_boundary": .object(["root": .string(projectRoot)])
        ]
        if let annotations = request.toolAnnotations { fields["tool_annotations"] = annotations }
        let data = try JSONEncoder().encode(ACPValue.object(fields))
        guard let json = String(data: data, encoding: .utf8) else {
            throw PermissionPolicyError.invalidPolicy(path: "approval request", problem: "Invalid JSON encoding")
        }
        return json
    }

    /// Evaluate a request against the merged policy. Internal rather than
    /// private so `PermissionPolicyParityTests` can compare this verdict with
    /// the Harn evaluator's on a shared corpus.
    func evaluation(
        for request: PermissionApprovalRequest,
        mode: PermissionApprovalMode = .auto,
        sessionRules: [PermissionPolicyRule] = []
    ) -> Evaluation? {
        do {
            var policy = harnApprovalPolicy(mode: mode).asDict ?? [:]
            policy["rules"] = .list((policy["rules"]?.asList ?? []) + sessionRules.map { harnWireRule($0.harnValue) })
            return evaluation(for: request, policyJSON: try Self.json(of: policy))
        } catch {
            return Self.unavailable(error)
        }
    }

    static func json(of policy: [String: HarnValue]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: harnValueToJSON(.dict(policy)))
        guard let json = String(data: data, encoding: .utf8) else {
            throw PermissionPolicyError.invalidPolicy(path: "approval policy", problem: "Invalid JSON encoding")
        }
        return json
    }

    private static func unavailable(_ error: Error) -> Evaluation {
        Evaluation(action: .deny, ruleID: nil, reason: "Permission evaluation unavailable: \(error)", receipt: [:], source: nil)
    }

    /// One merged policy can judge many requests without being read again.
    func evaluation(for request: PermissionApprovalRequest, policyJSON: String) -> Evaluation {
        do {
            let json = try BurinHostCoreBindings.evaluateApprovalPolicy(
                policyJson: policyJSON,
                requestJson: hostRequestJSON(request)
            )
            let value = try JSONDecoder().decode(ACPValue.self, from: Data(json.utf8))
            guard let fields = value.objectValue,
                  let actionText = fields["action"]?.stringValue,
                  let action = PermissionPolicyAction(rawValue: actionText),
                  let reason = fields["reason"]?.stringValue,
                  let receipt = fields["receipt"]?.objectValue,
                  receipt["type"]?.stringValue == "harn.permission_policy_decision.v1" else {
                throw PermissionPolicyError.invalidPolicy(path: "Harn evaluator", problem: "Invalid permission decision")
            }
            let rule = fields["matched_rule"]?.objectValue
            let authored = ["rules", "user", "mode"].contains(rule?["source"]?.stringValue ?? "")
            let ruleID = authored ? rule?["id"]?.stringValue : nil
            return Evaluation(action: action, ruleID: ruleID, reason: reason, receipt: receipt, source: rule?["source"]?.stringValue)
        } catch {
            return Self.unavailable(error)
        }
    }

    private func workspacePolicy() -> [String: HarnValue] {
        guard workspaceTrust.allowsProjectCapabilities else {
            return ["version": .int(1), "rules": .list([])]
        }
        let localPath = policyPath(for: .workspace)
        var sources: [String] = []
        if let parent = workspaceTrustStore.inheritedPolicyParent(forProjectRoot: projectRoot) {
            sources.append(Self.workspacePolicyPath(projectRoot: parent))
        }
        sources.append(localPath)
        let sourcePolicies = sources.map { policyForExecution(loadPolicy(at: $0), layer: .workspace) }
        var policy = mergePolicies(sourcePolicies)
        let rules = policy["rules"]?.asList ?? []
        policy["rules"] = .list(rules.filter { rule in
            rule.asDict?["action"]?.asString != PermissionPolicyAction.allow.rawValue
        })
        for key in [
            "auto_approve",
            "write_path_allowlist",
            "external_roots",
            "allow_external_paths",
            "allow_sensitive_paths"
        ] {
            policy.removeValue(forKey: key)
        }
        if policy["repeat_action"]?.asString == PermissionPolicyAction.allow.rawValue {
            policy.removeValue(forKey: "repeat_action")
            policy.removeValue(forKey: "repeat_limit")
        }
        // Last-writer-wins merge would let a local worktree setting erase a
        // stricter source-checkout repeat control. Inheritance only narrows.
        if sourcePolicies.contains(where: { $0["repeat_action"]?.asString == "deny" }) {
            policy["repeat_action"] = .string("deny")
        } else if sourcePolicies.contains(where: { $0["repeat_action"]?.asString == "ask" }) {
            policy["repeat_action"] = .string("ask")
        }
        let limits = sourcePolicies.compactMap { $0["repeat_limit"]?.asInt }
        if let strictest = limits.min(), policy["repeat_action"] != nil {
            policy["repeat_limit"] = .int(strictest)
        }
        return policy
    }

    private func mergePolicies(_ policies: [[String: HarnValue]]) -> [String: HarnValue] {
        var merged: [String: HarnValue] = ["version": .int(1), "rules": .list([])]
        for policy in policies.map(normalizePolicy) {
            merged["rules"] = .list((merged["rules"]?.asList ?? []) + (policy["rules"]?.asList ?? []))
            for key in ["auto_approve", "auto_deny", "require_approval", "write_path_allowlist", "external_roots"] {
                merged[key] = mergeStringLists(merged[key], policy[key])
            }
            for key in ["allow_external_paths", "allow_sensitive_paths"] where policy[key]?.asBool == true {
                merged[key] = .bool(true)
            }
            if let repeatLimit = policy["repeat_limit"] {
                merged["repeat_limit"] = repeatLimit
            }
            if let repeatAction = policy["repeat_action"] {
                merged["repeat_action"] = repeatAction
            }
        }
        return normalizePolicy(merged)
    }

    private func mergeStringLists(_ left: HarnValue?, _ right: HarnValue?) -> HarnValue? {
        let values = (left?.asList ?? []) + (right?.asList ?? [])
        let strings = Array(Set(values.compactMap(\.stringValue))).sorted()
        return strings.isEmpty ? nil : .list(strings.map { .string($0) })
    }

    func stableRuleID(action: PermissionPolicyAction, match: [String: HarnValue]) -> String {
        let entries = match.compactMap { key, value -> String? in
            guard let canonical = canonicalMatchValue(value) else { return nil }
            return "\(key)=\(canonical)"
        }.sorted()
        let basis = "\(action.rawValue)|\(entries.joined(separator: "|"))"
        let hash = basis.unicodeScalars.reduce(UInt32(2_166_136_261)) { partial, scalar in
            (partial ^ scalar.value) &* 16_777_619
        }
        return "\(action.rawValue)-\(String(hash, radix: 16))"
    }

    private func canonicalMatchValue(_ value: HarnValue) -> String? {
        switch value {
        case .string(let string):
            return string
        case .int(let int):
            return "\(int)"
        case .float(let double):
            return "\(double)"
        case .bool(let bool):
            return "\(bool)"
        case .list(let list):
            let values = list.compactMap(canonicalMatchValue).sorted()
            return "[\(values.joined(separator: ","))]"
        case .dict:
            return nil
        case .nilValue:
            return nil
        }
    }

}
