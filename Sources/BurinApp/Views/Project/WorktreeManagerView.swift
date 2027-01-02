//
//  WorktreeManagerView.swift
//  burin
//
//  Sheet for creating, listing, opening, and removing git worktrees
//

import SwiftUI
import BurinCore

struct WorktreeManagerView: View {
    @ObservedObject var gitService: GitService
    let onDidChangeWorktrees: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var worktrees: [WorktreeInfo] = []
    @State private var isLoading = false
    @State var errorMessage: String?

    // Create worktree form
    @State private var showCreateForm: Bool
    @State private var newBranchName = ""
    @State private var baseBranch = ""
    @State private var availableBranches: [String] = []
    @State private var createNewBranch = true
    @State private var isCreating = false
    @ObservedObject private var syncStatusStore = WorktreeSyncStatusStore.shared
    @State var environmentProfile = RepoEnvironmentProfile()
    @State var environmentProfileDoctor: RepoEnvironmentProfileDoctorReport?
    @State var environmentProfileUsesDetectedFallback = false
    @State var syncManifestDoctor: WorktreeSyncManifestDoctorReport?
    @State var syncManifestUsesDefaultFallback = false
    @State var lifecyclePlan = WorktreeLifecyclePlan()
    @State var loadedSetupCommands: [WorktreeLifecycleCommand] = []
    @State var testCommandsText = ""
    @State var serviceCommandsText = ""
    @State var lifecycleRunInProgress: WorktreeLifecyclePhase?
    @State var lifecycleRunMessage: String?
    @State var showLifecycleTeardownConfirmation = false

    // Remove confirmation
    @State private var worktreeToRemove: WorktreeInfo?
    @State private var showRemoveConfirmation = false
    @State private var mergeOnRemove = true

    init(
        gitService: GitService,
        initiallyShowingCreateForm: Bool = false,
        onDidChangeWorktrees: @escaping () -> Void = {}
    ) {
        self.gitService = gitService
        self.onDidChangeWorktrees = onDidChangeWorktrees
        _showCreateForm = State(initialValue: initiallyShowingCreateForm)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            worktreeList.frame(maxHeight: showCreateForm ? 140 : .infinity)
            if showCreateForm {
                Divider()
                createForm
            }
            if let error = errorMessage, !showCreateForm {
                Divider()
                errorBanner(error)
            }
        }
        // One height: an open sheet keeps its size when the form appears, and would cut it off.
        // It fits the smallest MacBook screen; the list and the form scroll.
        .frame(width: 680, height: 520)
        .onAppear {
            loadWorktrees()
            loadWorktreeEnvironment()
        }
        .alert(L10n.Worktrees.removeTitle, isPresented: $showRemoveConfirmation) {
            removeConfirmationAlert
        } message: {
            if let wt = worktreeToRemove {
                Text(String(format: L10n.Worktrees.removeMessage, wt.displayPath, wt.branchName))
            }
        }
        .alert(L10n.Worktrees.confirmRunTeardown, isPresented: $showLifecycleTeardownConfirmation) {
            Button(L10n.Worktrees.runTeardown, role: .destructive) {
                runLifecyclePhase(.teardown)
            }
            Button(L10n.Common.cancel, role: .cancel) {}
        } message: {
            if let root = gitService.projectRoot {
                Text(String(format: L10n.Worktrees.confirmRunTeardownMessage, root))
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.burin(BurinFontSize.headline))
                .foregroundColor(.cyan)

            Text(L10n.Worktrees.title)
                .font(.burin(BurinFontSize.headline, weight: .semibold))

            Spacer()

            Button {
                withAnimation { showCreateForm.toggle() }
            } label: {
                Image(systemName: showCreateForm ? "minus.circle" : "plus.circle")
                    .font(.burin(BurinFontSize.headline))
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(showCreateForm ? L10n.Common.cancel : L10n.Worktrees.create)
            .accessibilityLabel(showCreateForm ? L10n.Common.cancel : L10n.Worktrees.create)

            Button(L10n.Common.dismiss) { dismiss() }
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Worktree list

    private var worktreeList: some View {
        Group {
            if isLoading {
                ProgressView()
                    .fillFrame()
            } else if worktrees.isEmpty {
                VStack(spacing: 8) {
                    Text(L10n.Worktrees.noWorktrees)
                        .font(.burin(BurinFontSize.subheadline))
                        .foregroundColor(.secondary)
                    Text(L10n.Worktrees.emptyHint)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .fillFrame()
            } else {
                List {
                    ForEach(worktrees) { wt in
                        worktreeRow(wt)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func worktreeRow(_ wt: WorktreeInfo) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if wt.isMain {
                        Text(L10n.Worktrees.mainWorktree)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(BurinColors.accent.opacity(0.7))
                            .continuousCornerRadius(BurinCornerRadius.xs)
                    }
                    if wt.isCurrent {
                        Text(L10n.Worktrees.current)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.7))
                            .continuousCornerRadius(BurinCornerRadius.xs)
                    }
                    Text(wt.branchName)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                }

                Text(wt.displayPath)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let status = syncStatusStore.status(for: wt.path) {
                    worktreeSyncStatus(status)
                }
            }

            Spacer()

            if !wt.isCurrent {
                Button(L10n.Worktrees.open) {
                    openWorktreeWindow(path: wt.path)
                }
                .controlSize(.small)
                .buttonStyle(.burinStandard)
            }

            if !wt.isMain && !wt.isCurrent {
                Button(role: .destructive) {
                    worktreeToRemove = wt
                    showRemoveConfirmation = true
                } label: {
                    Image(systemName: "trash")
                        .font(.burin(BurinFontSize.body))
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(.red.opacity(0.7))
                .help(L10n.Worktrees.remove)
                .accessibilityLabel(L10n.Worktrees.remove)
            }
        }
        .padding(.vertical, 4)
    }

    private func worktreeSyncStatus(_ status: WorktreeSyncProgress) -> some View {
        HStack(spacing: 6) {
            if status.phase.isTerminal {
                Image(systemName: status.phase == .completed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundColor(status.phase == .completed ? .green : .orange)
            } else {
                ProgressView(value: status.fractionComplete)
                    .frame(width: 72)
            }

            Text(status.message)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(status.phase == .failed ? .orange : .secondary)
                .lineLimit(1)

            Text(status.method.rawValue)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary.opacity(0.8))
        }
        .frame(minHeight: 16, alignment: .leading)
    }

    // MARK: - Create form

    private var createForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.Worktrees.create)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))

