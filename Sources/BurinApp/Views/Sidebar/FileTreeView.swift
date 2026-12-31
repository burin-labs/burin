//
//  FileTreeView.swift
//  burin
//
//  Left pane: dynamic file tree browser with real directory scanning
//

import SwiftUI
import AppKit
import LSPClient
import os
import BurinCore

private let fileTreeLogger = Logger(subsystem: "com.burin.code", category: "FileTree")

private struct VisibleFileRow: Identifiable {
    let node: FileNode
    let depth: Int
    let isPlaceholder: Bool
    let index: Int
    let blurbRequest: FileTreeBlurbRequest?

    var id: String { isPlaceholder ? node.path + "::placeholder" : node.path }
}

private struct BlurbRefreshKey: Equatable {
    let root: String?
    let paths: [String]
    let changeSequence: Int
    let settingsSequence: Int
    let recheckSequence: Int
}

private struct FileTreeVisibleRowRequests: PreferenceKey {
    static let defaultValue: [Int: FileTreeBlurbRequest] = [:]

    static func reduce(value: inout [Int: FileTreeBlurbRequest], nextValue: () -> [Int: FileTreeBlurbRequest]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

@MainActor
private final class ViewportRequestDebouncer {
    private var task: Task<Void, Never>?
    private var pendingRequests: [FileTreeBlurbRequest]?

    func schedule(_ requests: [FileTreeBlurbRequest], apply: @escaping @MainActor ([FileTreeBlurbRequest]) -> Void) {
        guard pendingRequests != requests else { return }
        task?.cancel()
        pendingRequests = requests
        task = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            apply(requests)
            task = nil
            pendingRequests = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        pendingRequests = nil
    }
}

struct FileTreeView: View {
    @ObservedObject var fileSystem: FileSystemModel
    let selection: SelectedFile
    @Binding var highlightedDirectoryPath: String?

    @State private var blurbSettingsSequence = 0
    @State private var visibleCaptionRecheckSequence = 0
    @State private var completedVisibleCaptionRecheckSequence = 0
    @State private var viewportRequests: [FileTreeBlurbRequest] = []
    @State private var viewportDebouncer = ViewportRequestDebouncer()
    @State private var flattenedRows: [VisibleFileRow] = []
    @StateObject private var blurbCache = FileTreeBlurbCache()

    private var blurbRefreshKey: BlurbRefreshKey {
        BlurbRefreshKey(
            root: fileSystem.fileTreeRootPath,
            paths: viewportRequests.map(\.path),
            changeSequence: fileSystem.fileTreeChangeSequence,
            settingsSequence: blurbSettingsSequence,
            recheckSequence: visibleCaptionRecheckSequence
        )
    }

    private func blurb(for row: VisibleFileRow) -> FileTreeBlurbRecord? {
        guard let request = row.blurbRequest else { return nil }
        return blurbCache.record(
            for: request.path,
            kind: request.kind
        )
    }

    private func flattenedVisibleRows(_ rootNodes: [FileNode]) -> [VisibleFileRow] {
        var rows: [VisibleFileRow] = []
        let root = fileSystem.fileTreeRootPath
        func append(_ node: FileNode, depth: Int) {
            let relativePath = root.flatMap { FileTreePath.relative(node.path, to: $0) }
            rows.append(VisibleFileRow(
                node: node,
                depth: depth,
                isPlaceholder: false,
                index: rows.count,
                blurbRequest: relativePath.map {
                    FileTreeBlurbRequest(path: $0, kind: node.isDirectory ? "dir" : "file")
                }
            ))
            guard node.isDirectory, node.isExpanded, let children = node.children else { return }
            for child in children { append(child, depth: depth + 1) }
            if children.isEmpty {
                rows.append(VisibleFileRow(
                    node: node,
                    depth: depth + 1,
                    isPlaceholder: true,
                    index: rows.count,
                    blurbRequest: nil
                ))
            }
        }
        for node in rootNodes { append(node, depth: 0) }
        return rows
    }

    var body: some View {
        let _ = BodyCounts.note(Self.self)
        VStack(alignment: .leading, spacing: 0) {
            // Header with focused file-tree root and open folder button
            HStack(spacing: 8) {
                Text(fileSystem.focusedRootDisplayName)
                    .font(.headline)
                    .lineLimit(1)

                Spacer()

                Button(action: { fileSystem.openFolderDialog() }, label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.burin(BurinFontSize.headline))
                })
                .buttonStyle(PlainButtonStyle())
                .plainButtonHover()
                .help(L10n.withShortcut(L10n.Tooltip.openFolder, for: .openFolder))
                .accessibilityLabel(L10n.FileTree.openFolder)
                .accessibilityHint(L10n.FileTree.openFolderHint)
            }
            .padding(.horizontal, BurinSpacing.md)
            .padding(.vertical, BurinSpacing.sm)
            .borderBottom()

            if fileSystem.rootPath != nil && fileSystem.workspaceTrustLevel == .untrusted {
                workspaceTrustBanner
            }

            if let workspace = fileSystem.workspace, workspace.allRootPaths.count > 1 {
                workspaceRootStrip(workspace)
            }

            // File tree
            if fileSystem.rootNodes.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    if fileSystem.fileTreeRootPath == nil {
                        Image(systemName: "folder")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary)
                        Text(L10n.FileTree.openFolderToBegin)
                            .foregroundColor(.secondary)
                        BurinActionButton(
                            title: L10n.FileTree.openFolder,
                            systemImage: "folder.badge.plus",
                            isProminent: true,
                            isCompact: true,
                            action: fileSystem.openFolderDialog
                        )
                        .accessibilityHint(L10n.FileTree.openFolderHint)
                    } else if fileSystem.isScanningRoot {
                        ProgressView()
                            .controlSize(.small)
                        Text(L10n.FileTree.loadingFolderContents)
                            .foregroundColor(.secondary)
                    } else {
                        Image(systemName: "folder")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary)
                        Text(L10n.FileTree.emptyFolder)
                            .foregroundColor(.secondary)
                        Text(L10n.FileTree.emptyFolderHint)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .font(.burin(BurinFontSize.body))
                .frame(maxWidth: .infinity)
            } else {
                GeometryReader { viewport in
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(flattenedRows) { row in
                                    if row.isPlaceholder {
                                        placeholder(for: row.node, depth: row.depth)
                                    } else {
                                        FileNodeView(
                                            node: row.node,
                                            fileSystem: fileSystem,
                                            selection: selection,
                                            highlightedDirectoryPath: $highlightedDirectoryPath,
                                            blurb: blurb(for: row),
                                            depth: row.depth
                                        )
                                        .background {
                                            GeometryReader { geometry in
                                                Color.clear.preference(
                                                    key: FileTreeVisibleRowRequests.self,
                                                    value: row.blurbRequest.flatMap { request in
                                                        let frame = geometry.frame(in: .named("fileTreeViewport"))
                                                        return CGRect(origin: .zero, size: viewport.size).intersects(frame)
                                                            ? [row.index: request] : nil
                                                    } ?? [:]
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .coordinateSpace(name: "fileTreeViewport")
                        .onPreferenceChange(FileTreeVisibleRowRequests.self) { visibleRows in
                            guard fileSystem.fileTreeRootPath != nil else {
                                viewportDebouncer.cancel()
                                viewportRequests = []
                                return
                            }
                            let requests = Array(visibleRows
                                .sorted { $0.key < $1.key }
                                .prefix(64)
                                .map(\.value))
                            if requests != viewportRequests {
                                // Scroll geometry can change every frame. Caption work
                                // follows the settled viewport rather than restarting
                                // its task for each intermediate row position.
                                viewportDebouncer.schedule(requests) { settledRequests in
                                    viewportRequests = settledRequests
                                }
                            } else {
                                viewportDebouncer.cancel()
                            }
                        }
                        .background {
                            SelectedRowScroller(selection: selection, rows: flattenedRows, proxy: proxy)
                        }
                    }
                }
            }

            SelectedFileOutline(selection: selection)
        }
        .accessibilityIdentifier("burin.fileTree")
        .onReceive(fileSystem.$rootNodes) { rootNodes in
            flattenedRows = flattenedVisibleRows(rootNodes)
        }
        .onAppear {
            // Reopened sidebars can see an already-scanned tree before the
            // next publisher event. Seed the row projection immediately.
            flattenedRows = flattenedVisibleRows(fileSystem.rootNodes)
            fileSystem.startWatchingFileTree()
            // A sidebar can return with the same tree and viewport after an
            // edit whose filesystem event was missed while it was hidden.
            visibleCaptionRecheckSequence &+= 1
        }
        .onChange(of: fileSystem.fileTreeRootPath) { _, _ in
            flattenedRows = flattenedVisibleRows(fileSystem.rootNodes)
            fileSystem.startWatchingFileTree()
        }
        .onDisappear {
            viewportDebouncer.cancel()
            fileSystem.stopWatchingFileTree()
        }
        .onReceive(NotificationCenter.default.publisher(for: .fileBlurbSettingsChanged)) { _ in
            blurbSettingsSequence += 1
        }
        .task(id: blurbRefreshKey) {
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            let recheckSequence = visibleCaptionRecheckSequence
            let forceVisibleRefresh = recheckSequence != completedVisibleCaptionRecheckSequence
            let root = fileSystem.fileTreeRootPath
            let changeSnapshot = fileSystem.fileTreeChangeSnapshot(for: root)
            let completed = await blurbCache.refresh(
                projectRoot: root,
                visible: viewportRequests,
                changedAbsolutePaths: changeSnapshot.paths,
                forceVisibleRefresh: forceVisibleRefresh,
                settingsSequence: blurbSettingsSequence
            )
            guard !Task.isCancelled else { return }
            if completed {
                fileSystem.acknowledgeFileTreeChanges(
                    through: changeSnapshot.sequence,
                    paths: changeSnapshot.paths
                )
                if forceVisibleRefresh {
                    completedVisibleCaptionRecheckSequence = recheckSequence
                }
            }
            let interval = await Task.detached(priority: .utility) {
                FileBlurbSettings.load().rescanIntervalSeconds
            }.value
            do {
                try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            // Change the task identity to begin the next configured recheck.
            // Viewport-only task restarts keep the sequence unchanged, so they
            // retain normal processed-request deduplication.
            visibleCaptionRecheckSequence &+= 1
        }
    }

    @ViewBuilder
    private func placeholder(for node: FileNode, depth: Int) -> some View {
        if node.isLoadingChildren {
            HStack(spacing: BurinSpacing.xs) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text(L10n.FileTree.loading)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(BurinColors.textMuted)
            }
            .padding(.leading, CGFloat(depth) * 10 + 20)
            .padding(.vertical, BurinSpacing.xxs)
            .accessibilityElement(children: .combine)
        } else {
            HStack(spacing: BurinSpacing.xs) {
                Image(systemName: "folder")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textDimmed)
                Text(L10n.FileTree.emptyFolder)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(BurinColors.textMuted)
            }
            .padding(.leading, CGFloat(depth) * 10 + 20)
            .padding(.vertical, BurinSpacing.xxs)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(L10n.FileTree.emptyFolder)
            .accessibilityHint(L10n.FileTree.emptyFolderHint)
        }
    }

    private func workspaceRootStrip(_ workspace: Workspace) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(workspace.allRootPaths, id: \.self) { path in
                    workspaceRootButton(path: path, workspace: workspace)
                }
            }
            .padding(.horizontal, BurinSpacing.md)
            .padding(.vertical, BurinSpacing.xs)
        }
        .background(BurinColors.surfaceChrome)
        .borderBottom()
        .accessibilityIdentifier("burin.workspaceRoots")
    }

    private func workspaceRootButton(path: String, workspace: Workspace) -> some View {
        let isSelected = fileSystem.fileTreeRootPath == path
        let mountMode = workspace.additionalRoots.first { $0.path == path }?.mountMode
        return Button {
            fileSystem.focusWorkspaceRoot(path: path)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: path == workspace.primary.path ? "folder.fill" : "folder")
                    .font(.burin(BurinFontSize.caption))
                Text(rootDisplayName(path))
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                if mountMode == .readOnly {
                    Image(systemName: "eye")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(isSelected ? BurinColors.accent : BurinColors.textMuted)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                    .fill(isSelected ? BurinColors.accentWash : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .help(path)
        .accessibilityLabel("Focus \(rootDisplayName(path))")
        .accessibilityHint("Switches the file tree to this workspace root")
    }

    private func rootDisplayName(_ path: String) -> String {
        let name = URL(fileURLWithPath: path, isDirectory: true).lastPathComponent
        return name.isEmpty ? path : name
    }

    private var workspaceTrustBanner: some View {
        let concern = WorkspaceTrustReadiness.untrustedConcern(
            projectRoot: fileSystem.rootPath ?? ""
        )
        // The action sits under the message so a narrow sidebar does not
        // squeeze the message into a tall column beside the button.
        return VStack(alignment: .leading, spacing: BurinSpacing.xsm) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(.orange)

                Text(concern.summary)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                fileSystem.trustCurrentWorkspace()
            } label: {
                Label("Trust this folder", systemImage: "checkmark.shield")
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
            }
            .buttonStyle(.burinStandard)
            .controlSize(.small)
            .help(concern.remedy)
            .accessibilityHint(concern.remedy)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .background(BurinColors.warningSubtle)
        .borderBottom()
    }
}

