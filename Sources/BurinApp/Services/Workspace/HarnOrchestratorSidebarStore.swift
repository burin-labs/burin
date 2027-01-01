//
//  HarnOrchestratorSidebarStore.swift
//  burin
//
//  Project-scoped sidebar state for local Harn orchestrator inspection.
//  This file owns observable state, lifecycle (init/deinit/configure),
//  refresh coordination, replay routing, HITL + handoff submission, and
//  workflow-notification fan-out. Per-domain helpers live in adjacent
//  `HarnOrchestratorSidebarStore+*.swift` extensions.
//

import BurinCore
import Foundation
import os
import LSPClient

let harnSidebarLogger = Logger(subsystem: "com.burin.code", category: "HarnSidebar")
let minimumJSONCLIVersion = HarnSemanticVersion(major: 0, minor: 7, patch: 22)
let trustRecordDisplayLimit = 500

private let defaultHarnBinaryResolver: @Sendable (String) -> String? = { projectRoot in
    let extraEnvironment = HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot)
    return HarnVMBridge.findHarnBinary(
        config: HarnVMConfig(extraEnvironment: extraEnvironment)
    )
}

private let defaultHarnCommandEnvironment: @Sendable (String) -> [String: String] = { projectRoot in
    var environment = ProcessInfo.processInfo.environment
    for (key, value) in HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot) {
        environment[key] = value
    }
    return environment
}

private let defaultSQLiteBinaryResolver: @Sendable () -> String? = {
    let candidates = [
        "/usr/bin/sqlite3",
        "/opt/homebrew/bin/sqlite3",
        "/opt/local/bin/sqlite3"
    ]
    for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
        return candidate
    }
    return nil
}

private let defaultHarnHealthProbe: @Sendable (String?) async -> Bool = { bind in
    guard let bind, let url = URL(string: "http://\(bind)/healthz") else { return false }
    var request = URLRequest(url: url)
    request.timeoutInterval = 1.0
    do {
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    } catch {
        return false
    }
}

private let defaultHarnCommandRunner: @Sendable (
    String,
    [String],
    String,
    [String: String]
) async -> HarnSidebarCommandResult = { binaryPath, arguments, projectRoot, environment in
    let result = await BoundedCLIProcessRunner.run(
        binaryPath: binaryPath,
        arguments: arguments,
        projectRoot: projectRoot,
        environment: environment
    )
    return HarnSidebarCommandResult(output: result.output, exitCode: result.exitCode)
}

@MainActor
final class HarnOrchestratorSidebarStore: ObservableObject {
    typealias BinaryResolver = @Sendable (String) -> String?
    typealias EnvironmentProvider = @Sendable (String) -> [String: String]
    typealias FileExists = @Sendable (String) -> Bool
    typealias CommandRunner = @Sendable (String, [String], String, [String: String]) async -> HarnSidebarCommandResult
    typealias HealthProbe = @Sendable (String?) async -> Bool
    typealias SQLiteBinaryResolver = @Sendable () -> String?
    typealias ReviewerProvider = @Sendable () -> String?

    @Published var runtimeState: HarnOrchestratorRuntimeState = .unresolved
    @Published private(set) var isRefreshing = false
    @Published private(set) var triggers: [HarnTriggerSummary] = []
    @Published private(set) var runs: [HarnDispatchRun] = []
    @Published var dlqEntries: [HarnDlqEntry] = []
    @Published private(set) var strandedEnvelopes: [HarnStrandedEnvelope] = []
    @Published private(set) var workerQueues: [HarnWorkerQueueSummary] = []
    @Published var workflowNotifications: [WorkflowNotificationPayload] = []
    @Published var trustRecords: [TrustRecordSummary] = []
    @Published var connectorRecoveryRows: [ConnectorRecoveryRow] = []
    @Published var connectorRecoveryError: String?
    @Published var evidenceByTraceID: [String: HarnExecutionEvidenceRecord] = [:]
    @Published var spanStateByEventID: [String: RunSpanLoadState] = [:]
    @Published var spanCacheGeneration = 0
    @Published private(set) var triggerTimelineState: TriggerTimelineLoadState = .idle
    @Published private(set) var triggerTimelineRemoteSegments: [String: RemoteTimelineFetchStatus] = [:]
    @Published var hitlRequests: [HitlRequestSummary] = []
    @Published var respondingHitlRequestIDs: Set<String> = []
    @Published var handoffRequests: [HandoffRequestSummary] = []
    @Published var lastError: String?

