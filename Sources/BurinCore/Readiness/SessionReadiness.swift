//
//  SessionReadiness.swift
//  BurinCore
//
//  The typed vocabulary for preconditions a session needs before its first
//  turn, and the evaluator that reports them.
//

import Foundation

/// A precondition the product can name to the user.
///
/// Every initialization step a turn depends on is lazy, which makes the first
/// turn the integration test for all of them. A readiness check moves one such
/// step to a deterministic moment — project open, or the instant before a turn
/// starts — so the user learns about a fixable problem without spending a turn
/// discovering it.
public enum ReadinessCheckID: String, Sendable, CaseIterable, Codable {
    /// Project-local capabilities are enabled only after the user trusts the
    /// folder. An untrusted folder remains usable for read-only work.
    case workspaceTrust
    /// Burin's bundled Harn runtime package tree matches the manifest it was
    /// built from, and every locked package is intact.
    case agentRuntime
    /// The vendored provider catalog decoded and produced at least one model.
    case providerCatalog
    /// The selected model has a usable supply: a local provider or a provider
    /// credential.
    case modelAccess
}

/// Why a check needs attention, as a stable key.
///
/// Named for the failure rather than for the validator that found it, so a
/// consumer can branch on the cause without reading prose. The headless
/// first-run gauntlet reports its stages by these raw values, which is why they
/// are snake_case wire tokens and why renaming one is a breaking change.
///
/// That shared vocabulary is enforced, not merely intended:
/// `ReadinessCauseVocabularyTests` fails if a token here stops matching the
/// `FirstRunGauntletCause` that denotes the same failure. The two surfaces
/// deliberately reach opposite verdicts on the same evidence — this gate must
/// fail open, the preflight must fail loud — but they must not disagree about
/// what to call it.
public enum ReadinessCause: String, Sendable, Equatable, Codable, CaseIterable {
    /// A locked package's materialized content does not match what the lock
    /// resolved, or the lock does not realize the manifest.
    case materializedPackagesTorn = "materialized_packages_torn"
    /// The shipped pipeline tree is missing a module that something imports.
    case pipelineTreeTorn = "pipeline_tree_torn"
    /// The entry pipeline every first turn resolves to is itself absent.
    ///
    /// Kept distinct from `pipelineTreeTorn`, which means the tree exists and
    /// an import inside it resolves to nothing. Both have the same user remedy,
    /// but they are different findings, and a consumer that branches on the
    /// cause should not have to guess which one it is looking at.
    case entryPipelineUnresolved = "entry_pipeline_unresolved"
    /// This build carries no agent runtime at all.
    case agentRuntimeNotInstalled = "agent_runtime_not_installed"
    /// The bundled provider catalog is missing, unreadable, or malformed.
    case providerCatalogUnavailable = "provider_catalog_unavailable"
    /// The selected model has no key, subscription, or local server behind it.
    case modelSupplyUnavailable = "model_supply_unavailable"
    /// The folder is open, but the user has not granted project-local
    /// capabilities such as workspace permission rules.
    case workspaceTrustNotGranted = "workspace_trust_not_granted"
}

/// A readiness concern and its remedy, said once in product vocabulary.
///
/// The outcome decides whether the concern blocks a turn or merely asks for
/// attention. Keeping the content independent from severity lets a visible
/// prompt and the readiness report project the same wording.
public enum ReadinessAction: Sendable, Equatable {
    case selectModel(provider: String, modelID: String, configuredProviders: [String])
    case openSample
}

public struct ReadinessConcern: Sendable, Equatable {
    /// The stable key for what went wrong. Consumers branch on this; the two
    /// string fields below are for people.
    public let cause: ReadinessCause
    /// One sentence naming what is not ready.
    public let summary: String
    /// One concrete step that fixes it.
    public let remedy: String
    /// The owning subsystem's own wording, for the trace surface only. Never
    /// rendered in primary UI — it carries tool names, codes, and paths.
    public let diagnostic: String?
    public let action: ReadinessAction?

