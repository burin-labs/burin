//
//  BackgroundTaskStore.swift
//  burin
//
//  Normalizes delegated worker updates plus persisted child run projections
//  into a first-class task model for the IDE sidebar.
//

import BurinCore
import Foundation

/// IDE-facing worker status. Wraps the canonical `HarnWorkerStatus`
/// wire enum so the sidebar can render a fallback "unknown" bucket when
/// a status string drops outside Harn's published vocabulary
/// (e.g. supervisor-internal states like `draining`).
///
/// Sidebar rendering only cares about four buckets:
/// `running`/`completed`/`failed`/`cancelled`. The richer transient
/// lifecycle states Harn emits (`progressed`, `awaiting_input`) all
/// fold into "running" because the user just sees the worker as still
/// in flight.
enum BackgroundTaskStatus: Equatable {
    case running
    case completed
    case failed
    case cancelled
    case unknown

    init(rawStatus: String?) {
        self = Self.bucket(for: HarnWorkerStatus(wireValue: rawStatus))
    }

    init(_ status: HarnWorkerStatus?) {
        self = Self.bucket(for: status)
    }

    private static func bucket(for status: HarnWorkerStatus?) -> BackgroundTaskStatus {
        guard let status else { return .unknown }
        switch status {
        case .running, .progressed, .awaitingInput, .suspended:
            return .running
        case .completed:
            return .completed
        case .failed:
            return .failed
        case .stopped, .cancelled:
            return .cancelled
        }
    }

    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        case .running, .unknown:
            return false
        }
    }
}

typealias BackgroundTaskArtifactLink = WorkerArtifact

struct BackgroundTaskEvent: Identifiable, Equatable {
    let id: UUID
    let timestamp: Date?
    let status: BackgroundTaskStatus
    let label: String
    let detail: String?

    init(
        timestamp: Date?,
        status: BackgroundTaskStatus,
        label: String,
        detail: String? = nil
    ) {
        self.id = UUID()
        self.timestamp = timestamp
        self.status = status
        self.label = label
        self.detail = detail
    }
}

struct BackgroundTaskSnapshot: Identifiable, Equatable {
    let id: String
    var workerName: String
    var task: String
    var status: BackgroundTaskStatus
    var script: String?
    var artifactCount: Int?
    var hasTranscript: Bool
    var childRunId: String?
    var childRunPath: String?
    var snapshotPath: String?
    var parentWorkerID: String?
    var parentStageID: String?
    var errorText: String?
    var createdAt: Date?
    var startedAt: Date?
    var awaitingStartedAt: Date?
    var finishedAt: Date?
    var firstObservedAt: Date?
    var lastObservedAt: Date?
    var resultSummary: String?
    var visibleText: String?
    var artifacts: [BackgroundTaskArtifactLink]
    var events: [BackgroundTaskEvent]
    var childTaskIDs: [String]
    var directives: [WorkerDirective] = []
    var pendingCancel: Bool = false

    /// Nil when the run record carries no time at all, so nothing shows a made-up age.
    var latestTimestamp: Date? {
        finishedAt ?? lastObservedAt ?? startedAt ?? createdAt ?? firstObservedAt
    }

    var elapsed: TimeInterval? {
        let start = startedAt ?? createdAt ?? firstObservedAt ?? lastObservedAt
        let end = finishedAt ?? lastObservedAt ?? Date()
        guard let start else { return nil }
        return max(0, end.timeIntervalSince(start))
    }

    var summaryText: String {
        let visible = visibleText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !visible.isEmpty {
            return visible
        }
        let summary = resultSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !summary.isEmpty {
            return summary
        }
        return task
    }

    var isActive: Bool {
        status == .running
    }

    /// True when the user can request cancellation of the worker. We treat
    /// running workers as cancellable; cancellation already in flight (a
    /// `.cancel` sentinel was written) disables the control to avoid spamming.
    var canCancel: Bool {
        status == .running && !pendingCancel
    }