    @Published var selectedTriggerID: String?
    @Published var selectedRunID: String?
    @Published var selectedDlqEntryID: String?
    @Published var selectedTrustRecordID: String?
    @Published var dlqMultiSelection: Set<String> = []
    @Published var dlqFilterTrigger: String?
    @Published var dlqFilterProvider: String?
    @Published var dlqFilterErrorClass: String?
    @Published var dlqFilterTimeWindow: HarnDlqFilter.TimeWindow = .all

    var dlqFilter: HarnDlqFilter {
        HarnDlqFilter(
            trigger: dlqFilterTrigger,
            provider: dlqFilterProvider,
            errorClass: dlqFilterErrorClass,
            timeWindow: dlqFilterTimeWindow
        )
    }

    let trustsFolder: @Sendable (String) -> Bool
    /// Harn for commands that read the folder's own `harn.toml`: none until the
    /// folder is trusted.
    let binaryResolver: BinaryResolver
    /// Harn for Burin's own scripts, which work in any folder. The assistant's
    /// questions are answered through one.
    let installedHarn: BinaryResolver
    let environmentProvider: EnvironmentProvider
    let fileExists: FileExists
    let commandRunner: CommandRunner
    private let healthProbe: HealthProbe
    let sqliteBinaryResolver: SQLiteBinaryResolver
    let reviewerProvider: ReviewerProvider
    let notificationManager: NotificationManager

    var projectRoot: String?
    var startedOrchestrator: (process: Process, projectRoot: String)?
    var cliOutputMode: HarnCLIOutputMode = .unresolved
    var didEmitLegacyFallbackWarning = false
    var hitlRequestsByID: [String: HitlRequestSummary] = [:]
    var handoffEventsByID: [String: HandoffEventEntry] = [:]
    var handoffActionsByID: [String: PersonaHandoffActionRecord] = [:]
    var emittedWorkflowNotificationIDs: Set<String> = []
    var dismissedWorkflowNotificationIDs: Set<String> = []
    // `nonisolated(unsafe)`: written only on the main actor; also read in
    // `deinit`, which has exclusive access to the dying instance.
    private nonisolated(unsafe) var hitlRequestObserver: NSObjectProtocol?
    private nonisolated(unsafe) var handoffObserver: NSObjectProtocol?
    var handoffActionStore: PersonaHandoffActionStore?
    let hitlClient = HarnHitlMCPClient()
    private let triggerTimelineStreamer: HarnTriggerTimelineStreamer
    private var triggerTimelineStateObserver: Task<Void, Never>?
    private var triggerTimelineRemoteObserver: Task<Void, Never>?
    let dlqSpikeDetector: HarnDlqSpikeDetector
    var dlqSpikeAlertedAt: Date?