/// The outline under the tree. It follows the selected file and the caret by
/// itself, so neither redraws the tree.
private struct SelectedFileOutline: View {
    let selection: SelectedFile
    @State private var symbols: [LSPDocumentSymbol] = []
    @State private var currentLine = 1

    var body: some View {
        VStack(spacing: 0) {
            if !symbols.isEmpty {
                Divider()
                DocumentOutlineView(symbols: symbols, currentLine: currentLine, filePath: selection.path)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorCursorMoved)) { notification in
            if let line = notification.userInfo?["line"] as? Int {
                currentLine = line
            }
        }
        .task(id: selection.path) {
            guard let path = selection.path else {
                symbols = []
                return
            }
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let answer = await LSPManager.shared.documentSymbolsHierarchical(path: path)
            guard !Task.isCancelled else {
                fileTreeLogger.debug("Skipped outline symbol update for cancelled selection")
                return
            }
            symbols = answer
        }
    }
}

/// Scrolls the tree to the selected file, once its row has loaded.
private struct SelectedRowScroller: View {
    let selection: SelectedFile
    let rows: [VisibleFileRow]
    let proxy: ScrollViewProxy
    /// A selected file whose folder is still loading.
    @State private var awaitedPath: String?

    var body: some View {
        Color.clear
            .onChange(of: selection.path) { _, newPath in
                awaitedPath = newPath.flatMap { hasRow(for: $0) ? nil : $0 }
                if let newPath, awaitedPath == nil { scroll(to: newPath) }
            }
            .onChange(of: awaitedPath.map(hasRow) ?? false) { _, hasArrived in
                guard hasArrived, let path = awaitedPath else { return }
                awaitedPath = nil
                scroll(to: path)
            }
    }

