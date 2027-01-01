//
//  GitCommitView.swift
//  burin
//
//  Sheet view for staging, committing, and pushing git changes
//

import BurinCore
import SwiftUI

struct GitCommitView: View {
    @ObservedObject var gitService: GitService
    @Environment(\.dismiss) var dismiss

    @State var fileChanges: [GitFileChange] = []
    @State var commitMessage = ""
    @State var selection: GitCommitSelection?
    @State var diffText = ""
    @State var isLoading = false
    @State var isPushing = false
    /// What went wrong last, until the next try.
    @State var failure: String?
    @State var branchName = ""
    @State var authorMode: AuthorMode = .human
    /// Chain principals (current actor first) shown in the author-mode
    /// byline; resolved from git identity + the Burin agent on appear.
    @State var authorPrincipals: [AuthorPrincipal] = []

    var body: some View {
        VStack(spacing: 0) {
            // Header with branch name
            header

            Divider().overlay(BurinColors.border)

            // Main content: file list + diff preview
            HSplitView {
                fileList
                    .frame(minWidth: 200, idealWidth: 220)

                diffPreview
                    .frame(minWidth: 250)
            }

            Divider().overlay(BurinColors.border)

            // Commit message + action buttons
            commitArea
        }
        .frame(width: 700, height: 550)
        .onAppear {
            loadData()
        }
        .onChange(of: fileChanges) { _, changes in
            followSelection(into: changes)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.burin(BurinFontSize.headline))
                .foregroundColor(BurinColors.accent)

            Text("Source Control")
                .font(.burin(BurinFontSize.headline, weight: .semibold))

            if !branchName.isEmpty {
                Text("on")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(.secondary)
                Text(branchName)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(BurinColors.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(BurinColors.accentMuted)
                    .continuousCornerRadius(BurinCornerRadius.sm)
            }

            Spacer()

            if isLoading {
                ProgressView()
                    .scaleEffect(0.6)
                    .frame(width: 16, height: 16)
            }

            Button(action: loadData) {
                Image(systemName: "arrow.clockwise")
                    .font(.burin(BurinFontSize.body))
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Refresh")
            .accessibilityLabel("Refresh")
            .accessibilityHint("Reload changed files and branch status")
        }
        .padding(.horizontal, BurinSpacing.lg)
        .padding(.vertical, BurinSpacing.sm)
        .background(BurinColors.surfaceChrome)
    }

    // MARK: - File List

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Stage all / Unstage all buttons
            HStack(spacing: 8) {
                Button(action: stageAll) {
                    HStack(spacing: 3) {
                        Image(systemName: "plus.circle")
                            .font(.burin(BurinFontSize.label))
                        Text("Stage All")
                            .font(.burin(BurinFontSize.label, weight: .medium))
                    }
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(.primary)
                .accessibilityHint("Stage every unstaged file")

                Button(action: unstageAll) {
                    HStack(spacing: 3) {
                        Image(systemName: "minus.circle")
                            .font(.burin(BurinFontSize.label))
                        Text("Unstage All")
                            .font(.burin(BurinFontSize.label, weight: .medium))
                    }
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(.primary)
                .accessibilityHint("Remove every staged file from the index")

                Spacer()
            }
            .padding(.horizontal, BurinSpacing.sm)
            .padding(.vertical, BurinSpacing.xsm)

            Divider().overlay(BurinColors.border)

            let staged = fileChanges.filter { $0.isStaged }
            let unstaged = fileChanges.filter { !$0.isStaged }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Staged section
                    if !staged.isEmpty {
                        sectionHeader(String(localized: "STAGED CHANGES"), count: staged.count)
                        ForEach(staged) { change in
                            fileRow(change)
                        }
                    }

                    // Unstaged section
                    if !unstaged.isEmpty {
                        sectionHeader(String(localized: "CHANGES"), count: unstaged.count)
                        ForEach(unstaged) { change in
                            fileRow(change)
                        }
                    }

                    if fileChanges.isEmpty && !isLoading {
                        VStack(spacing: 8) {
                            Image(systemName: "checkmark.circle")
                                .font(.burin(BurinFontSize.iconPrimary))
                                .foregroundColor(BurinColors.success)
                            Text("No changes")
                                .font(.burin(BurinFontSize.bodyLarge))
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                    }
                }
            }
        }
        .background(BurinColors.surfaceChrome)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(.secondary)
            Text("\(count)")
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private func fileRow(_ change: GitFileChange) -> some View {
        let isSelected = selection == GitCommitSelection(change)

        return HStack(spacing: 6) {
            // Stage/unstage button
            Button(action: {
                if change.isStaged {
                    unstageFile(change.path)
                } else {
                    stageFile(change.path)
                }
                        }, label: {
                Image(systemName: change.isStaged ? "checkmark.circle.fill" : "circle")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(change.isStaged ? BurinColors.accent : .secondary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(change.isStaged ? "Unstage file" : "Stage file")
            .accessibilityHint("Toggle whether this file is included in the next commit")

            HStack(spacing: 6) {
                // Status badge
                Text(change.status.shortBadge)
                    .font(.burin(BurinFontSize.caption, weight: .bold))
                    .foregroundColor(change.status.iconColor)
                    .frame(width: 26)
                    .accessibilityLabel(change.status.label)

                // File name
                Text(URL(fileURLWithPath: change.path).lastPathComponent)
                    .font(.burin(BurinFontSize.body))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                // Directory path hint
                let dir = (change.path as NSString).deletingLastPathComponent
                if !dir.isEmpty && dir != "." {
                    Text(dir)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .rowButton { select(change) }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .padding(.leading, 10)
        .background(isSelected ? BurinColors.accent.opacity(0.18) : Color.clear)
    }

    // MARK: - Diff Preview

    private var diffPreview: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let path = selection?.path {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                    Text(path)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(BurinColors.surfaceSubtle)

                Divider().overlay(BurinColors.border)
            }

            if diffText.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.left.and.right.text.vertical")
                        .font(.burin(BurinFontSize.iconPrimary))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text("Select a file to preview diff")
                        .font(.burin(BurinFontSize.subheadline))
                        .foregroundColor(.secondary)
                }
                .fillFrame()
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Text(diffText)
                        .font(.burin(BurinFontSize.body, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(BurinColors.appBackground)
    }

    // MARK: - Commit Area

    private var commitArea: some View {
        VStack(spacing: 8) {
            // Commit message
            ZStack(alignment: .topLeading) {
                TextEditor(text: $commitMessage)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .proseWritingTools()

                if commitMessage.isEmpty {
                    Text("Commit message...")
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(.secondary.opacity(0.5))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 60)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .stroke(BurinColors.border, lineWidth: 1)
            )
            .padding(.horizontal, 12)

            authorModeSelector

            if let failure {
                Text(failure)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.danger)
                    .lineLimit(6)
                    .help(failure)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
            }

            // Action buttons
            HStack(spacing: 10) {
                let stagedCount = fileChanges.filter { $0.isStaged }.count

                if stagedCount > 0 {
                    Text("Staged files: \(stagedCount)")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.burinStandard)
                .keyboardShortcut(.cancelAction)

                Button(action: { commit(thenPush: false) }) {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle")
                        Text("Commit")
                    }
                }
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || stagedCount == 0)

                Button(action: { commit(thenPush: true) }) {
                    HStack(spacing: 4) {
                        if isPushing {
                            ProgressView()
                                .scaleEffect(0.5)
                                .frame(width: 12, height: 12)
                        } else {
                            Image(systemName: "arrow.up.circle")
                        }
                        Text("Commit & Push")
                    }
                }
                .buttonStyle(.burinStandard)
                .disabled(commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || stagedCount == 0 || isPushing)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .padding(.top, 8)
        .background(BurinColors.surfaceChrome)
    }

    // MARK: - Author Mode

    /// Per-commit authorship toggle driven by the actor chain: author as
    /// yourself with the Burin agent as a co-author, or let the agent
    /// author the commit directly. Persists per-repo on change.
    private var authorModeSelector: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: "person.2")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Picker("Authorship", selection: $authorMode) {
                    Text("You + Burin agent").tag(AuthorMode.human)
                    Text("Burin agent (bot)").tag(AuthorMode.bot)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .onChange(of: authorMode) { _, newMode in
                    persistAuthorMode(newMode)
                }
            }

            Text(authorByline)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(authorByline)
                .accessibilityLabel("Authorship: \(authorByline)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
    }

    /// A one-line preview of how the commit will be attributed, derived
    /// from the live chain principals (origin = you, current = agent).
    private var authorByline: String {
        let origin = authorPrincipals.first { $0.isHuman }?.name
        let agent = authorPrincipals.first { !$0.isHuman }?.name ?? "Burin agent"
        switch authorMode {
        case .human:
            guard let origin else { return "Authored by you, \(agent) co-authored" }
            return "Authored by \(origin), \(agent) co-authored"
        case .bot:
            return "Authored by \(agent)"
        }
    }

}

/// The highlighted row. A file with staged and unstaged edits has two rows, so a
/// path alone does not name one.
struct GitCommitSelection: Equatable {
    let path: String
    let isStaged: Bool

    init(_ change: GitFileChange) {
        path = change.path
        isStaged = change.isStaged
    }

    /// The row to highlight once the list reloads: the same row, else the same file
    /// on the other side of the index, else nothing.
    func following(_ changes: [GitFileChange]) -> GitCommitSelection? {
        let rows = changes.filter { $0.path == path }.map(GitCommitSelection.init)
        return rows.contains(self) ? self : rows.first
    }
}