    init(
        binaryResolver: @escaping BinaryResolver = defaultHarnBinaryResolver,
        trustsFolder: @escaping @Sendable (String) -> Bool = WorkspaceTrustStore.shared.allowsProjectPrograms(in:),
        environmentProvider: @escaping EnvironmentProvider = defaultHarnCommandEnvironment,
        fileExists: @escaping FileExists = { FileManager.default.fileExists(atPath: $0) },
        commandRunner: @escaping CommandRunner = defaultHarnCommandRunner,
        healthProbe: @escaping HealthProbe = defaultHarnHealthProbe,
        sqliteBinaryResolver: @escaping SQLiteBinaryResolver = defaultSQLiteBinaryResolver,
        reviewerProvider: @escaping ReviewerProvider = { defaultHitlReviewerProvider() },
        notificationManager: NotificationManager? = nil,
        triggerTimelineStreamer: HarnTriggerTimelineStreamer? = nil,
        dlqSpikeDetector: HarnDlqSpikeDetector = .default
    ) {
        self.trustsFolder = trustsFolder
        self.installedHarn = binaryResolver
        self.binaryResolver = { trustsFolder($0) ? binaryResolver($0) : nil }
        self.environmentProvider = environmentProvider
        self.fileExists = fileExists
        self.commandRunner = commandRunner
        self.healthProbe = healthProbe
        self.sqliteBinaryResolver = sqliteBinaryResolver
        self.reviewerProvider = reviewerProvider
        self.notificationManager = notificationManager ?? .shared
        self.triggerTimelineStreamer = triggerTimelineStreamer
            ?? HarnTriggerTimelineStreamer(commandRunner: commandRunner)
        self.dlqSpikeDetector = dlqSpikeDetector
        self.hitlRequestObserver = NotificationCenter.default.addObserver(
            forName: .hitlRequestArrived,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Extract the Sendable payload before hopping to the main actor so
            // the non-Sendable `Notification` never crosses the boundary.
            let root = notification.userInfo?[HitlNotificationUserInfoKey.projectRoot] as? String
            let request = notification.userInfo?[HitlNotificationUserInfoKey.request] as? HitlRequestSummary
            Task { @MainActor [weak self] in
                self?.handleIncomingHitlRequest(projectRoot: root, request: request)
            }
        }
        self.handoffObserver = NotificationCenter.default.addObserver(
            forName: .personaHandoffArrived,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Extract the Sendable payload before hopping to the main actor so
            // the non-Sendable `Notification` never crosses the boundary.
            let root = notification.userInfo?[PersonaHandoffNotificationUserInfoKey.projectRoot] as? String
            let event = notification.userInfo?[PersonaHandoffNotificationUserInfoKey.event] as? HandoffEventEntry
            Task { @MainActor [weak self] in
                self?.handleIncomingHandoffEvent(projectRoot: root, event: event)
            }
        }
        bindTriggerTimelineStreamer()
    }

    // Plain (nonisolated) deinit on purpose: an `isolated`-annotated deinit aborts on
    // pre-macOS-26 Swift runtimes when the last release happens in a
    // synchronous context (swiftlang/swift#85663). Everything here is
    // thread-safe: observer removal, the Sendable HITL client, and Task
    // cancellation.
    deinit {
        if let hitlRequestObserver {
            NotificationCenter.default.removeObserver(hitlRequestObserver)
        }
        if let handoffObserver {
            NotificationCenter.default.removeObserver(handoffObserver)
        }
        hitlClient.invalidate()
        triggerTimelineStateObserver?.cancel()
        triggerTimelineRemoteObserver?.cancel()
    }

    private func bindTriggerTimelineStreamer() {
        triggerTimelineStateObserver?.cancel()
        triggerTimelineRemoteObserver?.cancel()
        let streamer = triggerTimelineStreamer
        triggerTimelineStateObserver = Task { [weak self] in
            for await state in streamer.$state.values {
                guard let self else { return }
                self.triggerTimelineState = state
            }
        }
        triggerTimelineRemoteObserver = Task { [weak self] in
            for await segments in streamer.$remoteSegments.values {
                guard let self else { return }
                self.triggerTimelineRemoteSegments = segments
            }
        }
    }

    func startTriggerTimeline(for run: HarnDispatchRun) {
        guard let projectRoot else { return }
        guard let binaryPath = binaryResolver(projectRoot) else { return }
        guard let scriptPath = triggerTimelineScriptPath() else {
            triggerTimelineState = .failed(
                message: "Trigger timeline helper script is missing from the app bundle."
            )
            return
        }
        triggerTimelineStreamer.subscribe(
            eventID: run.eventId,
            binaryPath: binaryPath,
            scriptPath: scriptPath,
            projectRoot: projectRoot,
            environment: environmentProvider(projectRoot)
        )
    }

    func stopTriggerTimeline() {
        triggerTimelineStreamer.cancel()
    }

    private func triggerTimelineScriptPath() -> String? {
        BurinAppResources.bundle
            .url(forResource: "trigger-timeline", withExtension: "harn", subdirectory: "harn-scripts")?
            .path
    }

    var selectedTrigger: HarnTriggerSummary? {
        guard let selectedTriggerID else { return nil }
        return triggers.first(where: { $0.id == selectedTriggerID })
    }

