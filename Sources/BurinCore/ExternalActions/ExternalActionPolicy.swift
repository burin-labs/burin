//
//  ExternalActionPolicy.swift
//  BurinCore
//
//  Typed user and managed policy for actions that affect an outside service.
//  This is separate from ordinary tool approval: enabling automatic shell
//  tools never grants authority to send, publish, book, or spend.
//

import Foundation

public struct ExternalActionEffectivePolicy: Sendable {
    public let user: ExternalActionUserPolicy
    public let managed: ExternalActionManagedPolicy

    public static func load(
        configURL: URL = URL(fileURLWithPath: BurinPlatformPaths.burinFile("config.json")),
        managedURL: URL = URL(fileURLWithPath: BurinPlatformPaths.burinFile("managed-policy.json"))
    ) -> Self {
        let user = decodeExternalActionSubtree(
            ExternalActionUserPolicy.self,
            key: "externalActions",
            from: configURL
        )
            ?? ExternalActionUserPolicy()
        let managed: ExternalActionManagedPolicy
        if !FileManager.default.fileExists(atPath: managedURL.path) {
            managed = .init()
        } else if let decoded = decodeExternalActionSubtree(
            ExternalActionManagedPolicy.self,
            key: "externalActions",
            from: managedURL,
            acceptRoot: true
        ) {
            managed = decoded
        } else {
            managed = .init(disableExternalActions: true, policyId: "invalid-local-managed-policy")
        }
        return Self(user: user, managed: managed)
    }

    public func evaluate(_ request: ExternalActionPolicyRequest) -> ExternalActionPolicyDecision {
        if managed.disableExternalActions {
            return decision(
                .denied, "managed_disabled", "Your organization has disabled external actions.",
                managedCaused: true
            )
        }
        guard validRequestShape(request) else {
            return decision(.denied, "invalid_request", "The external action request is incomplete or too large.")
        }
        let environment = request.environment.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["mock", "test", "live"].contains(environment) else {
            return decision(.denied, "invalid_environment", "The action environment is invalid.")
        }
        let isLive = environment == "live"
        if isLive && (!user.liveActionsEnabled || managed.forbidLiveActions) {
            return decision(
                .denied, "live_disabled", "Live external actions are disabled.",
                managedCaused: user.liveActionsEnabled && managed.forbidLiveActions
            )
        }
        let spend: ExternalActionMoney?
        switch validatedSpend(request.externalSpend, isLive: isLive) {
        case .success(let value): spend = value
        case .failure(let error):
            let managedCurrencyMismatch = error == .currencyNotAllowed
                && request.externalSpend?.currency.uppercased() == user.currency.uppercased()
            return decision(
                .denied, error.rawValue, "The external spend is outside the effective policy.",
                managedCaused: error == .managedSpendLimit || managedCurrencyMismatch
            )
        }
        let biometricRequired = isLive && (user.requireBiometricForLive || managed.requireBiometricForLive)
        let biometricPresent = ["biometric", "managed"].contains(request.authenticationAssurance)
        if biometricRequired && !biometricPresent {
            return decision(
                .approvalRequired,
                "biometric_required",
                "Confirm this live action with biometric authentication.",
                managedCaused: !user.requireBiometricForLive && managed.requireBiometricForLive
            )
        }
        if user.approvalMode == .ask || managed.forbidAutoApproval {
            return decision(
                .approvalRequired, "approval_required", "Review and approve this exact action.",
                managedCaused: user.approvalMode != .ask && managed.forbidAutoApproval
            )
        }
        if !request.adversarialReviewPassed {
            return decision(
                .approvalRequired,
                "adversarial_review_required",
                "Automatic approval requires a passing independent safety review."
            )
        }
        let autoLimit = isLive ? user.liveAutoLimitMinor : user.testAutoLimitMinor
        if let spend, spend.amountMinor > max(0, autoLimit) {
            return decision(
                .approvalRequired,
                "auto_spend_limit",
                "The action exceeds your automatic-approval limit."
            )
        }
        return ExternalActionPolicyDecision(
            schema: "burin.external_action_policy_decision.v1",
            outcome: .authorized,
            reasonCode: "adversarial_auto_authorized",
            message: "The exact action passed the effective automatic-approval policy.",
            authorizationMethod: managed.policyId == nil ? "adversarial_auto" : "managed_policy",
            authenticationAssurance: biometricPresent ? request.authenticationAssurance : "session",
            grantTtlMs: 5 * 60 * 1_000,
            maxExternalSpend: spend,
            managedPolicyId: managed.policyId,
            policyEvaluations: layerEvaluations(
                outcome: .authorized,
                reasonCode: "adversarial_auto_authorized",
                managedCaused: false
            )
        )
    }