                Toggle(L10n.Worktrees.createNewBranch, isOn: $createNewBranch)
                    .font(.burin(BurinFontSize.body))

                HStack(spacing: 8) {
                    Text(L10n.Worktrees.branch)
                        .font(.burin(BurinFontSize.body))
                        .frame(width: 60, alignment: .trailing)

                    if createNewBranch {
                        TextField("feature/my-branch", text: $newBranchName)
                            .textFieldStyle(.burin)
                            .font(.burin(BurinFontSize.body))
                    } else {
                        Picker("", selection: $newBranchName) {
                            ForEach(availableBranches, id: \.self) { branch in
                                Text(branch).tag(branch)
                            }
                        }
                        .labelsHidden()
                        .font(.burin(BurinFontSize.body))
                    }
                }

                HStack(spacing: 8) {
                    Text(L10n.Worktrees.base)
                        .font(.burin(BurinFontSize.body))
                        .frame(width: 60, alignment: .trailing)

                    Picker("", selection: $baseBranch) {
                        Text("HEAD").tag("")
                        ForEach(availableBranches, id: \.self) { branch in
                            Text(branch).tag(branch)
                        }
                    }
                    .labelsHidden()
                    .font(.burin(BurinFontSize.body))
                }

                HStack {
                    Spacer()
                    Button(L10n.Worktrees.createAndOpen) {
                        createWorktree()
                    }
                    .buttonStyle(.burinPrimary)
                    .controlSize(.small)
                    .disabled(newBranchName.trimmingCharacters(in: .whitespaces).isEmpty || isCreating)
                }

                if let error = errorMessage { errorBanner(error) }

                worktreeLifecycleEditor
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Remove confirmation

    @ViewBuilder
    private var removeConfirmationAlert: some View {
        Button(L10n.Worktrees.mergeAndRemove, role: .destructive) {
            if let wt = worktreeToRemove {
                removeWorktree(wt, mergeLearnings: true)
            }
        }
        Button(L10n.Worktrees.removeOnly, role: .destructive) {
            if let wt = worktreeToRemove {
                removeWorktree(wt, mergeLearnings: false)
            }
        }
        Button(L10n.Common.cancel, role: .cancel) {}
    }

    // MARK: - Error banner

