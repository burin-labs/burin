import SwiftUI
import AppKit
import BurinCore

struct DelegatedTaskExplorerView: View {
    let runRecordPath: String?
    let projectRoot: String
    let liveTrace: PipelineTrace?

    @Environment(\.dismiss) private var dismiss

    @StateObject private var inspector = HarnSessionInspector.shared
    @State private var tasks: [HarnDelegatedTask] = []
    @State private var isLoading = true
    @State private var changedFilesByTask: [String: [GitFileChange]] = [:]
    @State private var loadingChangedFiles: Set<String> = []
    @State private var reviewingTask: HarnDelegatedTask?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: 760, minHeight: 520)
        .task(id: taskLoadKey) {
            await loadTasks()
        }
        .sheet(item: $reviewingTask) { task in
            DelegatedTaskReviewView(task: task, projectRoot: projectRoot)
        }
    }

    private var taskLoadKey: String {
        "\(runRecordPath ?? "")::\(projectRoot)::\(liveTrace?.workerUpdates.count ?? 0)"
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.stack.3d.down.right")
                .font(.burin(BurinFontSize.headline))
                .foregroundColor(.cyan)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.TaskWorktrees.title)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Text(L10n.TaskWorktrees.subtitle(tasks.count))
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button(L10n.Common.dismiss) {
                dismiss()
            }
            .buttonStyle(.burinPrimary)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView()
                .fillFrame()
        } else if tasks.isEmpty {
            VStack(spacing: 8) {
                Text(L10n.TaskWorktrees.emptyTitle)
                    .font(.burin(BurinFontSize.subheadline, weight: .medium))
                Text(L10n.TaskWorktrees.emptyBody)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .fillFrame()
        } else {
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(tasks) { task in
                        taskCard(task)
                    }
                }
                .padding(16)
            }
        }
    }

    private func taskCard(_ task: HarnDelegatedTask) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.task.trimmedNonEmpty ?? L10n.TaskWorktrees.untitledTask)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(task.workerName)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }

                Spacer()

                statusBadge(task.status)
            }

            if let execution = task.execution {
                VStack(alignment: .leading, spacing: 6) {
                    if let branch = execution.branch {
                        Text(branchLine(execution: execution, branch: branch))
                            .font(.burin(BurinFontSize.body))
                    }
                    if let worktreePath = execution.worktreePath {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.TaskWorktrees.worktreeLabel)
                                .font(.burin(BurinFontSize.caption, weight: .medium))
                                .foregroundColor(.secondary)
                            Text((worktreePath as NSString).abbreviatingWithTildeInPath)
                                .font(.burin(BurinFontSize.label))
                                .textSelection(.enabled)
                        }
                    }
                    HStack(spacing: 8) {
                        cleanupBadge(task.cleanupState)
                        if let adapter = execution.adapter.trimmedNonEmpty {
                            Text(adapter.capitalized)
                                .font(.burin(BurinFontSize.caption, weight: .medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(BurinColors.surfaceSubtle)
                                .continuousCornerRadius(BurinCornerRadius.sm)
                        }
                    }
                }
            } else {
                Text(L10n.TaskWorktrees.noExecutionContext)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }

            actionRow(task)
            changedFilesSection(task)

            if !task.artifacts.isEmpty {
                artifactsSection(task.artifacts)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.32))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(BurinColors.surfaceTint.opacity(0.7), lineWidth: 1)
        }
        .continuousCornerRadius(BurinCornerRadius.lg)
    }

    private func actionRow(_ task: HarnDelegatedTask) -> some View {
        HStack(spacing: 8) {
            if canReview(task) {
                Button(L10n.TaskWorktrees.reviewChanges) {
                    reviewingTask = task
                }
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
            }

            if let worktreePath = task.worktreePath,
               FileManager.default.fileExists(atPath: worktreePath) {
                worktreeButton(worktreePath: worktreePath, isPrimary: !canReview(task))
            }

            if let runPath = task.runPath {
                Button(L10n.TaskWorktrees.openRunLog) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: runPath))
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)

                Button(L10n.TaskWorktrees.revealRunLog) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: runPath)])
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            }

            if let snapshotPath = task.snapshotPath,
               FileManager.default.fileExists(atPath: snapshotPath) {
                Button(L10n.TaskWorktrees.revealSnapshot) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: snapshotPath)])
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private func changedFilesSection(_ task: HarnDelegatedTask) -> some View {
        if let worktreePath = task.worktreePath {
            let changes = changedFilesByTask[task.id] ?? []
            let isMissing = !FileManager.default.fileExists(atPath: worktreePath)
            let isLoadingChanges = loadingChangedFiles.contains(task.id)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.TaskWorktrees.changedFiles(changes.count))
                        .font(.burin(BurinFontSize.caption, weight: .semibold))
                        .foregroundColor(.secondary)
                    Spacer()
                }

                if isMissing {
                    Text(L10n.TaskWorktrees.worktreeUnavailable)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                } else if isLoadingChanges {
                    ProgressView()
                        .controlSize(.small)
                } else if changes.isEmpty {
                    Text(L10n.TaskWorktrees.noChangesDetected)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(changes.prefix(8)) { change in
                            HStack(spacing: 8) {
                                Text(change.status.shortBadge)
                                    .font(.burin(BurinFontSize.caption, weight: .bold))
                                    .foregroundColor(change.status.iconColor)
                                    .frame(width: 28)
                                Text(change.path)
                                    .font(.burin(BurinFontSize.body))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        if changes.count > 8 {
                            Text(L10n.TaskWorktrees.moreChanges(changes.count - 8))
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .task(id: task.id) {
                await loadChangedFiles(for: task)
            }
        }
    }

    private func artifactsSection(_ artifacts: [HarnDelegatedTaskArtifact]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.TaskWorktrees.artifacts(artifacts.count))
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .foregroundColor(.secondary)

            ForEach(artifacts.prefix(8)) { artifact in
                HStack(spacing: 8) {
                    Image(systemName: artifactIcon(for: artifact.kind))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(artifact.title)
                            .font(.burin(BurinFontSize.body))
                        Text(artifact.kind.replacingOccurrences(of: "_", with: " "))
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if let path = artifact.path {
                        Button(L10n.TaskWorktrees.openArtifact) {
                            NSWorkspace.shared.open(URL(fileURLWithPath: path))
                        }
                        .buttonStyle(.burinStandard)
                        .controlSize(.small)
                    }
                }
            }
            if artifacts.count > 8 {
                Text(L10n.TaskWorktrees.moreArtifacts(artifacts.count - 8))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func loadTasks() async {
        guard !projectRoot.isEmpty else {
            await MainActor.run {
                tasks = []
                isLoading = false
            }
            return
        }

        let loadedTasks = await inspector.delegatedTasks(
            path: runRecordPath ?? "",
            projectRoot: projectRoot,
            liveTrace: liveTrace
        )

        await MainActor.run {
            tasks = loadedTasks
            isLoading = false
        }
    }

    @MainActor
    private func loadChangedFiles(for task: HarnDelegatedTask) async {
        guard let worktreePath = task.worktreePath,
              FileManager.default.fileExists(atPath: worktreePath),
              changedFilesByTask[task.id] == nil,
              !loadingChangedFiles.contains(task.id) else {
            return
        }

        loadingChangedFiles.insert(task.id)
        let gitService = GitService()
        let changes = await gitService.getChangedFilesForDiff(projectRoot: worktreePath)
        changedFilesByTask[task.id] = changes
        loadingChangedFiles.remove(task.id)
    }

    private func statusBadge(_ status: HarnWorkerStatus?) -> some View {
        let (label, tint): (String, Color) = switch status {
        case .failed: ("Failed", .red)
        case .stopped: ("Stopped", .secondary)
        case .cancelled: ("Cancelled", .secondary)
        case .running, .progressed, .awaitingInput: ("Running", .orange)
        case .suspended: ("Suspended", .yellow)
        case .completed: ("Completed", .green)
        case nil: ("Unknown", .secondary)
        }

        return Text(label)
            .font(.burin(BurinFontSize.caption, weight: .semibold))
            .foregroundColor(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func cleanupBadge(_ state: HarnDelegatedTaskCleanupState) -> some View {
        let label: String
        let tint: Color

        switch state {
        case .preserved:
            label = L10n.TaskWorktrees.cleanupPreserved
            tint = .green
        case .cleanupPending:
            label = L10n.TaskWorktrees.cleanupPending
            tint = .orange
        case .removed:
            label = L10n.TaskWorktrees.cleanupRemoved
            tint = .secondary
        case .missing:
            label = L10n.TaskWorktrees.cleanupMissing
            tint = .red
        case .unavailable:
            label = L10n.TaskWorktrees.cleanupUnavailable
            tint = .secondary
        }

        return Text(label)
            .font(.burin(BurinFontSize.caption, weight: .medium))
            .foregroundColor(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.10))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func branchLine(execution: HarnDelegatedTaskExecution, branch: String) -> String {
        if let baseRef = execution.baseRef.trimmedNonEmpty {
            return L10n.TaskWorktrees.branchFrom(branch, base: baseRef)
        }
        return L10n.TaskWorktrees.branch(branch)
    }

    private func artifactIcon(for kind: String) -> String {
        switch kind {
        case "run_log": return "scroll"
        case "worker_snapshot": return "externaldrive"
        case "test_result": return "checkmark.circle"
        case "diff": return "square.split.diagonal.2x2"
        default: return "doc.text"
        }
    }

    @ViewBuilder
    private func worktreeButton(worktreePath: String, isPrimary: Bool) -> some View {
        if isPrimary {
            Button(L10n.TaskWorktrees.openWorktree) {
                SystemIntegrationActionDispatcher.dispatch(.openProject(path: worktreePath))
            }
            .buttonStyle(.burinPrimary)
            .controlSize(.small)
        } else {
            Button(L10n.TaskWorktrees.openWorktree) {
                SystemIntegrationActionDispatcher.dispatch(.openProject(path: worktreePath))
            }
            .buttonStyle(.burinStandard)
            .controlSize(.small)
        }
    }

    private func canReview(_ task: HarnDelegatedTask) -> Bool {
        guard let branch = task.execution?.branch?.trimmingCharacters(in: .whitespacesAndNewlines),
              !branch.isEmpty else {
            return false
        }
        guard let base = task.execution?.baseRef?.trimmingCharacters(in: .whitespacesAndNewlines),
              !base.isEmpty else {
            return false
        }
        return true
    }
}