    /// True when the worker has produced enough context to be resumed with a
    /// follow-up instruction. Terminal workers with persisted Harn run paths
    /// qualify; running workers are addressed via
    /// the parent loop's existing input flow.
    var isResumable: Bool {
        status.isTerminal && (childRunPath != nil || hasTranscript)
    }

    /// Retask spins out a related child task. We allow it whenever there is
    /// enough lineage context to anchor the new task — the same gate as
    /// resumability today, but kept as its own derivation so the rule can
    /// evolve independently.
    var canRetask: Bool {
        isResumable
    }
}

@MainActor
final class BackgroundTaskStore: ObservableObject {
    @Published private(set) var tasks: [BackgroundTaskSnapshot] = []
    @Published var selectedTaskID: String?

    private var childRunDetailsByPath: [String: ChildRunDetail] = [:]
    private var notifiedTerminalTaskIDs: Set<String> = []
    private var directiveStore: WorkerDirectiveStore?
    private(set) var projectRoot: String = ""

    var selectedTask: BackgroundTaskSnapshot? {
        guard let selectedTaskID else { return tasks.first }
        return tasks.first(where: { $0.id == selectedTaskID }) ?? tasks.first
    }

    var activeTaskCount: Int {
        tasks.filter(\.isActive).count
    }

    var terminalFailureCount: Int {
        tasks.filter { $0.status == .failed || $0.status == .cancelled }.count
    }

    func configure(projectRoot: String) {
        self.projectRoot = projectRoot
        if projectRoot.isEmpty {
            directiveStore = nil
        } else {
            directiveStore = WorkerDirectiveStore(projectRoot: projectRoot)
        }
        // Re-decorate any existing tasks with directive history.
        tasks = tasks.map { task in
            decorateWithDirectives(task)
        }
    }

    func clear() {
        tasks = []
        selectedTaskID = nil
        childRunDetailsByPath.removeAll()
        notifiedTerminalTaskIDs.removeAll()
    }

