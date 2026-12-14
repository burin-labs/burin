//
//  FirstRunGauntletContract.swift
//  BurinCore
//
//  Typed vocabulary for the first-run gauntlet: what it checks, what it can
//  conclude, and what it deliberately does not cover.
//
//  Every stage outcome carries a machine-readable cause. A gauntlet whose own
//  failure reads "unknown" would reproduce the defect class it exists to
//  catch, so `FirstRunGauntletCause` has no catch-all member.
//

import Foundation

/// The ordered stages of a first run, each named for the product moment it
/// stands in for rather than the API it happens to call.
public enum FirstRunGauntletStageID: String, Codable, Sendable, CaseIterable {
    /// A Harn runtime binary is installed and executes.
    case harnBinary = "harn_binary"
    /// The bundled Harn runtime projection is present and internally complete.
    case runtimeProjection = "runtime_projection"
    /// Host-resolved provider credentials survive projection into session grants.
    case credentialGrant = "credential_grant"
    /// An ACP session can be opened against the bundled runtime.
    case sessionNew = "session_new"
    /// A first agent turn runs and executes a tool that changes the workspace.
    case firstTurn = "first_turn"
    /// A deliberately broken run reports a named cause rather than "unknown".
    case typedFailureSurfacing = "typed_failure_surfacing"
    /// One turn against a real provider. Opt-in only: it spends money.
    case liveProviderTurn = "live_provider_turn"

    /// Stages whose failure genuinely prevents this one from meaning anything.
    ///
    /// Only real dependencies belong here. An offline turn replays the model
    /// from a fixture and calls no provider, so `credentialGrant` gates nothing
    /// downstream — treating it as a blanket precondition would hide a broken
    /// turn behind a broken keyring and report one defect where there are two.
    public var prerequisites: [FirstRunGauntletStageID] {
        switch self {
        case .harnBinary:
            return []
        case .runtimeProjection, .credentialGrant:
            return [.harnBinary]
        case .sessionNew:
            return [.harnBinary, .runtimeProjection]
        case .firstTurn, .typedFailureSurfacing:
            return [.harnBinary, .runtimeProjection, .sessionNew]
        case .liveProviderTurn:
            // The credential stage establishes either a required grant or the
            // catalog fact that the explicitly selected local route needs none.
            return [.harnBinary, .runtimeProjection, .credentialGrant, .sessionNew]
        }
    }

    /// Who actually decides this stage's verdict.
    ///
    /// Every stage delegates to something that owns the question, and which
    /// something it is drives triage: a `runtime_projection` failure is a
    /// question for Harn's validators, a `first_turn` failure is a question for
    /// the session path. Recording it in the report means a future reader does
    /// not have to open this file to learn where to look.
    public var verdictProvenance: String {
        switch self {
        case .harnBinary:
            return "HarnVMBridge.findPreferredHarnBinary + harn --version"
        case .runtimeProjection:
            return "AgentRuntimeReadiness.runPackageDoctor + runPipelineTreeCheck"
        case .credentialGrant:
            return "ProviderRegistry credential requirement + HarnProviderCredentialBroker synthetic probe and discovery"
        case .sessionNew:
            return "LightweightPipelineRunner against infra/first-run-probe"
        case .firstTurn, .liveProviderTurn:
            return "AgentPipelineRunner + CoreToolExecutor, observed via TranscriptStore and the workspace"
        case .typedFailureSurfacing:
            return "AgentPipelineRunner with an induced fault, observed via FirstRunGauntletRecorder"
        }
    }
}