    private func hasRow(for path: String) -> Bool { rows.contains { $0.id == path } }

    private func scroll(to path: String) {
        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(path, anchor: .center) }
    }
}

/// A row's fill. Only this redraws when the selection moves.
private struct FileRowBackground: View {
    let selection: SelectedFile
    let path: String
    let isHighlightedDirectory: Bool
    let isHovered: Bool

    var body: some View {
        let isSelected = selection.path == path
        RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
            .fill(
                isHighlightedDirectory
                    ? BurinColors.accentWash
                    : isSelected
                        ? BurinColors.diffChanged
                        : isHovered
                            ? BurinColors.surfaceSubtle
                            : Color.clear
            )
            .shadow(color: isHovered && !isHighlightedDirectory && !isSelected ? .black.opacity(0.06) : .clear, radius: 2, y: 1)
    }
}

struct FileNodeView: View {
    let node: FileNode
    /// For actions only. The tree passes each row the values it draws.
    let fileSystem: FileSystemModel
    let selection: SelectedFile
    @Binding var highlightedDirectoryPath: String?
    let blurb: FileTreeBlurbRecord?
    let depth: Int

    @State private var showRenameAlert = false
    @State private var showNewFileAlert = false
    @State private var showNewFolderAlert = false
    @State private var showDeleteConfirm = false
    @State private var inputName = ""
    @State private var isHovered = false
    @State private var didFirePress = false
    @State private var operationError: String?

