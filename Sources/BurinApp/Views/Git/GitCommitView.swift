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
    @State var selectedFilePath: String?
    @State var diffText = ""
    @State var isLoading = false
    @State var isPushing = false
    @State var branchName = ""
    @State var authorMode: AuthorMode = .human
    /// Chain principals (current actor first) shown in the author-mode
    /// byline; resolved from git identity + the Burin agent on appear.
    @State var authorPrincipals: [AuthorPrincipal] = []

    var body: some View {
        VStack(spacing: 0) {
            // Header with branch name
            header

            Divider()

            // Main content: file list + diff preview
            HSplitView {
                fileList
                    .frame(minWidth: 200, idealWidth: 220)

                diffPreview
                    .frame(minWidth: 250)
            }

            Divider()

            // Commit message + action buttons
            commitArea
        }
        .frame(width: 700, height: 550)
        .onAppear {
            loadData()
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
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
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
                .foregroundColor(.green)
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
                .foregroundColor(.orange)
                .accessibilityHint("Remove every staged file from the index")

                Spacer()
            }
            .padding(.horizontal, BurinSpacing.sm)
            .padding(.vertical, BurinSpacing.xsm)

            Divider()

            let staged = fileChanges.filter { $0.isStaged }
            let unstaged = fileChanges.filter { !$0.isStaged }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Staged section
                    if !staged.isEmpty {
                        sectionHeader(String(localized: "STAGED CHANGES"), count: staged.count, color: .green)
                        ForEach(staged) { change in
                            fileRow(change)
                        }
                    }

                    // Unstaged section
                    if !unstaged.isEmpty {
                        sectionHeader(String(localized: "CHANGES"), count: unstaged.count, color: .orange)
                        ForEach(unstaged) { change in
                            fileRow(change)
                        }
                    }

                    if fileChanges.isEmpty && !isLoading {
                        VStack(spacing: 8) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 24))
                                .foregroundColor(.green)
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
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.3))
    }

    private func sectionHeader(_ title: String, count: Int, color: Color) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(.secondary)
            Text("\(count)")
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(color)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color(nsColor: .separatorColor).opacity(0.1))
    }

    private func fileRow(_ change: GitFileChange) -> some View {
        let isSelected = selectedFilePath == change.path && change.isStaged == (selectedFilePath != nil)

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
                    .foregroundColor(change.isStaged ? .green : .secondary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(change.isStaged ? "Unstage file" : "Stage file")
            .accessibilityHint("Toggle whether this file is included in the next commit")

            // Status badge
            Text(change.status.rawValue)
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(change.status.iconColor)
                .frame(width: 18)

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
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(isSelected ? BurinColors.accentSubtle : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            selectedFilePath = change.path
            loadDiff(for: change)
        }
    }

    // MARK: - Diff Preview

    private var diffPreview: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let path = selectedFilePath {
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
                .background(Color(nsColor: .separatorColor).opacity(0.1))

                Divider()
            }

            if diffText.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.left.and.right.text.vertical")
                        .font(.system(size: 24))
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
        .background(Color(nsColor: .textBackgroundColor))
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
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
            )
            .padding(.horizontal, 12)

            authorModeSelector

            // Action buttons
            HStack(spacing: 10) {
                let stagedCount = fileChanges.filter { $0.isStaged }.count

                if stagedCount > 0 {
                    Text("Staged files: \(stagedCount)")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.green)
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(action: performCommit) {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle")
                            .font(.burin(BurinFontSize.body))
                        Text("Commit")
                            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || stagedCount == 0)

                Button(action: performCommitAndPush) {
                    HStack(spacing: 4) {
                        if isPushing {
                            ProgressView()
                                .scaleEffect(0.5)
                                .frame(width: 12, height: 12)
                        } else {
                            Image(systemName: "arrow.up.circle")
                                .font(.burin(BurinFontSize.body))
                        }
                        Text("Commit & Push")
                            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    }
                }
                .disabled(commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || stagedCount == 0 || isPushing)
                .tint(BurinColors.accent)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .padding(.top, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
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