/// Why a stage failed. One member per distinguishable, actionable condition.
public enum FirstRunGauntletCause: String, Codable, Sendable, CaseIterable {
    case harnBinaryNotFound = "harn_binary_not_found"
    case harnBinaryDidNotExecute = "harn_binary_did_not_execute"
    case entryPipelineUnresolved = "entry_pipeline_unresolved"
    case bundledRuntimeMissing = "bundled_runtime_missing"
    case runtimePackageStagingFailed = "runtime_package_staging_failed"
    case providerCatalogInitializationFailed = "provider_catalog_initialization_failed"
    case materializedPackagesTorn = "materialized_packages_torn"
    case pipelineTreeTorn = "pipeline_tree_torn"
    case credentialProjectionFailed = "credential_projection_failed"
    case credentialsDiscoveredButNoneGranted = "credentials_discovered_but_none_granted"
    /// A credential source the operator named (`--env-file`) exists but could
    /// not be read. Reading past it to a lower tier would resolve some other
    /// provider's key in silence, so the stage stops here (bc#7623).
    case credentialSourceUnreadable = "credential_source_unreadable"
    /// The live turn's provider holds no grant from the credential stage, so
    /// the turn would either fail on auth or narrow to whatever key the shell
    /// happened to export. Terminal before any paid call (bc#7623).
    case liveProviderCredentialNotGranted = "live_provider_credential_not_granted"
    case workspaceUntrusted = "workspace_untrusted"
    case sessionNewFailed = "session_new_failed"
    case turnFailed = "turn_failed"
    case turnDidNotFinish = "turn_did_not_finish"
    case pipelineInputNotDelivered = "pipeline_input_not_delivered"
    case completionDecisionNotObserved = "completion_decision_not_observed"
    case turnProducedNoToolCall = "turn_produced_no_tool_call"
    case turnToolCallHadNoEffect = "turn_tool_call_had_no_effect"
    /// The IDE's bundled runtime did not resolve, so the turn would run on a
    /// different host than the one people use.
    case ideRuntimeUnresolved = "ide_runtime_unresolved"
    /// The turn's ordinary build command never produced its file: the host
    /// could not start a plain shell command (#11554).
    case ordinaryCommandDidNotRun = "ordinary_command_did_not_run"
    case failureCauseUntyped = "failure_cause_untyped"
    case failureCauseAbsent = "failure_cause_absent"
    case gauntletSetupFailed = "gauntlet_setup_failed"
    case liveProviderUnavailable = "live_provider_unavailable"
    case liveTurnProducedNoReply = "live_turn_produced_no_reply"
    case liveTurnDidNotFinish = "live_turn_did_not_finish"
    /// The fault a stage deliberately introduced never happened, so whatever
    /// the stage observed afterwards was measuring a healthy run.
    case inducedFaultDidNotFire = "induced_fault_did_not_fire"
    case hostCapabilitySurfaceMissing = "host_capability_surface_missing"
    /// The process-wide trust store bound to a path outside the scratch home,
    /// so the turn stages would measure the operator's real Burin state.
    case scratchHomeNotIsolated = "scratch_home_not_isolated"
    /// A validator ran but produced no verdict this surface can read — a Harn
    /// version skew, an unreadable report, or a failure class the owning
    /// classifier does not claim. The projection is unverified, which for a
    /// preflight is a failure and not a pass. `AgentRuntimeReadiness` maps the
    /// same verdict to `.ok`, because a pre-turn gate must fail open where a
    /// preflight must fail loud.
    case validatorVerdictUnreadable = "validator_verdict_unreadable"

    /// The gauntlet's name for a failure the pre-turn readiness gate also
    /// reports.
    ///
    /// This is the coupling, and it is the compiler's job rather than a
    /// comment's. The switch is exhaustive over `ReadinessCause`, so adding a
    /// case there fails this build until someone decides what the preflight
    /// calls it — which is exactly the review that a hand-copied raw value
    /// skipped when `ReadinessCause` shipped claiming a coupling it did not
    /// have.
    ///
    /// Returning nil is a real answer, not a gap: `modelSupplyUnavailable`
    /// asks whether the selected model has a supply, which no offline stage
    /// asks and no offline stage can answer. `workspaceTrustNotGranted` asks
    /// whether a person granted capabilities to one IDE path; the gauntlet's
    /// hermetic workspace is trusted by construction and has no user decision
    /// to inspect.
    public init?(readinessCause: ReadinessCause) {
        switch readinessCause {
        case .materializedPackagesTorn:
            self = .materializedPackagesTorn
        case .pipelineTreeTorn:
            self = .pipelineTreeTorn
        case .entryPipelineUnresolved:
            self = .entryPipelineUnresolved
        case .agentRuntimeNotInstalled:
            self = .bundledRuntimeMissing
        case .modelSupplyUnavailable, .workspaceTrustNotGranted, .providerCatalogUnavailable:
            return nil
        }
    }
}