    /// Whether this node is inside the highlighted directory (the target or a descendant)
    private var isHighlightedDirectory: Bool {
        guard let highlighted = highlightedDirectoryPath else { return false }
        return node.path == highlighted || node.path.hasPrefix(highlighted + "/")
    }

    private var relativePath: String {
        guard let root = fileSystem.fileTreeRootPath,
              let relativePath = FileTreePath.relative(node.path, to: root) else { return node.path }
        return relativePath
    }

    private var tooltipText: String {
        guard let blurb else { return "\(node.name)\n\(relativePath)" }
        let mark = blurb.provenance == "model" ? "✦ " : ""
        return "\(node.name)\n\(relativePath)\n\(mark)\(blurb.blurb)"
    }

    private var blurbAccessibilityHint: String {
        guard let blurb else { return relativePath }
        let source = blurb.provenance == "model" ? "Generated summary. " : ""
        return "\(relativePath). \(source)\(blurb.blurb)"
    }

    private func activateNode() {
        if node.isDirectory {
            withAnimation(.easeInOut(duration: 0.12)) {
                fileSystem.toggleExpanded(node: node)
            }
        } else {
            selection.path = node.path
            NotificationCenter.default.post(
                name: .fileTreeOpenPreview,
                object: nil,
                userInfo: ["path": node.path]
            )
        }
    }

