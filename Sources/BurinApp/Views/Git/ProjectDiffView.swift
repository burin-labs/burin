//
//  ProjectDiffView.swift
//  burin
//
//  Project-wide diff view with file list sidebar and diff detail area.
//  Supports unified and side-by-side display modes, staging, and discard.
//

import SwiftUI

struct ProjectDiffView: View {
    @StateObject private var model = ProjectDiffModel()
    @ObservedObject var gitService: GitService
    @ObservedObject var themeManager: ThemeManager
    let projectRoot: String
    let onOpenFile: (String, Int) -> Void

    @Environment(\.dismiss) private var dismiss

    var colors: ThemeColors { themeManager.colors }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider().background(colors.panelBorder)

            if model.isLoading && model.changedFiles.isEmpty {
                loadingView
            } else if model.changedFiles.isEmpty {
                emptyView
            } else {
                HSplitView {
                    fileList
                        .frame(minWidth: 200, idealWidth: 260, maxWidth: 350)
                    diffDetail
                }
            }
        }
        .background(colors.editorBackground)
        .frame(minWidth: 900, minHeight: 500)
        .onAppear {
            model.configure(gitService: gitService, projectRoot: projectRoot)
            Task { await model.loadChanges() }
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(BurinColors.accent)

            Text("Project diff")
                .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                .foregroundColor(colors.panelForeground)

            Text("Changed files: \(model.changedFiles.count)")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(colors.editorLineNumber)

            Spacer()

            // Filter picker
            Picker("", selection: $model.filterMode) {
                ForEach(DiffFilterMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 200)
            .hoverElevatedControl()

            // Display mode toggle
                        Button(action: { model.toggleDisplayMode() }, label: {
                Image(systemName: model.displayMode.icon)
                    .font(.burin(BurinFontSize.body))
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .hoverElevatedControl(cornerRadius: 7)
            .help(model.displayMode == .unified ? "Switch to side-by-side" : "Switch to unified")
            .accessibilityLabel(model.displayMode == .unified ? "Switch to side-by-side" : "Switch to unified")

            // Refresh
                        Button(action: { model.refresh() }, label: {
                Image(systemName: "arrow.clockwise")
                    .font(.burin(BurinFontSize.body))
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .hoverElevatedControl(cornerRadius: 7)
            .help("Refresh")
            .accessibilityLabel("Refresh")

            Button("Done") { dismiss() }
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(BurinColors.accent)
                .hoverElevatedControl(cornerRadius: 7)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(colors.panelBackground)
    }

    // MARK: - File list

    private var fileList: some View {
        VStack(spacing: 0) {
            // Search
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.gray)
                TextField("Filter files...", text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.burin(BurinFontSize.bodyLarge))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(colors.editorBackground)

            Divider().background(colors.panelBorder)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.filteredFiles) { file in
                        fileRow(file)
                    }
                }
            }
        }
        .background(colors.panelBackground)
    }

    private func fileRow(_ file: GitFileChange) -> some View {
        let isSelected = model.selectedFile?.path == file.path
        let fileName = URL(fileURLWithPath: file.path).lastPathComponent

        return HStack(spacing: 6) {
            // Status badge
            statusBadge(for: file)

            Image(systemName: fileSymbol(for: file))
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .background(file.status.iconColor)
                .foregroundColor(file.status == .deleted ? .red : colors.editorLineNumber)

            VStack(alignment: .leading, spacing: 1) {
                Text(fileName)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(colors.panelForeground)
                    .lineLimit(1)

                Text(file.path)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(colors.editorLineNumber)
                    .lineLimit(1)
            }

            Spacer()

            if file.isStaged {
                Text("staged")
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .foregroundColor(.green)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(BurinColors.diffAdded)
                    .continuousCornerRadius(BurinCornerRadius.xs)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(isSelected ? BurinColors.accentSubtle : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { model.selectFile(file) }
        .contextMenu {
            if file.isStaged {
                Button("Unstage") { Task { await model.unstageFile(file) } }
            } else {
                Button("Stage") { Task { await model.stageFile(file) } }
            }
            Button("Discard changes", role: .destructive) { Task { await model.discardFile(file) } }
            Divider()
            Button("Open file") { onOpenFile(file.path, 1) }
        }
    }

    // MARK: - Diff detail

    private var diffDetail: some View {
        Group {
            if let file = model.selectedFile {
                VStack(spacing: 0) {
                    // File header
                    HStack(spacing: 6) {
                        Image(systemName: FileIcons.icon(for: URL(fileURLWithPath: file.path).lastPathComponent))
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(FileIcons.color(for: URL(fileURLWithPath: file.path).lastPathComponent))

                        Text(file.path)
                            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                            .foregroundColor(colors.panelForeground)

                        Spacer()

                        if file.isStaged {
                            Button("Unstage") { Task { await model.unstageFile(file) } }
                                .buttonStyle(.plain)
                                .plainButtonHover()
                                .font(.burin(BurinFontSize.body))
                                .foregroundColor(.orange)
                                .hoverElevatedControl(cornerRadius: 7)
                        } else {
                            Button("Stage") { Task { await model.stageFile(file) } }
                                .buttonStyle(.plain)
                                .plainButtonHover()
                                .font(.burin(BurinFontSize.body))
                                .foregroundColor(.green)
                                .hoverElevatedControl(cornerRadius: 7)
                        }

                        Button("Open") {
                            let fullPath = (projectRoot as NSString).appendingPathComponent(file.path)
                            onOpenFile(fullPath, 1)
                        }
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .font(.burin(BurinFontSize.body))
                        .hoverElevatedControl(cornerRadius: 7)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(colors.panelBackground)

                    Divider().background(colors.panelBorder)

                    // Diff content
                    if let hunks = model.fileDiffs[file.path] {
                        if hunks.isEmpty {
                            emptyDiffState(for: file)
                        } else if model.displayMode == .unified {
                            unifiedDiffView(hunks: hunks)
                        } else if let sbsLines = model.fileSideBySide[file.path] {
                            sideBySideDiffView(lines: sbsLines)
                        }
                    } else {
                        ProgressView()
                            .fillFrame()
                            .onAppear { Task { await model.loadDiff(for: file) } }
                    }
                }
            } else {
                Text("Select a file to view its diff")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(colors.editorLineNumber)
                    .fillFrame()
            }
        }
    }

    private func statusBadge(for file: GitFileChange) -> some View {
        Text(file.status.shortBadge)
            .font(.system(size: file.status == .untracked ? 8 : 9, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, file.status == .untracked ? 5 : 0)
            .frame(minWidth: 18, minHeight: 18)
            .background(file.status.iconColor)
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func fileSymbol(for file: GitFileChange) -> String {
        if isDirectoryChange(file) {
            return "folder"
        }
        if file.status == .untracked || file.status == .added {
            return "doc.badge.plus"
        }
        return FileIcons.icon(for: URL(fileURLWithPath: file.path).lastPathComponent)
    }

    private func isDirectoryChange(_ file: GitFileChange) -> Bool {
        let fullPath = (projectRoot as NSString).appendingPathComponent(file.path)
        var isDirectory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func emptyDiffState(for file: GitFileChange) -> some View {
        struct EmptyDiffDetails {
            let title: String
            let subtitle: String
            let symbol: String
        }

        let details: EmptyDiffDetails

        if isDirectoryChange(file) {
            details = EmptyDiffDetails(
                title: "New folder",
                subtitle: "Folders don’t have a line diff. Open it in the file tree to inspect its contents.",
                symbol: "folder.badge.plus"
            )
        } else if file.status == .untracked || file.status == .added {
            details = EmptyDiffDetails(
                title: "New file",
                subtitle: "This path was added, but there isn’t a text patch preview available for it.",
                symbol: "doc.badge.plus"
            )
        } else {
            details = EmptyDiffDetails(
                title: "No textual diff",
                subtitle: "There isn’t a previewable text diff for this selection.",
                symbol: "doc.text.magnifyingglass"
            )
        }

        return VStack(spacing: 10) {
            Image(systemName: details.symbol)
                .font(.system(size: 26, weight: .medium))
                .foregroundColor(colors.editorLineNumber.opacity(0.8))
            Text(details.title)
                .font(.burin(BurinFontSize.headline, weight: .medium))
                .foregroundColor(colors.panelForeground)
            Text(details.subtitle)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(colors.editorLineNumber)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .fillFrame()
        .padding(24)
    }

    // MARK: - State views

    private var loadingView: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text("Loading changes...")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(colors.editorLineNumber)
        }
        .fillFrame()
    }

    private var emptyView: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 36))
                .foregroundColor(.green)
            Text("Working tree clean")
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(colors.editorLineNumber)
            Text("No uncommitted changes")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(colors.editorLineNumber.opacity(0.6))
        }
        .fillFrame()
    }

}