    public init(
        cause: ReadinessCause,
        summary: String,
        remedy: String,
        diagnostic: String? = nil,
        action: ReadinessAction? = nil
    ) {
        self.cause = cause
        self.summary = summary
        self.remedy = remedy
        self.diagnostic = diagnostic
        self.action = action
    }

    /// The single line primary UI presents for this concern.
    public var message: String { "\(summary) \(remedy)" }
}

/// Source-compatible name for a concern severe enough to block a turn.
public typealias ReadinessBlocker = ReadinessConcern

/// The result of one check. `ok` and `selfHealed` both mean a turn can start.
public enum ReadinessOutcome: Sendable, Equatable {
    case ok
    /// The check found a problem and repaired it. The note is product
    /// vocabulary describing what changed, so a silent repair stays visible.
    case selfHealed(note: String)
    /// The user should make a decision, but a read-only turn may proceed.
    case advisory(ReadinessConcern)
    case blocked(ReadinessBlocker)

    public var concern: ReadinessConcern? {
        switch self {
        case .advisory(let concern), .blocked(let concern):
            return concern
        case .ok, .selfHealed:
            return nil
        }
    }

    public var advisory: ReadinessConcern? {
        guard case .advisory(let concern) = self else { return nil }
        return concern
    }

    public var blocker: ReadinessBlocker? {
        guard case .blocked(let blocker) = self else { return nil }
        return blocker
    }

    public var allowsTurn: Bool { blocker == nil }
}

public struct ReadinessFinding: Sendable, Equatable, Identifiable {
    public let check: ReadinessCheckID
    public let outcome: ReadinessOutcome

    public init(check: ReadinessCheckID, outcome: ReadinessOutcome) {
        self.check = check
        self.outcome = outcome
    }

    public var id: ReadinessCheckID { check }
}

/// Everything the readiness surface and the turn gate read.
public struct ReadinessReport: Sendable, Equatable {
    public let findings: [ReadinessFinding]

    public init(findings: [ReadinessFinding]) {
        self.findings = findings
    }

    public static let ready = ReadinessReport(findings: [])

    public var blockers: [ReadinessFinding] {
        findings.filter { $0.outcome.blocker != nil }
    }

    public var advisories: [ReadinessFinding] {
        findings.filter { $0.outcome.advisory != nil }
    }

    public var isReady: Bool { blockers.isEmpty }

    /// What the turn gate presents when it refuses to start.
    ///
    /// Reports the first blocker rather than concatenating all of them: a user
    /// fixes one setup problem at a time, and the readiness surface lists the
    /// rest.
    public var blockingFailure: HarnTurnFailure? {
        blockers.first?.outcome.blocker.map {
            HarnTurnFailure(message: $0.message, remedies: $0.cause == .modelSupplyUnavailable ? [.otherModel] : [])
        }
    }

    public var blockingMessage: String? { blockingFailure?.message }
}

/// One precondition, evaluated on demand.
public protocol ReadinessCheck: Sendable {
    var id: ReadinessCheckID { get }
    func evaluate() async -> ReadinessOutcome
}

/// Evaluates a set of checks into one report.
///
/// Checks run concurrently and the report is ordered by `ReadinessCheckID`'s
/// declaration order, so the surface does not reshuffle between evaluations.
public struct SessionReadiness: Sendable {
    private let checks: [any ReadinessCheck]

    public init(checks: [any ReadinessCheck]) {
        self.checks = checks
    }

    public func evaluate() async -> ReadinessReport {
        let checks = self.checks
        var outcomes: [ReadinessCheckID: ReadinessOutcome] = [:]
        await withTaskGroup(of: (ReadinessCheckID, ReadinessOutcome).self) { group in
            for check in checks {
                group.addTask { (check.id, await check.evaluate()) }
            }
            for await (id, outcome) in group {
                outcomes[id] = outcome
            }
        }
        let ordered = ReadinessCheckID.allCases.compactMap { id in
            outcomes[id].map { ReadinessFinding(check: id, outcome: $0) }
        }
        return ReadinessReport(findings: ordered)
    }
}