/// Why a stage did not run. A skip is never counted as a pass: the summary
/// reports the three states separately so a gate cannot read green over a
/// stage that never executed.
public enum FirstRunGauntletSkipReason: String, Codable, Sendable {
    /// System credential access is off for this process — `BURIN_SKIP_KEYCHAIN`,
    /// the cross-surface hermetic-run contract, or an xctest host — which makes
    /// credential projection intentionally return nothing.
    case keychainDisabledByContract = "keychain_disabled_by_contract"
    /// No provider credential was discoverable through the tiers this surface
    /// can reach, so there was nothing to project.
    case noCredentialDiscoverable = "no_credential_discoverable"
    /// An earlier stage failed and this stage's precondition never held.
    case precedingStageFailed = "preceding_stage_failed"
    /// An earlier stage was itself skipped, so this stage's precondition was
    /// never established either way. Kept distinct from `precedingStageFailed`:
    /// a skip upstream is not evidence that anything is broken, and reporting
    /// it as a failure would accuse a healthy run.
    case precedingStageSkipped = "preceding_stage_skipped"
    /// The stage runs only when explicitly requested (the live-provider smoke).
    case notRequested = "not_requested"

    /// Why a stage with unmet prerequisites did not run.
    ///
    /// One failed prerequisite is enough to call the whole thing a failure —
    /// the stage would not have run even if the others were clean. Only when
    /// every unmet prerequisite was itself skipped is this a skip cascade,
    /// which is not evidence that anything is broken.
    public static func forUnmetPrerequisites(
        _ statuses: [FirstRunGauntletStatus]
    ) -> FirstRunGauntletSkipReason {
        statuses.contains(.failed) ? .precedingStageFailed : .precedingStageSkipped
    }
}

public enum FirstRunGauntletStatus: String, Codable, Sendable {
    case passed
    case failed
    case skipped
}

/// One stage's outcome.
///
/// `facts` carries machine-readable detail for triage. It holds provider and
/// variable NAMES and counts only; a credential value never reaches it.
public struct FirstRunGauntletStageResult: Codable, Sendable {
    public let id: FirstRunGauntletStageID
    public let status: FirstRunGauntletStatus
    public let cause: FirstRunGauntletCause?
    public let skipReason: FirstRunGauntletSkipReason?
    public let detail: String
    public let durationSeconds: Double
    public let facts: [String: String]
    /// What produced this verdict, so triage does not have to re-derive it from
    /// the source months later. Stored rather than computed because it travels
    /// in the JSON summary, which is the only artifact CI keeps.
    public let provenance: String

    public init(
        id: FirstRunGauntletStageID,
        status: FirstRunGauntletStatus,
        cause: FirstRunGauntletCause? = nil,
        skipReason: FirstRunGauntletSkipReason? = nil,
        detail: String,
        durationSeconds: Double,
        facts: [String: String] = [:]
    ) {
        self.id = id
        self.status = status
        self.cause = cause
        self.skipReason = skipReason
        self.detail = detail
        self.durationSeconds = durationSeconds
        self.facts = facts
        self.provenance = id.verdictProvenance
    }

    /// The one-line human form. Leads with the verdict, then the stage, then
    /// the named cause — never a bare exception string.
    public var humanLine: String {
        let verdict: String
        switch status {
        case .passed: verdict = "PASS"
        case .failed: verdict = "FAIL"
        case .skipped: verdict = "SKIP"
        }
        let reason = cause?.rawValue ?? skipReason?.rawValue
        let reasonSuffix = reason.map { " [\($0)]" } ?? ""
        return "\(verdict) \(id.rawValue)\(reasonSuffix) — \(detail)"
    }
}

/// What this gauntlet can and cannot conclude, declared in its own output so a
/// reader never has to infer coverage from the absence of a failure.
public struct FirstRunGauntletCoverage: Codable, Sendable {
    /// Credential-resolution tiers this surface reaches.
    public let coveredCredentialTiers: [String]
    /// Credential-resolution tiers it cannot reach.
    public let uncoveredCredentialTiers: [String]
    /// Product surfaces this gauntlet does not exercise at all.
    public let outOfScopeSurfaces: [String]

