//
//  DelegatedTaskReviewView.swift
//  burin
//
//  Review/apply/merge surface for completed delegated tasks. Shows changed
//  files, diffs, commits, artifacts and metadata, and exposes apply actions
//  (squash merge, merge commit, cherry-pick), patch export, and PR creation.
//

import SwiftUI
import AppKit

struct DelegatedTaskReviewView: View {
    let task: HarnDelegatedTask
    let projectRoot: String

    @StateObject private var model: DelegatedTaskReviewModel
    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    init(task: HarnDelegatedTask, projectRoot: String) {
        self.task = task
        self.projectRoot = projectRoot
        _model = StateObject(wrappedValue: DelegatedTaskReviewModel(task: task, parentProjectRoot: projectRoot))
    }

    private var colors: ThemeColors { themeManager.colors }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().background(colors.panelBorder)
            metadataBar
            Divider().background(colors.panelBorder)

            if model.hasUnreviewableMetadata {
                missingMetadataState
            } else if model.isLoading && model.changedFiles.isEmpty && model.commits.isEmpty {
                ProgressView().fillFrame()
            } else {
                tabContent
                Divider().background(colors.panelBorder)
                actionsFooter
            }
        }
        .frame(minWidth: 960, minHeight: 620)
        .background(colors.editorBackground)
        .task {
            await model.load()
        }
        .alert(item: alertBinding) { result in
            switch result {
            case .success(let message, let link):
                if let link {
                    return Alert(
                        title: Text(L10n.DelegatedReview.title),
                        message: Text(message),
                        primaryButton: .default(Text(link.title)) {
                            if link.revealsInFinder {
                                NSWorkspace.shared.activateFileViewerSelecting([link.url])
                            } else {
                                NSWorkspace.shared.open(link.url)
                            }
                            model.dismissActionResult()
                        },
                        secondaryButton: .cancel(Text(L10n.DelegatedReview.dismiss)) {
                            model.dismissActionResult()
                        }
                    )
                }
                return Alert(
                    title: Text(L10n.DelegatedReview.title),
                    message: Text(message),
                    dismissButton: .default(Text(L10n.DelegatedReview.dismiss)) {
                        model.dismissActionResult()
                    }
                )
            case .failure(let message):
                return Alert(
                    title: Text(L10n.DelegatedReview.title),
                    message: Text(message),
                    dismissButton: .default(Text(L10n.DelegatedReview.dismiss)) {
                        model.dismissActionResult()
                    }
                )
            }
        }
    }

    private var alertBinding: Binding<DelegatedTaskReviewModel.ActionResult?> {
        Binding(
            get: { model.actionResult },
            set: { newValue in if newValue == nil { model.dismissActionResult() } }
        )
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.seal")
                .font(.burin(BurinFontSize.headline))
                .foregroundColor(.cyan)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.DelegatedReview.title)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Text(task.task.isEmpty ? L10n.TaskWorktrees.untitledTask : task.task)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            if let worktreePath = task.worktreePath,
               FileManager.default.fileExists(atPath: worktreePath) {
                Button(L10n.DelegatedReview.openWorktree) {
                    openWindow(value: worktreePath)
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            }

            Button {
                Task { await model.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.burinStandard)
            .controlSize(.small)
            .disabled(model.actionInProgress != nil)
            .help(L10n.DelegatedReview.refresh)

            Button(L10n.DelegatedReview.close) { dismiss() }
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Metadata bar

    private var metadataBar: some View {
        HStack(alignment: .top, spacing: 24) {
            metadataField(label: L10n.DelegatedReview.branchLabel, value: task.execution?.branch)
            metadataField(label: L10n.DelegatedReview.baseLabel, value: task.execution?.baseRef)
            metadataField(
                label: L10n.DelegatedReview.targetRepoLabel,
                value: (model.targetRepoPath as NSString).abbreviatingWithTildeInPath
            )

            if model.loadError == nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.summaryStatLine)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                    Text("Commits: \(model.commits.count)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(colors.panelBackground.opacity(0.7))
    }

    @ViewBuilder
    private func metadataField(label: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased())
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .foregroundColor(.secondary)
            Text(value?.trimmedNonEmpty ?? "—")
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: - Tabs

    private var tabContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(DelegatedTaskReviewModel.Tab.allCases) { tab in
                    tabButton(tab)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .background(colors.panelBackground.opacity(0.4))

            Divider().background(colors.panelBorder)

            switch model.selectedTab {
            case .files:
                filesTab
            case .commits:
                commitsTab
            case .artifacts:
                artifactsTab
            }
        }
    }

    private func tabButton(_ tab: DelegatedTaskReviewModel.Tab) -> some View {
        let isSelected = model.selectedTab == tab
        return Button {
            model.selectedTab = tab
        } label: {
            HStack(spacing: 6) {
                Image(systemName: tab.icon)
                Text(tab.title)
                    .font(.burin(BurinFontSize.body, weight: isSelected ? .semibold : .regular))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundColor(isSelected ? .accentColor : Color(nsColor: .labelColor))
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Files tab

    private var filesTab: some View {
        Group {
            if let loadError = model.loadError {
                errorState(loadError)
            } else if model.changedFiles.isEmpty {
                emptyState(message: L10n.DelegatedReview.noFiles, symbol: "doc.on.doc")
            } else {
                HSplitView {
                    fileList
                        .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
                    diffPane
                }
            }
        }
    }

    private var fileList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.changedFiles) { file in
                    fileRow(file)
                }
            }
        }
        .background(colors.panelBackground)
    }

    private func fileRow(_ file: GitFileChange) -> some View {
        let isSelected = model.selectedFile?.path == file.path
        let fileName = URL(fileURLWithPath: file.path).lastPathComponent
        return Button {
            Task { await model.selectFile(file) }
        } label: {
            HStack(spacing: 8) {
                Text(file.status.shortBadge)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 22, minHeight: 18)
                    .background(file.status.iconColor)
                    .continuousCornerRadius(BurinCornerRadius.xs)

                VStack(alignment: .leading, spacing: 1) {
                    Text(fileName)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .lineLimit(1)
                    Text(file.path)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isSelected ? BurinColors.accentSubtle : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var diffPane: some View {
        Group {
            if let file = model.selectedFile {
                if let hunks = model.fileDiffs[file.path] {
                    if hunks.isEmpty {
                        emptyState(
                            message: L10n.DelegatedReview.selectFilePrompt,
                            symbol: "doc.text.magnifyingglass"
                        )
                    } else {
                        diffHunkList(file: file, hunks: hunks)
                    }
                } else if let diffError = model.diffErrors[file.path] {
                    errorState(diffError)
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text(L10n.DelegatedReview.loadingDiff)
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                    }
                    .fillFrame()
                }
            } else {
                emptyState(
                    message: L10n.DelegatedReview.selectFilePrompt,
                    symbol: "rectangle.righthalf.inset.filled.arrow.right"
                )
            }
        }
        .background(colors.editorBackground)
    }

    private func diffHunkList(file: GitFileChange, hunks: [DiffHunk]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                Text(file.path)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(colors.panelBackground)

            Divider().background(colors.panelBorder)

            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(hunks.enumerated()), id: \.offset) { _, hunk in
                        hunkHeader(hunk)
                        ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                            diffLineRow(line)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func hunkHeader(_ hunk: DiffHunk) -> some View {
        Text("@@ -\(hunk.oldStart) +\(hunk.newStart) @@")
            .font(.system(size: themeManager.baseFontSize - 1, weight: .medium, design: .monospaced))
            .foregroundColor(BurinColors.textDimmed)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceSubtle)
    }

    private func diffLineRow(_ line: DiffLine) -> some View {
        let prefix: String
        let bg: Color
        let fg: Color
        switch line.type {
        case .addition:
            prefix = "+"
            bg = BurinColors.diffAdded
            fg = BurinColors.diffAddedStrong
        case .deletion:
            prefix = "-"
            bg = BurinColors.diffRemoved
            fg = BurinColors.diffRemovedStrong
        case .context:
            prefix = " "
            bg = Color.clear
            fg = colors.editorForeground
        }
        return HStack(spacing: 0) {
            Text(line.oldLineNumber.map { String($0) } ?? "")
                .font(.system(size: themeManager.baseFontSize - 2, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 40, alignment: .trailing)
                .padding(.trailing, 6)
            Text(line.newLineNumber.map { String($0) } ?? "")
                .font(.system(size: themeManager.baseFontSize - 2, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 40, alignment: .trailing)
                .padding(.trailing, 6)
            Text(prefix)
                .font(.system(size: themeManager.baseFontSize, weight: .bold, design: .monospaced))
                .foregroundColor(fg)
                .frame(width: 14)
            Text(line.text)
                .font(.system(size: themeManager.baseFontSize, design: .monospaced))
                .foregroundColor(fg)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
        .padding(.trailing, 6)
        .background(bg)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Commits tab

    private var commitsTab: some View {
        Group {
            if let loadError = model.loadError {
                errorState(loadError)
            } else if model.commits.isEmpty {
                emptyState(message: L10n.DelegatedReview.noCommits, symbol: "list.bullet.rectangle")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.commits) { commit in
                            commitRow(commit)
                            Divider().background(colors.panelBorder.opacity(0.3))
                        }
                    }
                }
            }
        }
    }

    private func commitRow(_ commit: ReviewCommit) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(commit.shortSha)
                .font(.system(size: themeManager.baseFontSize - 1, weight: .semibold, design: .monospaced))
                .foregroundColor(BurinColors.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(BurinColors.accentMuted)
                .continuousCornerRadius(BurinCornerRadius.xs)

            VStack(alignment: .leading, spacing: 4) {
                Text(commit.subject)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(2)
                Text("\(commit.author), \(commit.date)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Artifacts tab

    private var artifactsTab: some View {
        Group {
            if model.artifacts.isEmpty {
                emptyState(message: L10n.DelegatedReview.noArtifacts, symbol: "paperclip")
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(model.artifacts) { artifact in
                            artifactRow(artifact)
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func artifactRow(_ artifact: HarnDelegatedTaskArtifact) -> some View {
        HStack(spacing: 12) {
            Image(systemName: artifactIcon(artifact.kind))
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(artifact.title)
                    .font(.burin(BurinFontSize.body, weight: .medium))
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
        .padding(12)
        .background(colors.panelBackground.opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private func artifactIcon(_ kind: String) -> String {
        switch kind {
        case "run_log": return "scroll"
        case "worker_snapshot": return "externaldrive"
        case "test_result": return "checkmark.circle"
        case "diff": return "square.split.diagonal.2x2"
        default: return "doc.text"
        }
    }

    // MARK: - Actions footer

    private var actionsFooter: some View {
        DelegatedTaskReviewActionsView(model: model)
    }

    // MARK: - Empty / missing states

    private func emptyState(message: String, symbol: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .foregroundColor(.secondary)
            Text(message)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .fillFrame()
    }

    private func errorState(_ message: String) -> some View {
        emptyState(message: message, symbol: "exclamationmark.triangle")
            .textSelection(.enabled)
    }

    private var missingMetadataState: some View {
        VStack(spacing: 12) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 30))
                .foregroundColor(.orange)
            Text(L10n.TaskWorktrees.noBranchToReview)
                .font(.burin(BurinFontSize.subheadline, weight: .medium))
                .multilineTextAlignment(.center)
            if let runPath = task.runPath {
                Button(L10n.TaskWorktrees.openRunLog) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: runPath))
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            }
        }
        .padding(40)
        .fillFrame()
    }
}

// MARK: - Identifiable conformance for alerts

extension DelegatedTaskReviewModel.ActionResult: Identifiable {
    var id: String {
        switch self {
        case .success(let message, _):
            return "success::\(message)"
        case .failure(let message):
            return "failure::\(message)"
        }
    }
}