    var body: some View {
        let _ = BodyCounts.note(Self.self)
        VStack(alignment: .leading, spacing: 0) {
            // This node
            HStack(spacing: 4) {
                if node.isDirectory {
                    Image(systemName: node.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.textDimmed)
                        .frame(width: 12)
                    Image(systemName: node.isExpanded ? "folder.fill" : "folder")
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(BurinColors.accent)
                } else {
                    Spacer().frame(width: 12)
                    Image(systemName: iconForFile(node.name))
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(colorForFile(node.name))
                }

                // The end of a long name tells files apart; the tooltip has all of it.
                Text(node.name)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 0)

                if node.isDirectory && node.isExpanded && node.isLoadingChildren {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                        .tint(BurinColors.accent)
                        .accessibilityLabel(L10n.FileTree.loadingFolderContents)
                }
            }
            .padding(.leading, CGFloat(depth) * 10 + 8)
            .padding(.vertical, 4)
            .padding(.trailing, 8)
            .background(
                FileRowBackground(
                    selection: selection,
                    path: node.path,
                    isHighlightedDirectory: isHighlightedDirectory,
                    isHovered: isHovered
                )
            )
            .animation(.easeInOut(duration: 0.1), value: isHovered)
            .contentShape(Rectangle())
            .onHover { hovering in isHovered = hovering }
            .help(tooltipText)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(node.isDirectory ? L10n.Accessibility.folder(node.name) : L10n.Accessibility.file(node.name))
            .accessibilityHint(blurbAccessibilityHint)
            .accessibilityValue(node.isDirectory
                ? (node.isExpanded ? L10n.Accessibility.expanded : L10n.Accessibility.collapsed)
                : "")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { activateNode() }
            .onTapGesture(count: 2) {
                if !node.isDirectory {
                    // Double-click opens as permanent tab
                    NotificationCenter.default.post(
                        name: .fileTreeOpenPermanent,
                        object: nil,
                        userInfo: ["path": node.path]
                    )
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        // Fire on mouseDown for instant feedback — no waiting
                        // for double-tap disambiguation like .onTapGesture does.
                        guard !didFirePress else { return }
                        didFirePress = true
                        activateNode()
                    }
                    .onEnded { _ in
                        didFirePress = false
                    }
            )
            .contextMenu {
                if node.isDirectory {
                    Button(L10n.FileTree.newFile) {
                        inputName = ""
                        showNewFileAlert = true
                    }
                    Button(L10n.FileTree.newFolder) {
                        inputName = ""
                        showNewFolderAlert = true
                    }
                    Divider()
                }

                Button(L10n.FileTree.rename) {
                    inputName = node.name
                    showRenameAlert = true
                }

                Button(L10n.FileTree.duplicate) {
                    if let newPath = fileSystem.duplicateItem(at: node.path) {
                        if !FileNode(id: newPath, name: "", path: newPath, isDirectory: false).isDirectory {
                            selection.path = newPath
                        }
                    }
                }

                Divider()

                Button(L10n.FileTree.revealInFinder) {
                    NSWorkspace.shared.selectFile(node.path, inFileViewerRootedAtPath: "")
                }

                Button(L10n.FileTree.copyPath) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(node.path, forType: .string)
                }

                if !node.isDirectory {
                    Button(L10n.FileTree.copyRelativePath) {
                        if let root = fileSystem.fileTreeRootPath,
                           let relative = FileTreePath.relative(node.path, to: root) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(relative, forType: .string)
                        }
                    }
                }

                Divider()

                Button(L10n.FileTree.moveToTrash, role: .destructive) {
                    showDeleteConfirm = true
                }

                Divider()

