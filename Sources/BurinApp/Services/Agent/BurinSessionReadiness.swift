//
//  BurinSessionReadiness.swift
//  BurinApp
//
//  The IDE's owner of session readiness: which checks run, when they run, and
//  what the surfaces read.
//

import Foundation
import Combine
import BurinCore

/// Evaluates the preconditions a turn depends on at deterministic moments, so
/// the user does not discover them by spending a turn.
///
/// Nothing is special about the first turn except that every initialization
/// step is lazy, which makes it the integration test for all of them. This
/// moves the deterministic ones — is the agent runtime intact, does the
/// selected model have a supply — to project open, and re-checks them
/// immediately before a turn starts so a fix made in between is picked up.
@MainActor
final class BurinSessionReadiness: ObservableObject {
    static let shared = BurinSessionReadiness(changeEvents: liveAccessChanges)

    private static var liveAccessChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany(
            NotificationCenter.default.publisher(for: .modelChanged).map { _ in () }.eraseToAnyPublisher(),
            SecretsManager.shared.objectWillChange.eraseToAnyPublisher()
        ).eraseToAnyPublisher()
    }

    /// What the readiness surface renders. Empty until the first evaluation.
    @Published private(set) var report: ReadinessReport = .ready
    /// True while an evaluation is in flight, so the surface can stay quiet
    /// rather than flash "ready" before the first result lands.
    @Published private(set) var hasEvaluated = false

    private let readinessOverride: SessionReadiness?
    private let defaultChecks: [any ReadinessCheck]?
    private let workspaceTrustStore: WorkspaceTrustStore
    private(set) var projectRoot: String?
    private var modelSource: HarnLLMEnvironment.ModelSource = .liveProvider
    private var refreshRevision = 0
    private var changeSubscription: AnyCancellable?
    private static let logger = BurinLogger(subsystem: "com.burin.app", category: "readiness")

    init(
        readiness: SessionReadiness? = nil,
        defaultChecks: [any ReadinessCheck]? = nil,
        workspaceTrustStore: WorkspaceTrustStore = .shared,
        changeEvents: AnyPublisher<Void, Never>? = nil
    ) {
        self.readinessOverride = readiness
        self.defaultChecks = defaultChecks
        self.workspaceTrustStore = workspaceTrustStore
        if let changeEvents {
            changeSubscription = changeEvents
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.refresh(modelSource: self.modelSource)
                }
            }
        }
    }

    /// Evaluate and publish. Called at project open and whenever a setting that
    /// feeds a check changes.
    ///
    /// A concern's `diagnostic` is logged rather than presented: it carries the
    /// owning subsystem's own wording, which is what a support case needs and
    /// what primary UI must not show.
    @discardableResult
    func refresh(
        projectRoot: String? = nil,
        modelSource: HarnLLMEnvironment.ModelSource = .liveProvider,
        resolvedModelRoute: HarnLLMEnvironment.Route? = nil,
        localObservation: OllamaPreflight.ObservedRoute? = nil
    ) async -> ReadinessReport {
        self.modelSource = modelSource
        refreshRevision += 1
        let revision = refreshRevision
        if let projectRoot {
            self.projectRoot = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        }
        let activeRoot = self.projectRoot
        var checks = (defaultChecks ?? [
            ProviderCatalogReadiness(),
            AgentRuntimeReadiness.shared,
            ModelAccessReadiness(projectRoot: activeRoot, routeProjection: {
                resolvedModelRoute ?? HarnLLMEnvironment.route(projectRoot: activeRoot)
            }, localObservation: localObservation)
        ]).filter {
            modelSource.requiresLiveProvider || $0.id != .modelAccess
        }
        if let activeRoot = self.projectRoot {
            checks.append(
                WorkspaceTrustReadiness(projectRoot: activeRoot, store: workspaceTrustStore)
            )
        }
        let readiness = readinessOverride ?? SessionReadiness(checks: checks)
        let evaluated = await readiness.evaluate()
        guard revision == refreshRevision else { return evaluated }
        for finding in evaluated.findings {
            guard let concern = finding.outcome.concern else { continue }
            Self.logger.warning(
                "\(finding.check.rawValue) needs attention: \(concern.summary) "
                    + "[\(concern.diagnostic ?? "no diagnostic")]"
            )
        }
        report = evaluated
        hasEvaluated = true
        return evaluated
    }

    /// The pre-turn gate. Returns the failure to present instead of starting a
    /// turn, or nil when the turn may proceed.
    ///
    /// Re-evaluates rather than reading the published report: the user may have
    /// fixed the blocker since project open, and telling them to fix something
    /// they already fixed is its own defect.
    func blockingFailure(
        projectRoot: String? = nil,
        modelSource: HarnLLMEnvironment.ModelSource = .liveProvider,
        resolvedModelRoute: HarnLLMEnvironment.Route? = nil,
        localObservation: OllamaPreflight.ObservedRoute? = nil
    ) async -> HarnTurnFailure? {
        await refresh(projectRoot: projectRoot, modelSource: modelSource, resolvedModelRoute: resolvedModelRoute,
                      localObservation: localObservation).blockingFailure
    }
}
