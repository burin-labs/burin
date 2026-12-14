import Foundation
import BurinCore

struct HarnDelegatedTaskExecution: Equatable {
    let adapter: String?
    let repoPath: String?
    let worktreePath: String?
    let branch: String?
    let baseRef: String?
    let cleanup: String?
}

enum HarnDelegatedTaskCleanupState: Equatable {
    case preserved
    case cleanupPending
    case removed
    case missing
    case unavailable
}

typealias HarnDelegatedTaskArtifact = WorkerArtifact

struct HarnDelegatedTask: Identifiable, Equatable {
    let workerId: String
    let workerName: String
    let task: String
    let status: HarnWorkerStatus?
    let parentStageId: String?
    let startedAt: String?
    let finishedAt: String?
    let runPath: String?
    let snapshotPath: String?
    let hasTranscript: Bool
    let artifactCount: Int
    let execution: HarnDelegatedTaskExecution?
    let artifacts: [HarnDelegatedTaskArtifact]

    var id: String {
        runPath ?? snapshotPath ?? workerId
    }

    var worktreePath: String? {
        execution?.worktreePath
    }

    var cleanupState: HarnDelegatedTaskCleanupState {
        guard let worktreePath else { return .unavailable }
        let exists = FileManager.default.fileExists(atPath: worktreePath)
        if exists {
            return execution?.cleanup == "remove" ? .cleanupPending : .preserved
        }
        if execution?.cleanup == "remove" {
            return .removed
        }
        return .missing
    }

    func merged(with live: HarnDelegatedTask) -> HarnDelegatedTask {
        HarnDelegatedTask(
            workerId: workerId,
            workerName: live.workerName.isEmpty ? workerName : live.workerName,
            task: live.task.isEmpty ? task : live.task,
            status: live.status ?? status,
            parentStageId: live.parentStageId ?? parentStageId,
            startedAt: live.startedAt ?? startedAt,
            finishedAt: live.finishedAt ?? finishedAt,
            runPath: live.runPath ?? runPath,
            snapshotPath: live.snapshotPath ?? snapshotPath,
            hasTranscript: live.hasTranscript || hasTranscript,
            artifactCount: max(artifactCount, live.artifactCount),
            execution: live.execution ?? execution,
            artifacts: artifacts.isEmpty ? live.artifacts : artifacts
        )
    }
}

extension HarnSessionInspector {
    func delegatedTasks(
        path: String,
        projectRoot: String,
        liveTrace: PipelineTrace? = nil
    ) async -> [HarnDelegatedTask] {
        var combined: [String: HarnDelegatedTask] = [:]

        if !path.isEmpty {
            for task in Self.delegatedTasksFromRunView(path: path, projectRoot: projectRoot) {
                combined[task.workerId] = task
            }
        }

        for live in Self.delegatedTasks(from: liveTrace, projectRoot: projectRoot) {
            if let existing = combined[live.workerId] {
                combined[live.workerId] = existing.merged(with: live)
            } else {
                combined[live.workerId] = live
            }
        }

        return combined.values.sorted { lhs, rhs in
            let lhsActive = !(lhs.status?.isTerminal ?? false)
            let rhsActive = !(rhs.status?.isTerminal ?? false)
            if lhsActive != rhsActive {
                return lhsActive
            }
            let lhsTime = lhs.startedAt ?? lhs.finishedAt ?? ""
            let rhsTime = rhs.startedAt ?? rhs.finishedAt ?? ""
            if lhsTime != rhsTime {
                return lhsTime > rhsTime
            }
            return lhs.workerName.localizedCaseInsensitiveCompare(rhs.workerName) == .orderedAscending
        }
    }

    static func delegatedTasksFromRunView(path: String, projectRoot: String) -> [HarnDelegatedTask] {
        let absoluteParentPath = resolveAuxiliaryPath(path, projectRoot: projectRoot, fallbackBase: projectRoot)
        guard !absoluteParentPath.isEmpty else { return [] }
        guard let parentView = runView(path: absoluteParentPath, projectRoot: projectRoot) else { return [] }

        var visitedRuns: Set<String> = []
        return collectDelegatedTasks(
            parentView: parentView,
            parentRunPath: absoluteParentPath,
            projectRoot: projectRoot,
            visitedRuns: &visitedRuns,
            childViewResolver: { runView(path: $0, projectRoot: projectRoot) }
        )
    }

    static func delegatedTasks(
        from parentView: HarnRunView,
        parentRunPath: String,
        projectRoot: String,
        childViewsByPath: [String: HarnRunView]
    ) -> [HarnDelegatedTask] {
        var visitedRuns: Set<String> = []
        return collectDelegatedTasks(
            parentView: parentView,
            parentRunPath: parentRunPath,
            projectRoot: projectRoot,
            visitedRuns: &visitedRuns,
            childViewResolver: { childViewsByPath[$0] }
        )
    }