    func refreshLive(
        trace: PipelineTrace?,
        runRecordPath: String?,
        projectRoot: String
    ) {
        if self.projectRoot != projectRoot {
            configure(projectRoot: projectRoot)
        }
        let previousStatuses = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0.status) })
        let nextTasks = Self.buildSnapshots(
            trace: trace,
            runRecordPath: runRecordPath,
            projectRoot: projectRoot,
            childRunDetailsByPath: &childRunDetailsByPath
        )
        publish(nextTasks.map(decorateWithDirectives))
        emitTerminalNotifications(previousStatuses: previousStatuses, tasks: tasks)
    }

    func restore(
        trace: PipelineTrace?,
        runRecordPath: String?,
        projectRoot: String
    ) {
        if self.projectRoot != projectRoot {
            configure(projectRoot: projectRoot)
        }
        let nextTasks = Self.buildSnapshots(
            trace: trace,
            runRecordPath: runRecordPath,
            projectRoot: projectRoot,
            childRunDetailsByPath: &childRunDetailsByPath
        )
        publish(nextTasks.map(decorateWithDirectives))
        notifiedTerminalTaskIDs.formUnion(
            tasks.filter { $0.status.isTerminal }.map(\.id)
        )
    }

    func selectTask(id: String) {
        selectedTaskID = id
    }

    // MARK: - Lifecycle controls

    /// Request cancellation of a running worker. The pending cancel is
    /// recorded in the directive log and a sentinel file is written so
    /// pipelines can stop at their next safe checkpoint. We optimistically
    /// flip the local snapshot to `.cancelled` so the user's intent is
    /// honored visually even before the pipeline acknowledges.
    @discardableResult
    func cancelTask(id: String, reason: String? = nil) -> WorkerDirective? {
        guard let task = tasks.first(where: { $0.id == id }) else { return nil }
        guard task.canCancel else { return nil }

        let directive = recordDirective(workerId: id, kind: .cancel, instruction: reason)
        applyOptimisticCancellation(taskId: id, directive: directive)
        NotificationCenter.default.post(
            name: .workerControlIntent,
            object: nil,
            userInfo: WorkerControlIntent(
                workerId: id,
                workerName: task.workerName,
                originalTask: task.task,
                summary: task.summaryText,
                kind: .cancel,
                instruction: reason
            ).asUserInfo
        )
        return directive
    }

    /// Resume a terminal worker with a follow-up instruction. The directive
    /// is persisted, then a structured intent is broadcast for the
    /// `ConversationManager` to materialize as an agent send.
    @discardableResult
    func requestContinue(id: String, instruction: String) -> WorkerDirective? {
        guard let task = tasks.first(where: { $0.id == id }) else { return nil }
        guard task.isResumable else { return nil }
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let directive = recordDirective(workerId: id, kind: .continue, instruction: trimmed)
        NotificationCenter.default.post(
            name: .workerControlIntent,
            object: nil,
            userInfo: WorkerControlIntent(
                workerId: id,
                workerName: task.workerName,
                originalTask: task.task,
                summary: task.summaryText,
                kind: .continue,
                instruction: trimmed
            ).asUserInfo
        )
        return directive
    }

    /// Spin out a related child task seeded with the given instruction and
    /// the source worker's context. The directive is persisted on the parent
    /// so the lineage stays auditable.
    @discardableResult
    func requestRetask(id: String, instruction: String) -> WorkerDirective? {
        guard let task = tasks.first(where: { $0.id == id }) else { return nil }
        guard task.canRetask else { return nil }
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let directive = recordDirective(workerId: id, kind: .retask, instruction: trimmed)
        NotificationCenter.default.post(
            name: .workerControlIntent,
            object: nil,
            userInfo: WorkerControlIntent(
                workerId: id,
                workerName: task.workerName,
                originalTask: task.task,
                summary: task.summaryText,
                kind: .retask,
                instruction: trimmed
            ).asUserInfo
        )
        return directive
    }

    func directives(for workerId: String) -> [WorkerDirective] {
        directiveStore?.directives(for: workerId) ?? []
    }

    // MARK: - Internal helpers

    private func recordDirective(
        workerId: String,
        kind: WorkerDirectiveKind,
        instruction: String?
    ) -> WorkerDirective? {
        let directive = WorkerDirective(workerId: workerId, kind: kind, instruction: instruction)
        let persisted = directiveStore?.append(directive) ?? directive
        guard let index = tasks.firstIndex(where: { $0.id == workerId }) else { return persisted }
        tasks[index].directives.append(persisted)
        return persisted
    }

    private func applyOptimisticCancellation(taskId: String, directive: WorkerDirective?) {
        guard let index = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        var task = tasks[index]
        let timestamp = directive?.issuedAt ?? Date()
        task.pendingCancel = true
        task.status = .cancelled
        task.finishedAt = task.finishedAt ?? timestamp
        task.lastObservedAt = max(task.lastObservedAt ?? timestamp, timestamp)
        task.events.append(
            BackgroundTaskEvent(
                timestamp: timestamp,
                status: .cancelled,
                label: "Cancellation requested",
                detail: directive?.instruction
            )
        )
        tasks[index] = task

        if !notifiedTerminalTaskIDs.contains(taskId) {
            NotificationManager.shared.addNotification(
                .info("\(task.workerName) cancellation requested",
                      detail: directive?.instruction ?? task.summaryText)
            )
            notifiedTerminalTaskIDs.insert(taskId)
        }
    }

    private func decorateWithDirectives(_ task: BackgroundTaskSnapshot) -> BackgroundTaskSnapshot {
        var next = task
        next.directives = directiveStore?.directives(for: task.id) ?? []
        next.pendingCancel = directiveStore?.hasCancelMarker(for: task.id) ?? false
        if next.pendingCancel && next.status == .running {
            next.status = .cancelled
        }
        return next
    }

    private func publish(_ nextTasks: [BackgroundTaskSnapshot]) {
        tasks = nextTasks
        if let selectedTaskID, nextTasks.contains(where: { $0.id == selectedTaskID }) {
            return
        }
        self.selectedTaskID = nextTasks.first?.id
    }

    private func emitTerminalNotifications(
        previousStatuses: [String: BackgroundTaskStatus],
        tasks: [BackgroundTaskSnapshot]
    ) {
        for task in tasks {
            guard task.status.isTerminal else { continue }
            guard previousStatuses[task.id] != task.status else { continue }
            guard !notifiedTerminalTaskIDs.contains(task.id) else { continue }

            let detail = task.errorText ?? detailText(for: task)
            switch task.status {
            case .completed:
                NotificationManager.shared.addNotification(
                    .success("\(task.workerName) completed", detail: detail)
                )
            case .failed:
                NotificationManager.shared.addNotification(
                    .error("\(task.workerName) failed", detail: detail)
                )
            case .cancelled:
                NotificationManager.shared.addNotification(
                    .info("\(task.workerName) cancelled", detail: detail)
                )
            case .running, .unknown:
                break
            }

            notifiedTerminalTaskIDs.insert(task.id)
        }
    }

    private func detailText(for task: BackgroundTaskSnapshot) -> String? {
        let summary = task.summaryText
        return summary == task.task ? nil : summary
    }
}

