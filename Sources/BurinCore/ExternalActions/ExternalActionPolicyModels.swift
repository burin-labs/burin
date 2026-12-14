//
//  ExternalActionPolicyModels.swift
//  BurinCore
//
//  Typed configuration and wire projections for external-action policy.
//

import Foundation

public enum ExternalActionApprovalMode: String, Codable, Sendable {
    case ask
    case adversarialAuto = "adversarial_auto"
}

public struct ExternalActionSafetyReviewer: Codable, Equatable, Sendable {
    public var provider: String
    public var model: String

    public init(provider: String = "", model: String = "") {
        self.provider = provider
        self.model = model
    }

    private enum CodingKeys: String, CodingKey { case provider, model }

    public init(from decoder: Decoder) throws {
        try rejectUnknownExternalActionKeys(decoder, allowed: ["provider", "model"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        provider = try values.decodeIfPresent(String.self, forKey: .provider) ?? ""
        model = try values.decodeIfPresent(String.self, forKey: .model) ?? ""
    }
}

public struct ExternalActionUserPolicy: Codable, Equatable, Sendable {
    public var approvalMode: ExternalActionApprovalMode
    public var liveActionsEnabled: Bool
    public var requireBiometricForLive: Bool
    public var testAutoLimitMinor: Int64
    public var liveAutoLimitMinor: Int64
    public var currency: String
    public var safetyReviewer: ExternalActionSafetyReviewer

    public init(
        approvalMode: ExternalActionApprovalMode = .ask,
        liveActionsEnabled: Bool = false,
        requireBiometricForLive: Bool = true,
        testAutoLimitMinor: Int64 = 10_000_000,
        liveAutoLimitMinor: Int64 = 0,
        currency: String = "USD",
        safetyReviewer: ExternalActionSafetyReviewer = .init()
    ) {
        self.approvalMode = approvalMode
        self.liveActionsEnabled = liveActionsEnabled
        self.requireBiometricForLive = requireBiometricForLive
        self.testAutoLimitMinor = testAutoLimitMinor
        self.liveAutoLimitMinor = liveAutoLimitMinor
        self.currency = currency
        self.safetyReviewer = safetyReviewer
    }

    private enum CodingKeys: String, CodingKey {
        case approvalMode, liveActionsEnabled, requireBiometricForLive
        case testAutoLimitMinor, liveAutoLimitMinor, currency, safetyReviewer
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownExternalActionKeys(
            decoder,
            allowed: [
                "approvalMode", "liveActionsEnabled", "requireBiometricForLive",
                "testAutoLimitMinor", "liveAutoLimitMinor", "currency", "safetyReviewer"
            ]
        )
        let values = try decoder.container(keyedBy: CodingKeys.self)
        approvalMode = try values.decodeIfPresent(ExternalActionApprovalMode.self, forKey: .approvalMode) ?? .ask
        liveActionsEnabled = try values.decodeIfPresent(Bool.self, forKey: .liveActionsEnabled) ?? false
        requireBiometricForLive = try values.decodeIfPresent(Bool.self, forKey: .requireBiometricForLive) ?? true
        testAutoLimitMinor = try values.decodeIfPresent(Int64.self, forKey: .testAutoLimitMinor) ?? 10_000_000
        liveAutoLimitMinor = try values.decodeIfPresent(Int64.self, forKey: .liveAutoLimitMinor) ?? 0
        currency = try values.decodeIfPresent(String.self, forKey: .currency) ?? "USD"
        safetyReviewer = try values.decodeIfPresent(ExternalActionSafetyReviewer.self, forKey: .safetyReviewer) ?? .init()
    }
}

public struct ExternalActionManagedPolicy: Codable, Equatable, Sendable {
    public var disableExternalActions: Bool
    public var forbidAutoApproval: Bool
    public var forbidLiveActions: Bool
    public var requireBiometricForLive: Bool
    public var requireReauthenticationForProfile: Bool
    public var forbidAutomaticProfileDisclosure: Bool
    public var maxTestSpendMinor: Int64?
    public var maxLiveSpendMinor: Int64?
    public var currency: String?
    public var policyId: String?

    public init(
        disableExternalActions: Bool = false,
        forbidAutoApproval: Bool = false,
        forbidLiveActions: Bool = false,
        requireBiometricForLive: Bool = false,
        requireReauthenticationForProfile: Bool = false,
        forbidAutomaticProfileDisclosure: Bool = false,
        maxTestSpendMinor: Int64? = nil,
        maxLiveSpendMinor: Int64? = nil,
        currency: String? = nil,
        policyId: String? = nil
    ) {
        self.disableExternalActions = disableExternalActions
        self.forbidAutoApproval = forbidAutoApproval
        self.forbidLiveActions = forbidLiveActions
        self.requireBiometricForLive = requireBiometricForLive
        self.requireReauthenticationForProfile = requireReauthenticationForProfile
        self.forbidAutomaticProfileDisclosure = forbidAutomaticProfileDisclosure
        self.maxTestSpendMinor = maxTestSpendMinor
        self.maxLiveSpendMinor = maxLiveSpendMinor
        self.currency = currency
        self.policyId = policyId
    }

    private enum CodingKeys: String, CodingKey {
        case disableExternalActions, forbidAutoApproval, forbidLiveActions
        case requireBiometricForLive, requireReauthenticationForProfile
        case forbidAutomaticProfileDisclosure, maxTestSpendMinor, maxLiveSpendMinor, currency, policyId
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownExternalActionKeys(
            decoder,
            allowed: [
                "disableExternalActions", "forbidAutoApproval", "forbidLiveActions",
                "requireBiometricForLive", "requireReauthenticationForProfile",
                "forbidAutomaticProfileDisclosure", "maxTestSpendMinor", "maxLiveSpendMinor",
                "currency", "policyId"
            ]
        )
        let values = try decoder.container(keyedBy: CodingKeys.self)
        disableExternalActions = try values.decodeIfPresent(Bool.self, forKey: .disableExternalActions) ?? false
        forbidAutoApproval = try values.decodeIfPresent(Bool.self, forKey: .forbidAutoApproval) ?? false
        forbidLiveActions = try values.decodeIfPresent(Bool.self, forKey: .forbidLiveActions) ?? false
        requireBiometricForLive = try values.decodeIfPresent(Bool.self, forKey: .requireBiometricForLive) ?? false
        requireReauthenticationForProfile = try values.decodeIfPresent(Bool.self, forKey: .requireReauthenticationForProfile) ?? false
        forbidAutomaticProfileDisclosure = try values.decodeIfPresent(Bool.self, forKey: .forbidAutomaticProfileDisclosure) ?? false
        maxTestSpendMinor = try values.decodeIfPresent(Int64.self, forKey: .maxTestSpendMinor)
        maxLiveSpendMinor = try values.decodeIfPresent(Int64.self, forKey: .maxLiveSpendMinor)
        currency = try values.decodeIfPresent(String.self, forKey: .currency)
        policyId = try values.decodeIfPresent(String.self, forKey: .policyId)
    }
}

public struct ExternalActionMoney: Codable, Equatable, Sendable {
    public let currency: String
    public let amountMinor: Int64

    enum CodingKeys: String, SnakeCaseCodingKey { case currency, amountMinor }

    public init(currency: String, amountMinor: Int64) {
        self.currency = currency
        self.amountMinor = amountMinor
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownExternalActionKeys(decoder, allowed: ["currency", "amount_minor"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        currency = try values.decode(String.self, forKey: .currency)
        amountMinor = try values.decode(Int64.self, forKey: .amountMinor)
    }
}

public struct ExternalActionPolicyRequest: Codable, Equatable, Sendable {
    public let intentFingerprint: String
    public let provider: String
    public let capability: String
    public let operation: String
    public let environment: String
    public let externalSpend: ExternalActionMoney?
    public let adversarialReviewPassed: Bool
    public let authenticationAssurance: String

    public init(
        intentFingerprint: String,
        provider: String,
        capability: String,
        operation: String,
        environment: String,
        externalSpend: ExternalActionMoney?,
        adversarialReviewPassed: Bool,
        authenticationAssurance: String
    ) {
        self.intentFingerprint = intentFingerprint
        self.provider = provider
        self.capability = capability
        self.operation = operation
        self.environment = environment
        self.externalSpend = externalSpend
        self.adversarialReviewPassed = adversarialReviewPassed
        self.authenticationAssurance = authenticationAssurance
    }

    private enum CodingKeys: String, CodingKey {
        case intentFingerprint, provider, capability, operation, environment, externalSpend
        case adversarialReviewPassed, authenticationAssurance
    }

    public init(from decoder: Decoder) throws {
        try rejectUnknownExternalActionKeys(
            decoder,
            allowed: [
                "intentFingerprint", "provider", "capability", "operation", "environment",
                "externalSpend", "adversarialReviewPassed", "authenticationAssurance"
            ]
        )
        let values = try decoder.container(keyedBy: CodingKeys.self)
        intentFingerprint = try values.decode(String.self, forKey: .intentFingerprint)
        provider = try values.decode(String.self, forKey: .provider)
        capability = try values.decode(String.self, forKey: .capability)
        operation = try values.decode(String.self, forKey: .operation)
        environment = try values.decode(String.self, forKey: .environment)
        externalSpend = try values.decodeIfPresent(ExternalActionMoney.self, forKey: .externalSpend)
        adversarialReviewPassed = try values.decodeIfPresent(Bool.self, forKey: .adversarialReviewPassed) ?? false
        authenticationAssurance = try values.decodeIfPresent(String.self, forKey: .authenticationAssurance) ?? ""
    }
}

public enum ExternalActionPolicyOutcome: String, Codable, Sendable {
    case authorized
    case approvalRequired = "approval_required"
    case denied
}

public enum ExternalActionPolicyLayer: String, Codable, Sendable {
    case userPolicy = "user_policy"
    case managedPolicy = "managed_policy"
}

public enum ExternalActionPolicyEvaluationOutcome: String, Codable, Sendable {
    case allowed
    case denied
    case approvalRequired = "approval_required"
}

public struct ExternalActionPolicyLayerEvaluation: Codable, Equatable, Sendable {
    public let layer: ExternalActionPolicyLayer
    public let outcome: ExternalActionPolicyEvaluationOutcome
    public let reasonCode: String
    public let policyId: String?
}

public struct ExternalActionPolicyDecision: Codable, Equatable, Sendable {
    public let schema: String
    public let outcome: ExternalActionPolicyOutcome
    public let reasonCode: String
    public let message: String
    public let authorizationMethod: String
    public let authenticationAssurance: String
    public let grantTtlMs: Int64
    public let maxExternalSpend: ExternalActionMoney?
    public let managedPolicyId: String?
    public let policyEvaluations: [ExternalActionPolicyLayerEvaluation]
}