    var selectedRun: HarnDispatchRun? {
        guard let selectedRunID else { return nil }
        return runs.first(where: { $0.id == selectedRunID })
    }

    var selectedDlqEntry: HarnDlqEntry? {
        guard let selectedDlqEntryID else { return nil }
        return dlqEntries.first(where: { $0.id == selectedDlqEntryID })
    }

    var filteredDlqEntries: [HarnDlqEntry] {
        dlqFilter.apply(to: dlqEntries)
    }

    /// Counts of every error class present in the unfiltered DLQ snapshot.
    /// Used by the summary stacked-bar card so the chip layout doesn't shift
    /// while the user toggles filters.
    var dlqCountsByErrorClass: [HarnDlqErrorClassCount] {
        let groups = Dictionary(grouping: dlqEntries, by: \.errorClass).mapValues(\.count)
        let known: [HarnDlqErrorClassCount] = HarnDlqErrorClassifier.displayOrder.compactMap { key in
            guard let count = groups[key] else { return nil }
            return HarnDlqErrorClassCount(errorClass: key, count: count)
        }
        let extra: [HarnDlqErrorClassCount] = groups
            .filter { !HarnDlqErrorClassifier.displayOrder.contains($0.key) }
            .sorted { $0.value > $1.value }
            .map { HarnDlqErrorClassCount(errorClass: $0.key, count: $0.value) }
        return known + extra
    }

    var dlqAvailableTriggers: [String] {
        Array(Set(dlqEntries.map(\.triggerId))).sorted()
    }

    var dlqAvailableProviders: [String] {
        Array(Set(dlqEntries.map(\.provider))).sorted()
    }

    var dlqAvailableErrorClasses: [String] {
        let present = Set(dlqEntries.map(\.errorClass))
        return HarnDlqErrorClassifier.displayOrder.filter { present.contains($0) }
            + present.subtracting(HarnDlqErrorClassifier.displayOrder).sorted()
    }

    func resetDlqFilter() {
        dlqFilterTrigger = nil
        dlqFilterProvider = nil
        dlqFilterErrorClass = nil
        dlqFilterTimeWindow = .all
    }

    var selectedTrustRecord: TrustRecordSummary? {
        guard let selectedTrustRecordID else { return nil }
        return trustRecords.first(where: { $0.id == selectedTrustRecordID })
    }

    var selectedRunSpanState: RunSpanLoadState {
        guard let selectedRun else { return .idle }
        return spanStateByEventID[selectedRun.eventId] ?? .idle
    }

    var selectedRunSpans: [SpanSummary] {
        guard
            let selectedRun,
            let traceID = selectedRun.traceID,
            let evidence = evidenceByTraceID[traceID]
        else {
            return []
        }
        return evidence.traceSpans.map(SpanSummary.init)
    }

    var selectedRunEvidence: HarnExecutionEvidenceRecord? {
        guard let traceID = selectedRun?.traceID else { return nil }
        return evidenceByTraceID[traceID]
    }

    var pendingHandoffCount: Int {
        handoffRequests.filter(\.status.isOpen).count
    }

    func configure(projectRoot: String?) {
        guard self.projectRoot != projectRoot else { return }
        self.projectRoot = projectRoot
        runtimeState = .unresolved
        lastError = nil
        triggers = []
        runs = []
        dlqEntries = []
        strandedEnvelopes = []
        workerQueues = []
        workflowNotifications = []
        trustRecords = []
        connectorRecoveryRows = []
        connectorRecoveryError = nil
        clearSpanCache()
        hitlRequests = []
        respondingHitlRequestIDs = []
        handoffRequests = []
        selectedTriggerID = nil
        selectedRunID = nil
        selectedDlqEntryID = nil
        selectedTrustRecordID = nil
        cliOutputMode = .unresolved
        didEmitLegacyFallbackWarning = false
        hitlRequestsByID = [:]
        handoffEventsByID = [:]
        handoffActionStore = projectRoot.map(PersonaHandoffActionStore.init(projectRoot:))
        handoffActionsByID = handoffActionStore?.latestByHandoffID() ?? [:]
        emittedWorkflowNotificationIDs = []
        dismissedWorkflowNotificationIDs = []
        dlqMultiSelection = []
        resetDlqFilter()
        dlqSpikeAlertedAt = nil
        hitlClient.invalidate()
        stopTriggerTimeline()
    }