private struct PersistedWorkerLineage {
    let workerId: String
    let workerName: String
    let task: String
    let status: BackgroundTaskStatus
    let parentStageID: String?
    let childRunId: String?
    let childRunPath: String?
    let snapshotPath: String?
}

private struct ChildRunDetail {
    let status: BackgroundTaskStatus
    let summary: String?
    let visibleText: String?
    let artifacts: [BackgroundTaskArtifactLink]
}

private extension BackgroundTaskStore {
    static func buildSnapshots(
        trace: PipelineTrace?,
        runRecordPath: String?,
        projectRoot: String,
        childRunDetailsByPath: inout [String: ChildRunDetail]
    ) -> [BackgroundTaskSnapshot] {
        var tasksByID: [String: BackgroundTaskSnapshot] = [:]
        var discoveredOrder: [String] = []

        loadPersistedSnapshots(
            runRecordPath: runRecordPath,
            projectRoot: projectRoot,
            childRunDetailsByPath: &childRunDetailsByPath,
            tasksByID: &tasksByID,
            discoveredOrder: &discoveredOrder
        )
        mergeTraceUpdates(
            trace: trace,
            projectRoot: projectRoot,
            childRunDetailsByPath: &childRunDetailsByPath,
            tasksByID: &tasksByID,
            discoveredOrder: &discoveredOrder
        )
        linkChildTasks(tasksByID: &tasksByID, discoveredOrder: discoveredOrder)
        return sortedSnapshots(tasksByID: tasksByID, discoveredOrder: discoveredOrder)
    }

    static func loadPersistedSnapshots(
        runRecordPath: String?,
        projectRoot: String,
        childRunDetailsByPath: inout [String: ChildRunDetail],
        tasksByID: inout [String: BackgroundTaskSnapshot],
        discoveredOrder: inout [String]
    ) {
        guard let runRecordPath = resolvedPath(runRecordPath, relativeTo: projectRoot) else { return }
        for persistedWorker in persistedWorkers(from: runRecordPath, projectRoot: projectRoot) {
            tasksByID[persistedWorker.workerId] = snapshot(
                from: persistedWorker,
                projectRoot: projectRoot,
                childRunDetailsByPath: &childRunDetailsByPath
            )
            discoveredOrder.append(persistedWorker.workerId)
        }
    }

    static func mergeTraceUpdates(
        trace: PipelineTrace?,
        projectRoot: String,
        childRunDetailsByPath: inout [String: ChildRunDetail],
        tasksByID: inout [String: BackgroundTaskSnapshot],
        discoveredOrder: inout [String]
    ) {
        guard let trace else { return }
        for update in trace.workerUpdates {
            if tasksByID[update.workerId] == nil {
                discoveredOrder.append(update.workerId)
            }
            tasksByID[update.workerId] = snapshot(
                byApplying: update,
                to: tasksByID[update.workerId],
                projectRoot: projectRoot,
                childRunDetailsByPath: &childRunDetailsByPath
            )
        }
    }