    static func delegatedTasks(from liveTrace: PipelineTrace?, projectRoot: String) -> [HarnDelegatedTask] {
        guard let liveTrace else { return [] }
        return liveTrace.workerUpdates.compactMap { update -> HarnDelegatedTask? in
            guard !update.workerId.isEmpty else { return nil }
            let execution = parseExecution(update.metadata["execution"], projectRoot: projectRoot)
            let runPath = resolveAuxiliaryPath(
                update.childRunPath ?? update.metadata["child_run_path"] as? String,
                projectRoot: projectRoot,
                fallbackBase: execution?.worktreePath ?? projectRoot
            )
            let snapshotPath = resolveAuxiliaryPath(
                update.metadata["snapshot_path"] as? String,
                projectRoot: projectRoot,
                fallbackBase: execution?.worktreePath ?? projectRoot
            )
            let artifacts = WorkerArtifact.syntheticLifecycle(
                runPath: runPath.trimmedNonEmpty,
                snapshotPath: snapshotPath.trimmedNonEmpty
            )
            return HarnDelegatedTask(
                workerId: update.workerId,
                workerName: update.workerName,
                task: (update.metadata["task"] as? String) ?? "",
                status: HarnWorkerStatus(wireValue: update.status),
                parentStageId: update.metadata["parent_stage_id"] as? String,
                startedAt: update.metadata["started_at"] as? String,
                finishedAt: update.metadata["finished_at"] as? String,
                runPath: runPath.trimmedNonEmpty,
                snapshotPath: snapshotPath.trimmedNonEmpty,
                hasTranscript: update.hasTranscript ?? false,
                artifactCount: update.artifactCount ?? 0,
                execution: execution,
                artifacts: artifacts
            )
        }
    }

    private static func collectDelegatedTasks(
        parentView: HarnRunView,
        parentRunPath: String,
        projectRoot: String,
        visitedRuns: inout Set<String>,
        childViewResolver: (String) -> HarnRunView?
    ) -> [HarnDelegatedTask] {
        guard visitedRuns.insert(parentRunPath).inserted else {
            return []
        }

        var tasks: [HarnDelegatedTask] = []

        for child in parentView.run.childRuns {
            let resolvedRunPath = resolveAuxiliaryPath(
                child.runPath,
                projectRoot: projectRoot,
                fallbackBase: projectRoot
            ).trimmedNonEmpty

            let childView = resolvedRunPath.flatMap(childViewResolver)
            let persistedArtifacts = loadArtifacts(
                fromChildView: childView,
                runPath: resolvedRunPath
            )
            let hasTranscript = childView.map {
                $0.transcript.present || $0.transcript.messageCount > 0 || $0.transcript.eventCount > 0
            } ?? false
            let workerId = child.workerId.nilIfEmpty ?? child.runId ?? UUID().uuidString
            let task = HarnDelegatedTask(
                workerId: workerId,
                workerName: child.workerName.nilIfEmpty ?? "worker",
                task: child.task.nilIfEmpty ?? "",
                status: HarnWorkerStatus(wireValue: child.status)
                    ?? HarnWorkerStatus(wireValue: childView?.run.status)
                    ?? .completed,
                parentStageId: nil,
                startedAt: childView?.run.startedAt.nilIfEmpty,
                finishedAt: childView?.run.finishedAt?.nilIfEmpty,
                runPath: resolvedRunPath,
                snapshotPath: nil,
                hasTranscript: hasTranscript,
                artifactCount: childView?.artifacts.count ?? 0,
                execution: nil,
                artifacts: persistedArtifacts
            )
            tasks.append(task)

            if let resolvedRunPath {
                guard let childView else { continue }
                tasks += collectDelegatedTasks(
                    parentView: childView,
                    parentRunPath: resolvedRunPath,
                    projectRoot: projectRoot,
                    visitedRuns: &visitedRuns,
                    childViewResolver: childViewResolver
                )
            }
        }

        return tasks
    }

    private static func parseExecution(
        _ raw: Any?,
        projectRoot: String
    ) -> HarnDelegatedTaskExecution? {
        guard let dict = raw as? [String: Any] else { return nil }
        let worktreePath = resolveAuxiliaryPath(
            dict["worktree_path"] as? String,
            projectRoot: projectRoot,
            fallbackBase: projectRoot
        ).trimmedNonEmpty
        let repoPath = resolveAuxiliaryPath(
            dict["repo_path"] as? String,
            projectRoot: projectRoot,
            fallbackBase: projectRoot
        ).trimmedNonEmpty
        return HarnDelegatedTaskExecution(
            adapter: dict["adapter"] as? String,
            repoPath: repoPath,
            worktreePath: worktreePath,
            branch: dict["branch"] as? String,
            baseRef: dict["base_ref"] as? String,
            cleanup: dict["cleanup"] as? String
        )
    }

    private static func loadArtifacts(
        fromChildView view: HarnRunView?,
        runPath: String?
    ) -> [HarnDelegatedTaskArtifact] {
        let lifecycle = WorkerArtifact.syntheticLifecycle(
            runPath: runPath,
            snapshotPath: nil
        )
        guard let view else {
            return lifecycle
        }

        var artifacts = lifecycle
        var seen = Set(artifacts.map(\.id))
        for (index, viewArtifact) in view.artifacts.enumerated() {
            let artifact = viewArtifact.workerArtifact(index: index)
            if seen.insert(artifact.id).inserted {
                artifacts.append(artifact)
            }
        }
        return artifacts
    }

    private static func resolveAuxiliaryPath(
        _ candidate: String?,
        projectRoot: String,
        fallbackBase: String
    ) -> String {
        guard let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty else {
            return ""
        }
        if candidate.hasPrefix("/") {
            return (candidate as NSString).standardizingPath
        }

        let projectRelative = (projectRoot as NSString).appendingPathComponent(candidate)
        if FileManager.default.fileExists(atPath: projectRelative) {
            return (projectRelative as NSString).standardizingPath
        }

        let fallbackRelative = (fallbackBase as NSString).appendingPathComponent(candidate)
        return (fallbackRelative as NSString).standardizingPath
    }
}