    func refresh() async {
        guard !isRefreshing else { return }
        guard let projectRoot else {
            runtimeState = .unresolved
            return
        }

        guard fileExists(manifestPath(projectRoot: projectRoot)) else {
            resetUnavailableState(message: "No harn.toml found in this workspace.", clearError: true)
            return
        }

        guard let binaryPath = binaryResolver(projectRoot) else {
            resetUnavailableState(message: noHarnMessage(in: projectRoot), clearError: true)
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }
        clearSpanCache()

        let environment = environmentProvider(projectRoot)
        let outputMode = await ensureCLIOutputMode(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )

        guard let inspectResult = await loadInspectResult(
            mode: outputMode,
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        ) else {
            return
        }

        let isRunning = await healthProbe(inspectResult.bind)
        runtimeState = isRunning
            ? .running(bind: inspectResult.bind ?? "unknown")
            : .notRunning(bind: inspectResult.bind)
        let flowControlApproximations = await loadFlowControlApproximations(
            for: inspectResult.triggers,
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )
        lastError = nil
        triggers = inspectResult.triggers.map { trigger in
            trigger.withMergedFlowControl(flowControlApproximations[trigger.id])
        }
        if inspectResult.providesRuns || runs.isEmpty {
            runs = inspectResult.runs
        }
        reconcileSelection(selectedID: &selectedTriggerID, availableIDs: triggers.map(\.id))
        reconcileSelection(selectedID: &selectedRunID, availableIDs: runs.map(\.id))

        let queueResult = await loadQueueResult(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )
        strandedEnvelopes = queueResult?.strandedEnvelopes ?? []
        workerQueues = queueResult?.workerQueues ?? []

        guard let dlqResult = await loadDLQResult(
            mode: outputMode,
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        ) else {
            return
        }

        dlqEntries = dlqResult.entries
        reconcileSelection(selectedID: &selectedDlqEntryID, availableIDs: dlqEntries.map(\.id))
        dlqMultiSelection = dlqMultiSelection.intersection(dlqEntries.map(\.id))
        refreshWorkflowNotifications(publishNew: true)
        evaluateDlqSpike()

        await refreshTrust(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )
        await refreshConnectorRecovery(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )
    }