    static func snapshot(
        from persistedWorker: PersistedWorkerLineage,
        projectRoot: String,
        childRunDetailsByPath: inout [String: ChildRunDetail]
    ) -> BackgroundTaskSnapshot {
        let detail = persistedWorker.childRunPath.flatMap {
            childRunDetail(path: $0, projectRoot: projectRoot, cache: &childRunDetailsByPath)
        }
        var task = BackgroundTaskSnapshot(
            id: persistedWorker.workerId,
            workerName: persistedWorker.workerName,
            task: persistedWorker.task,
            status: detail?.status ?? persistedWorker.status,
            script: nil,
            artifactCount: detail?.artifacts.count,
            hasTranscript: detail?.summary != nil || detail?.visibleText != nil,
            childRunId: persistedWorker.childRunId,
            childRunPath: persistedWorker.childRunPath,
            snapshotPath: persistedWorker.snapshotPath,
            parentWorkerID: nil,
            parentStageID: persistedWorker.parentStageID,
            errorText: nil,
            createdAt: nil,
            startedAt: nil,
            awaitingStartedAt: nil,
            finishedAt: nil,
            firstObservedAt: nil,
            lastObservedAt: nil,
            resultSummary: detail?.summary,
            visibleText: detail?.visibleText,
            artifacts: detail?.artifacts ?? [],
            events: [],
            childTaskIDs: []
        )
        appendPersistedTerminalEvent(to: &task)
        return task
    }

    static func snapshot(
        byApplying update: PipelineTrace.WorkerUpdate,
        to existingTask: BackgroundTaskSnapshot?,
        projectRoot: String,
        childRunDetailsByPath: inout [String: ChildRunDetail]
    ) -> BackgroundTaskSnapshot {
        var task = existingTask ?? initialSnapshot(from: update, projectRoot: projectRoot)
        updateSnapshot(&task, with: update, projectRoot: projectRoot)
        appendLiveEvent(to: &task, update: update)
        mergeChildRunDetail(
            into: &task,
            projectRoot: projectRoot,
            childRunDetailsByPath: &childRunDetailsByPath
        )
        return task
    }

    static func initialSnapshot(
        from update: PipelineTrace.WorkerUpdate,
        projectRoot: String
    ) -> BackgroundTaskSnapshot {
        BackgroundTaskSnapshot(
            id: update.workerId,
            workerName: update.workerName,
            task: stringValue(in: update.metadata, key: "task") ?? update.workerName,
            status: BackgroundTaskStatus(rawStatus: update.status),
            script: update.script,
            artifactCount: update.artifactCount,
            hasTranscript: update.hasTranscript ?? false,
            childRunId: update.childRunId,
            childRunPath: resolvedPath(update.childRunPath, relativeTo: projectRoot),
            snapshotPath: resolvedPath(
                stringValue(in: update.metadata, key: "snapshot_path"),
                relativeTo: projectRoot
            ),
            parentWorkerID: stringValue(in: update.metadata, key: "parent_worker_id"),
            parentStageID: stringValue(in: update.metadata, key: "parent_stage_id"),
            errorText: stringValue(in: update.metadata, key: "error"),
            createdAt: parsedDate(stringValue(in: update.metadata, key: "created_at")),
            startedAt: parsedDate(stringValue(in: update.metadata, key: "started_at")),
            awaitingStartedAt: parsedDate(stringValue(in: update.metadata, key: "awaiting_started_at")),
            finishedAt: parsedDate(stringValue(in: update.metadata, key: "finished_at")),
            firstObservedAt: update.timestamp,
            lastObservedAt: update.timestamp,
            resultSummary: nil,
            visibleText: nil,
            artifacts: [],
            events: [],
            childTaskIDs: []
        )
    }