    public init(
        coveredCredentialTiers: [String],
        uncoveredCredentialTiers: [String],
        outOfScopeSurfaces: [String]
    ) {
        self.coveredCredentialTiers = coveredCredentialTiers
        self.uncoveredCredentialTiers = uncoveredCredentialTiers
        self.outOfScopeSurfaces = outOfScopeSurfaces
    }

    /// The coverage this executable actually has today.
    ///
    /// The durable-store tier is unreachable from any executable target:
    /// `BurinCredentialClient` lives in the macOS app target, and SwiftPM
    /// forbids depending on an executable target. File-tier search now
    /// lives in `BurinCore.CredentialPrecedence`, so the gauntlet executes
    /// it instead of declaring it uncovered.
    public static let current = FirstRunGauntletCoverage(
        coveredCredentialTiers: [
            "process_environment",
            "explicit_env_file",
            "project_dotenv",
            "dotenv_candidate_search",
            "harn_secret_projection"
        ],
        uncoveredCredentialTiers: [
            "native_durable_store (BurinApp BurinCredentialClient/Keychain)"
        ],
        outOfScopeSurfaces: [
            "menu contents and command palette",
            "approval sheets and permission prompts",
            "Agent-first toggle and composer chrome",
            "onboarding wizard presentation",
            "settings key-status indicators"
        ]
    )
}

/// The full machine-readable result. Emitted as one JSON line.
public struct FirstRunGauntletReport: Codable, Sendable {
    public static let currentSchemaVersion = 1

    public let gauntlet: String
    public let schemaVersion: Int
    public let mode: String
    public let harnVersion: String?
    public let projectRoot: String
    public let stages: [FirstRunGauntletStageResult]
    /// Stages that actually ran. A gate asserts this against the expected
    /// count so an exit-0 that executed nothing cannot read as success.
    public let stagesExecuted: Int
    public let stagesPassed: Int
    public let stagesFailed: Int
    public let stagesSkipped: Int
    public let firstFailure: FirstRunGauntletStageID?
    public let firstFailureCause: FirstRunGauntletCause?
    public let exitCode: Int32
    public let coverage: FirstRunGauntletCoverage
    public let durationSeconds: Double

    public init(
        mode: String,
        harnVersion: String?,
        projectRoot: String,
        stages: [FirstRunGauntletStageResult],
        coverage: FirstRunGauntletCoverage,
        durationSeconds: Double
    ) {
        self.gauntlet = "first-run"
        self.schemaVersion = Self.currentSchemaVersion
        self.mode = mode
        self.harnVersion = harnVersion
        self.projectRoot = projectRoot
        self.stages = stages
        self.stagesExecuted = stages.filter { $0.status != .skipped }.count
        self.stagesPassed = stages.filter { $0.status == .passed }.count
        self.stagesFailed = stages.filter { $0.status == .failed }.count
        self.stagesSkipped = stages.filter { $0.status == .skipped }.count
        let failure = stages.first { $0.status == .failed }
        self.firstFailure = failure?.id
        self.firstFailureCause = failure?.cause
        self.exitCode = Self.exitCode(forFirstFailure: failure?.id)
        self.coverage = coverage
        self.durationSeconds = durationSeconds
    }

    /// Exit codes identify the stage, not merely failure: CI can say which
    /// product moment broke without parsing output. All stages passing or
    /// skipping is 0; the stage at index N failing is 10 + N.
    public static func exitCode(forFirstFailure stage: FirstRunGauntletStageID?) -> Int32 {
        guard let stage,
              let index = FirstRunGauntletStageID.allCases.firstIndex(of: stage) else {
            return 0
        }
        return Int32(10 + index)
    }

    public func jsonLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let line = String(bytes: try encoder.encode(self), encoding: .utf8) else {
            throw FirstRunGauntletReportError.notEncodable
        }
        return line
    }
}

public enum FirstRunGauntletReportError: Error, LocalizedError {
    case notEncodable

    public var errorDescription: String? {
        "the gauntlet report could not be encoded as UTF-8 JSON"
    }
}