    func startOrchestrator() async {
        guard let projectRoot, ProjectPrograms.mayRun(in: projectRoot) else { return }
        guard let binaryPath = binaryResolver(projectRoot) else {
            runtimeState = .unavailable(message: noHarnMessage(in: projectRoot))
            return
        }

        let configPath = manifestPath(projectRoot: projectRoot)
        guard fileExists(configPath) else {
            runtimeState = .unavailable(message: String(localized: "No harn.toml found in this workspace."))
            return
        }

        let stateDir = stateDirectory(projectRoot: projectRoot)
        let logPath = (stateDir as NSString).appendingPathComponent("burin-orchestrator.log")
        do {
            try FileManager.default.createDirectory(
                atPath: stateDir,
                withIntermediateDirectories: true,
                attributes: nil
            )
            if !FileManager.default.fileExists(atPath: logPath) {
                _ = FileManager.default.createFile(atPath: logPath, contents: nil)
            }
            let logHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
            try logHandle.seekToEnd()

            let process = Process()
            process.executableURL = URL(fileURLWithPath: binaryPath)
            process.arguments = [
                "orchestrator", "serve",
                "--config", configPath,
                "--state-dir", stateDir,
                "--bind", "127.0.0.1:0",
                // Less than the wait before Burin ends it, so it can stop its own programs first.
                "--shutdown-timeout", "4"
            ]
            process.currentDirectoryURL = URL(fileURLWithPath: projectRoot)
            process.environment = environmentProvider(projectRoot)
            process.standardOutput = logHandle
            process.standardError = logHandle
            try ChildProcessLaunch.launch(process)
            ProcessSignalSupport.isolateInOwnProcessGroup(pid: process.processIdentifier)

            startedOrchestrator = (process, projectRoot)
            runtimeState = .starting
            lastError = nil

            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                await refresh()
                if case .running = runtimeState {
                    return
                }
            }
        } catch {
            let message = String(localized: "Failed to start orchestrator: \(error.localizedDescription)")
            runtimeState = .unavailable(message: message)
            lastError = message
        }
    }

    func replay(eventID: String) async {
        guard let projectRoot else { return }
        guard let binaryPath = binaryResolver(projectRoot) else {
            runtimeState = .unavailable(message: noHarnMessage(in: projectRoot))
            return
        }

        let environment = environmentProvider(projectRoot)
        let outputMode = await ensureCLIOutputMode(
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        )

        guard let replayResult = await loadReplayResult(
            eventID: eventID,
            mode: outputMode,
            binaryPath: binaryPath,
            projectRoot: projectRoot,
            environment: environment
        ) else {
            return
        }

        if let error = replayResult.error, replayResult.status == "failed" {
            lastError = error
            return
        }

        lastError = nil
        let replayRun = replayResult.asRun
        upsertRun(replayRun)
        await refresh()
        if !runs.contains(where: { $0.replayOfEventId == eventID }) {
            upsertRun(replayRun)
        }
        refreshWorkflowNotifications(publishNew: false)
    }

    private func upsertRun(_ run: HarnDispatchRun) {
        if let index = runs.firstIndex(where: { $0.id == run.id || $0.eventId == run.eventId }) {
            let previousRun = runs[index]
            runs[index] = run
            if !isTerminalRun(previousRun), isTerminalRun(run) {
                invalidateSpanCache(for: previousRun)
            }
        } else {
            runs.insert(run, at: 0)
        }
        reconcileSelection(selectedID: &selectedRunID, availableIDs: runs.map(\.id))
    }

    func resetUnavailableState(message: String, clearError: Bool) {
        runtimeState = .unavailable(message: message)
        triggers = []
        runs = []
        dlqEntries = []
        strandedEnvelopes = []
        workerQueues = []
        workflowNotifications = []
        trustRecords = []
        connectorRecoveryRows = []
        connectorRecoveryError = nil
        selectedTriggerID = nil
        selectedRunID = nil
        selectedDlqEntryID = nil
        selectedTrustRecordID = nil
        clearSpanCache()
        lastError = clearError ? nil : message
    }

    nonisolated private static func defaultHitlReviewerProvider() -> String? {
        let environment = ProcessInfo.processInfo.environment
        let candidates = [
            environment["BURIN_HITL_REVIEWER"],
            environment["GIT_AUTHOR_NAME"],
            environment["USER"],
            NSUserName()
        ]
        return candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}

extension HarnOrchestratorSidebarStore {
    func reconcileSelection(selectedID: inout String?, availableIDs: [String]) {
        if let selectedID, availableIDs.contains(selectedID) {
            return
        }
        selectedID = availableIDs.first
    }
}

#if DEBUG
extension HarnOrchestratorSidebarStore {
    func applyTestState(
        runtimeState: HarnOrchestratorRuntimeState,
        triggers: [HarnTriggerSummary] = [],
        runs: [HarnDispatchRun] = [],
        dlqEntries: [HarnDlqEntry] = [],
        strandedEnvelopes: [HarnStrandedEnvelope] = [],
        workerQueues: [HarnWorkerQueueSummary] = [],
        selectedTriggerID: String? = nil,
        selectedRunID: String? = nil,
        selectedDlqEntryID: String? = nil,
        trustRecords: [TrustRecordSummary] = [],
        selectedTrustRecordID: String? = nil,
        lastError: String? = nil
    ) {
        self.runtimeState = runtimeState
        self.triggers = triggers
        self.runs = runs
        self.dlqEntries = dlqEntries
        self.strandedEnvelopes = strandedEnvelopes
        self.workerQueues = workerQueues
        self.trustRecords = trustRecords
        self.selectedTriggerID = selectedTriggerID
        self.selectedRunID = selectedRunID
        self.selectedDlqEntryID = selectedDlqEntryID
        self.selectedTrustRecordID = selectedTrustRecordID
        self.lastError = lastError
    }
}
#endif