    static func updateSnapshot(
        _ task: inout BackgroundTaskSnapshot,
        with update: PipelineTrace.WorkerUpdate,
        projectRoot: String
    ) {
        task.workerName = update.workerName
        task.task = stringValue(in: update.metadata, key: "task") ?? task.task
        task.status = BackgroundTaskStatus(rawStatus: update.status)
        task.script = update.script ?? task.script
        task.artifactCount = update.artifactCount ?? task.artifactCount
        task.hasTranscript = update.hasTranscript ?? task.hasTranscript
        task.childRunId = update.childRunId ?? task.childRunId
        task.childRunPath = resolvedPath(update.childRunPath, relativeTo: projectRoot) ?? task.childRunPath
        task.snapshotPath = resolvedPath(
            stringValue(in: update.metadata, key: "snapshot_path"),
            relativeTo: projectRoot
        ) ?? task.snapshotPath
        task.parentWorkerID = stringValue(in: update.metadata, key: "parent_worker_id") ?? task.parentWorkerID
        task.parentStageID = stringValue(in: update.metadata, key: "parent_stage_id") ?? task.parentStageID
        task.errorText = stringValue(in: update.metadata, key: "error") ?? task.errorText
        task.createdAt = parsedDate(stringValue(in: update.metadata, key: "created_at")) ?? task.createdAt
        task.startedAt = parsedDate(stringValue(in: update.metadata, key: "started_at")) ?? task.startedAt
        task.awaitingStartedAt = parsedDate(stringValue(in: update.metadata, key: "awaiting_started_at")) ?? task.awaitingStartedAt
        task.finishedAt = parsedDate(stringValue(in: update.metadata, key: "finished_at")) ?? task.finishedAt
        task.firstObservedAt = minDate(task.firstObservedAt, update.timestamp)
        task.lastObservedAt = maxDate(task.lastObservedAt, update.timestamp)
    }

    static func appendLiveEvent(
        to task: inout BackgroundTaskSnapshot,
        update: PipelineTrace.WorkerUpdate
    ) {
        task.events.append(
            BackgroundTaskEvent(
                timestamp: update.timestamp,
                status: task.status,
                label: eventLabel(for: task.status),
                detail: eventDetail(for: update)
            )
        )
    }

    static func mergeChildRunDetail(
        into task: inout BackgroundTaskSnapshot,
        projectRoot: String,
        childRunDetailsByPath: inout [String: ChildRunDetail]
    ) {
        guard let childRunPath = task.childRunPath else { return }
        guard let detail = childRunDetail(
            path: childRunPath,
            projectRoot: projectRoot,
            cache: &childRunDetailsByPath
        ) else { return }
        task.status = detail.status == .unknown ? task.status : detail.status
        task.resultSummary = detail.summary ?? task.resultSummary
        task.visibleText = detail.visibleText ?? task.visibleText
        task.artifacts = detail.artifacts
        if task.artifactCount == nil {
            task.artifactCount = detail.artifacts.count
        }
    }

    static func appendPersistedTerminalEvent(to task: inout BackgroundTaskSnapshot) {
        guard task.status.isTerminal else { return }
        task.events.append(
            BackgroundTaskEvent(
                timestamp: task.latestTimestamp,
                status: task.status,
                label: terminalEventLabel(for: task.status),
                detail: sanitizedVisibleText(task.resultSummary)
            )
        )
    }

    static func linkChildTasks(
        tasksByID: inout [String: BackgroundTaskSnapshot],
        discoveredOrder: [String]
    ) {
        for taskID in discoveredOrder {
            guard let parentID = tasksByID[taskID]?.parentWorkerID else { continue }
            guard var parent = tasksByID[parentID] else { continue }
            if !parent.childTaskIDs.contains(taskID) {
                parent.childTaskIDs.append(taskID)
                parent.childTaskIDs.sort()
                tasksByID[parentID] = parent
            }
        }
    }

    static func sortedSnapshots(
        tasksByID: [String: BackgroundTaskSnapshot],
        discoveredOrder: [String]
    ) -> [BackgroundTaskSnapshot] {
        discoveredOrder
            .compactMap { tasksByID[$0] }
            .sorted {
                if $0.latestTimestamp == $1.latestTimestamp {
                    return $0.workerName.localizedCaseInsensitiveCompare($1.workerName) == .orderedAscending
                }
                return ($0.latestTimestamp ?? .distantPast) > ($1.latestTimestamp ?? .distantPast)
            }
    }