                Button(L10n.FileTree.openCanvas) {
                    NotificationCenter.default.post(
                        name: .openCanvas,
                        object: nil,
                        userInfo: ["path": node.path]
                    )
                }
                Button(L10n.FileTree.newCanvas) {
                    NotificationCenter.default.post(
                        name: .createCanvas,
                        object: nil,
                        userInfo: ["path": node.path]
                    )
                }
            }
            .alert(L10n.Dialog.newFile, isPresented: $showNewFileAlert) {
                TextField(L10n.FileTree.fileNamePlaceholder, text: $inputName)
                Button(L10n.Dialog.create) {
                    if !inputName.isEmpty {
                        if fileSystem.createFile(named: inputName, in: node.path) {
                            let newPath = (node.path as NSString).appendingPathComponent(inputName)
                            selection.path = newPath
                        } else {
                            operationError = L10n.FileTree.createFileFailed(inputName)
                        }
                    }
                }
                Button(L10n.Dialog.cancel, role: .cancel) {}
            }
            .alert(L10n.Dialog.newFolder, isPresented: $showNewFolderAlert) {
                TextField(L10n.FileTree.folderNamePlaceholder, text: $inputName)
                Button(L10n.Dialog.create) {
                    if !inputName.isEmpty {
                        if !fileSystem.createFolder(named: inputName, in: node.path) {
                            operationError = L10n.FileTree.createFolderFailed(inputName)
                        }
                    }
                }
                Button(L10n.Dialog.cancel, role: .cancel) {}
            }
            .alert(L10n.Dialog.rename, isPresented: $showRenameAlert) {
                TextField(L10n.FileTree.renamePlaceholder, text: $inputName)
                Button(L10n.Common.rename) {
                    if !inputName.isEmpty && inputName != node.name {
                        if let newPath = fileSystem.renameItem(at: node.path, to: inputName) {
                            if selection.path == node.path {
                                selection.path = newPath
                            }
                        } else {
                            operationError = L10n.FileTree.renameFailed(inputName)
                        }
                    }
                }
                Button(L10n.Dialog.cancel, role: .cancel) {}
            }
            .alert(L10n.FileTree.deleteConfirmation(node.name), isPresented: $showDeleteConfirm) {
                Button(L10n.Dialog.delete, role: .destructive) {
                    let wasSelected = selection.path == node.path
                    if wasSelected {
                        selection.path = nil
                    }
                    if !fileSystem.deleteItem(at: node.path) {
                        if wasSelected {
                            selection.path = node.path
                        }
                        operationError = L10n.FileTree.deleteFailed(node.name)
                    }
                }
                Button(L10n.Dialog.cancel, role: .cancel) {}
            } message: {
                Text(node.isDirectory
                    ? L10n.FileTree.folderDeleteWarning
                    : L10n.FileTree.fileDeleteWarning)
            }
            .alert(
                L10n.FileTree.operationFailedTitle,
                isPresented: Binding(
                    get: { operationError != nil },
                    set: { presented in
                        if !presented { operationError = nil }
                    }
                ),
                presenting: operationError
            ) { _ in
                Button(L10n.Common.dismiss, role: .cancel) {}
            } message: { message in
                Text(message)
            }

        }
    }

    private static let fileExtIcons: [String: String] = [
        "swift": "swift", "ts": "t.square", "tsx": "t.square",
        "js": "j.square", "jsx": "j.square", "json": "curlybraces",
        "md": "doc.text", "txt": "doc.text", "yml": "list.bullet",
        "yaml": "list.bullet", "py": "p.square", "html": "globe",
        "css": "globe", "sh": "terminal", "zsh": "terminal",
        "bash": "terminal", "gitignore": "eye.slash",
        "zig": "z.square", "zon": "z.square",
        "ex": "e.square", "exs": "e.square",
        "lua": "l.square", "hs": "h.square", "lhs": "h.square",
        "r": "r.square", "rmd": "r.square"
    ]

    private func iconForFile(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        return Self.fileExtIcons[ext] ?? "doc"
    }

    private func colorForFile(_ name: String) -> Color {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return .orange
        case "ts", "tsx": return BurinColors.info
        case "js", "jsx": return .yellow
        case "json": return .green
        case "md", "txt": return .gray
        case "py": return .cyan
        case "zig", "zon": return .orange
        case "ex", "exs": return BurinColors.accent
        case "lua": return BurinColors.info
        case "hs", "lhs": return BurinColors.accent
        case "r", "rmd": return BurinColors.info
        default: return .gray
        }
    }
}

extension View {
    func borderBottom() -> some View {
        VStack(spacing: 0) {
            self
            Divider()
        }
    }
}