    private func validRequestShape(_ request: ExternalActionPolicyRequest) -> Bool {
        [
            (request.intentFingerprint, 256),
            (request.provider, 128),
            (request.capability, 128),
            (request.operation, 128),
            (request.environment, 16),
            (request.authenticationAssurance, 64)
        ].allSatisfy { item in
            let (value, maximum) = item
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return !normalized.isEmpty
                && normalized.utf8.count <= maximum
                && normalized.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }
    }

    private enum SpendError: String, Error {
        case invalidSpend = "invalid_spend"
        case currencyNotAllowed = "currency_not_allowed"
        case managedSpendLimit = "managed_spend_limit"
    }

    private func validatedSpend(
        _ spend: ExternalActionMoney?,
        isLive: Bool
    ) -> Result<ExternalActionMoney?, SpendError> {
        guard let spend else { return .success(nil) }
        guard spend.amountMinor >= 0,
              spend.currency.utf8.count == 3,
              spend.currency.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return .failure(.invalidSpend)
        }
        let currency = spend.currency.uppercased()
        guard currency == user.currency.uppercased(),
              managed.currency?.uppercased() == nil || managed.currency?.uppercased() == currency else {
            return .failure(.currencyNotAllowed)
        }
        let managedLimit = isLive ? managed.maxLiveSpendMinor : managed.maxTestSpendMinor
        if let managedLimit, spend.amountMinor > max(0, managedLimit) {
            return .failure(.managedSpendLimit)
        }
        return .success(ExternalActionMoney(currency: currency, amountMinor: spend.amountMinor))
    }

    private func decision(
        _ outcome: ExternalActionPolicyOutcome,
        _ reasonCode: String,
        _ message: String,
        managedCaused: Bool = false
    ) -> ExternalActionPolicyDecision {
        ExternalActionPolicyDecision(
            schema: "burin.external_action_policy_decision.v1",
            outcome: outcome,
            reasonCode: reasonCode,
            message: message,
            authorizationMethod: "manual",
            authenticationAssurance: "none",
            grantTtlMs: 0,
            maxExternalSpend: nil,
            managedPolicyId: managed.policyId,
            policyEvaluations: layerEvaluations(
                outcome: outcome,
                reasonCode: reasonCode,
                managedCaused: managedCaused
            )
        )
    }

    private func layerEvaluations(
        outcome: ExternalActionPolicyOutcome,
        reasonCode: String,
        managedCaused: Bool
    ) -> [ExternalActionPolicyLayerEvaluation] {
        let effective: ExternalActionPolicyEvaluationOutcome
        switch outcome {
        case .authorized: effective = .allowed
        case .approvalRequired: effective = .approvalRequired
        case .denied: effective = .denied
        }
        var evaluations = [ExternalActionPolicyLayerEvaluation(
            layer: .userPolicy,
            outcome: managedCaused ? .allowed : effective,
            reasonCode: managedCaused ? "allowed" : reasonCode,
            policyId: nil
        )]
        if managedIsActive {
            evaluations.append(.init(
                layer: .managedPolicy,
                outcome: managedCaused ? effective : .allowed,
                reasonCode: managedCaused ? reasonCode : "allowed",
                policyId: managed.policyId
            ))
        }
        return evaluations
    }

    private var managedIsActive: Bool {
        managed.policyId != nil
            || managed.disableExternalActions
            || managed.forbidAutoApproval
            || managed.forbidLiveActions
            || managed.requireBiometricForLive
            || managed.maxTestSpendMinor != nil
            || managed.maxLiveSpendMinor != nil
            || managed.currency != nil
    }

}