    static func persistedWorkers(
        from runRecordPath: String,
        projectRoot: String
    ) -> [PersistedWorkerLineage] {
        guard let view = HarnSessionInspector.runView(path: runRecordPath, projectRoot: projectRoot) else {
            return []
        }
        return view.run.childRuns.compactMap { child in
            let workerId = child.workerId.nilIfEmpty ?? child.runId
            guard let workerId else { return nil }
            return PersistedWorkerLineage(
                workerId: workerId,
                workerName: child.workerName.nilIfEmpty ?? workerId,
                task: child.task.nilIfEmpty ?? child.workerName.nilIfEmpty ?? workerId,
                status: BackgroundTaskStatus(rawStatus: child.status),
                parentStageID: nil,
                childRunId: child.runId,
                childRunPath: resolvedPath(child.runPath, relativeTo: projectRoot),
                snapshotPath: nil
            )
        }
    }

    static func childRunDetail(
        path: String,
        projectRoot: String,
        cache: inout [String: ChildRunDetail]
    ) -> ChildRunDetail? {
        let resolvedPath = resolvedPath(path, relativeTo: projectRoot) ?? path
        if let cached = cache[resolvedPath] {
            return cached
        }
        guard let view = HarnSessionInspector.runView(path: resolvedPath, projectRoot: projectRoot) else { return nil }
        let metadata = HarnSessionInspector.metadata(from: view, persistedPath: resolvedPath)
        let artifacts = view.artifacts.enumerated().map { index, artifact in
            artifact.workerArtifact(index: index)
        }
        let detail = ChildRunDetail(
            status: BackgroundTaskStatus(rawStatus: metadata.status),
            summary: metadata.summary,
            visibleText: metadata.visibleText,
            artifacts: artifacts
        )
        cache[resolvedPath] = detail
        return detail
    }

    static func eventLabel(for status: BackgroundTaskStatus) -> String {
        switch status {
        case .running:
            return "Running"
        case .completed:
            return "Completed"
        case .failed:
            return "Failed"
        case .cancelled:
            return "Cancelled"
        case .unknown:
            return "Updated"
        }
    }

    static func terminalEventLabel(for status: BackgroundTaskStatus) -> String {
        switch status {
        case .completed:
            return "Completed"
        case .failed:
            return "Failed"
        case .cancelled:
            return "Cancelled"
        case .running, .unknown:
            return "Recorded"
        }
    }

    static func eventDetail(for update: PipelineTrace.WorkerUpdate) -> String? {
        if let error = stringValue(in: update.metadata, key: "error"), !error.isEmpty {
            return error
        }
        if let task = stringValue(in: update.metadata, key: "task"), !task.isEmpty {
            return task
        }
        return nil
    }

    static func stringValue(in dictionary: [String: Any], key: String) -> String? {
        if let value = dictionary[key] as? String, !value.isEmpty {
            return value
        }
        return nil
    }

    static func sanitizedVisibleText(_ raw: String?) -> String {
        raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func resolvedPath(_ path: String?, relativeTo projectRoot: String) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if path.hasPrefix("/") {
            return path
        }
        guard !projectRoot.isEmpty else { return path }
        return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: projectRoot, isDirectory: true))
            .standardizedFileURL
            .path
    }

    static func parsedDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let date = fractionalISO8601.date(from: raw) {
            return date
        }
        return plainISO8601.date(from: raw)
    }

    static func minDate(_ lhs: Date?, _ rhs: Date) -> Date {
        guard let lhs else { return rhs }
        return min(lhs, rhs)
    }

    static func maxDate(_ lhs: Date?, _ rhs: Date) -> Date {
        guard let lhs else { return rhs }
        return max(lhs, rhs)
    }

    static let fractionalISO8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static let plainISO8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