    private func errorBanner(_ message: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(message)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
            Spacer()
            Button(L10n.Common.dismiss) { errorMessage = nil }
                .buttonStyle(.plain)
                .plainButtonHover()
                .font(.burin(BurinFontSize.label))
        }
        .padding(10)
        .background(Color.orange.opacity(0.1))
    }

    // MARK: - Actions

    private func loadWorktrees() {
        guard let root = gitService.projectRoot else { return }
        isLoading = true
        Task {
            let wts = await gitService.listWorktrees(at: root)
            let branches = await gitService.getLocalBranches(at: root)
            worktrees = wts
            gitService.worktrees = wts
            availableBranches = branches
            if baseBranch.isEmpty {
                baseBranch = gitService.currentBranch
            }
            isLoading = false
        }
    }

    private func createWorktree() {
        guard let root = gitService.projectRoot else { return }
        isCreating = true
        errorMessage = nil

        // Generate a target path as a sibling directory
        let sanitized = newBranchName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
        let parentDir = (root as NSString).deletingLastPathComponent
        let projectName = (root as NSString).lastPathComponent
        let targetPath = (parentDir as NSString)
            .appendingPathComponent("\(projectName)-\(sanitized)")

        Task {
            do {
                try saveWorktreeEnvironment(root: root)

                try await gitService.createWorktree(
                    at: root,
                    branch: newBranchName,
                    baseBranch: baseBranch.isEmpty ? nil : baseBranch,
                    targetPath: targetPath,
                    createNewBranch: createNewBranch
                )

                syncStatusStore.update(WorktreeSyncProgress(
                    worktreePath: targetPath,
                    relativePath: "",
                    label: L10n.Worktrees.syncPending,
                    phase: .pending,
                    method: .auto,
                    completedItems: 0,
                    totalItems: 1,
                    message: L10n.Worktrees.syncPending
                ))
                startWorktreeSync(worktreePath: targetPath, parentRoot: root)
                openWorktreeWindow(path: targetPath)

                loadWorktrees()
                onDidChangeWorktrees()
                showCreateForm = false
                newBranchName = ""
            } catch {
                errorMessage = error.localizedDescription
            }
            isCreating = false
        }
    }

    private func openWorktreeWindow(path: String) {
        SystemIntegrationActionDispatcher.dispatch(.openProject(path: path))
    }

    private func startWorktreeSync(worktreePath: String, parentRoot: String) {
        Task {
            let result = await WorktreeDispatcher.dispatch(worktreePath: worktreePath, from: parentRoot) { progress in
                Task { @MainActor in
                    syncStatusStore.update(progress)
                }
            }
            guard result.isSuccessful else {
                await MainActor.run {
                    syncStatusStore.update(WorktreeSyncProgress(
                        worktreePath: worktreePath,
                        relativePath: "",
                        label: L10n.Worktrees.syncFailed,
                        phase: .failed,
                        method: .auto,
                        completedItems: 1,
                        totalItems: 1,
                        message: L10n.Worktrees.syncFailed
                    ))
                }
                return
            }

            await MainActor.run {
                syncStatusStore.update(WorktreeSyncProgress(
                    worktreePath: worktreePath,
                    relativePath: "",
                    label: L10n.Worktrees.setupRunning,
                    phase: .running,
                    method: .auto,
                    completedItems: 0,
                    totalItems: 1,
                    message: L10n.Worktrees.setupRunning
                ))
            }
            let setupResult = await WorktreeLifecycleRunner.run(
                phase: .setup,
                projectRoot: worktreePath,
                sourceRoot: parentRoot
            )
            await MainActor.run {
                let isSuccessful = setupResult.isSuccessful
                syncStatusStore.update(WorktreeSyncProgress(
                    worktreePath: worktreePath,
                    relativePath: "",
                    label: isSuccessful ? L10n.Worktrees.setupComplete : L10n.Worktrees.setupFailed,
                    phase: isSuccessful ? .completed : .failed,
                    method: .auto,
                    completedItems: 1,
                    totalItems: 1,
                    message: setupResult.failureSummary
                        ?? (isSuccessful ? L10n.Worktrees.setupComplete : L10n.Worktrees.setupFailed)
                ))
            }
        }
    }

    private func removeWorktree(_ wt: WorktreeInfo, mergeLearnings: Bool) {
        guard let root = gitService.projectRoot else { return }
        errorMessage = nil

        Task {
            if mergeLearnings {
                // Find the main worktree path for merge target
                let mainPath: String
                if let mainWt = worktrees.first(where: { $0.isMain }) {
                    mainPath = mainWt.path
                } else {
                    mainPath = root
                }
                WorktreeMergeService.merge(from: wt.path, to: mainPath)
            }

            do {
                let teardownResult = await WorktreeLifecycleRunner.run(
                    phase: .teardown,
                    projectRoot: wt.path,
                    sourceRoot: root
                )
                guard teardownResult.isSuccessful else {
                    errorMessage = teardownResult.failureSummary ?? L10n.Worktrees.teardownFailed
                    return
                }

                try await gitService.removeWorktree(at: root, worktreePath: wt.path)

                // Clean up workspace state and recent projects
                WorkspaceStateManager.shared.clear(for: Workspace(primaryPath: wt.path))
                RecentProjectsManager.shared.removeProject(path: wt.path)

                loadWorktrees()
                onDidChangeWorktrees()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
