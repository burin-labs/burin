//
//  EditorActions.swift
//  burin
//
//  Action methods and helpers for EditorView: file operations, tab management,
//  workspace state, git actions, and conversation configuration.
//

import SwiftUI
import LSPClient
import CanvasCore
import BurinCore
import os

private let editorActionsLogger = Logger(subsystem: "com.burin.code", category: "EditorActions")

extension EditorView {
    // MARK: - Save & Edit Actions

    func acceptPendingEditsAndSave() {
        // Auto-accept any pending AI edits for the current file
        if let path = selectedFilePath {
            let pending = pendingEditsManager.pendingEdits.filter {
                $0.filePath == path && $0.status == .pending
            }
            for edit in pending {
                pendingEditsManager.acceptEdit(id: edit.id)
            }
        }
        if let path = selectedFilePath, openDocuments[path] != nil {
            Task { await saveDocument(at: path) }
        }
    }

    func saveDocument(at path: String, closeAfterSave: Bool = false) async {
        guard let doc = openDocuments[path] else { return }
        if doc.isUntitledDraft {
            requestFirstSaveName(for: path, closeAfterSave: closeAfterSave)
            return
        }
        await saveWithFormatting(doc: doc, path: path)
        if closeAfterSave {
            guard !doc.hasUnsavedChanges else { cancelTabClosures(); return }
            removeClosedTab(path: path)
            continueClosingTabs()
        }
    }

    func saveWithFormatting(doc: DocumentModel, path: String) async {
        let formatter = FormatterService.shared
        doc.willSave.send()

        // Trim trailing whitespace before saving
        if formatter.trimTrailingWhitespace {
            let trimmed = formatter.trimTrailingWhitespaceFromLines(doc.content)
            if trimmed != doc.content {
                doc.change(to: trimmed, basedOn: doc.content)
            }
        }

        guard await doc.save() else { return }

        // Run language formatter if enabled
        guard formatter.formatOnSave else { return }

        let languageId = ProjectStateManager.shared.effectiveLanguageId(forPath: path)
        do {
            try await doc.format { try await formatter.format(filePath: path, languageId: languageId) }
        } catch {
            NotificationManager.shared.addNotification(
                .warning("Format failed: \(error.localizedDescription)")
            )
        }
    }

    // MARK: - Tab Navigation

    func switchToAdjacentTab(offset: Int) {
        let fileTabs = sortedPinnedTabs + sortedUnpinnedTabs
        guard !fileTabs.isEmpty else { return }

        if isHomeTabOpen, isHomeTabActive {
            openToType(offset >= 0 ? fileTabs.first : fileTabs.last)
            return
        }

        guard let current = selectedFilePath,
              let idx = fileTabs.firstIndex(of: current) else { return }
        let newIdx = idx + offset
        if isHomeTabOpen, !fileTabs.indices.contains(newIdx) {
            activateHomeDashboard()
        } else {
            openToType(fileTabs[(newIdx + fileTabs.count) % fileTabs.count])
        }
    }

    // MARK: - File & Tab Management

    /// Ensure a document is loaded and tracked for the given path.
    @discardableResult
    func ensureDocumentLoaded(for path: String) -> Bool {
        do {
            let document = try openDocuments.open(path)
            if let root = fileSystem.rootPath { document.projects.insert(root) }
        } catch {
            NotificationManager.shared.addNotification(.error("Could not open \(error.fileName)", detail: error.reason))
            if selectedFilePath == path { selectedFilePath = openTabPaths.last }
            return false
        }
        if !openTabPaths.contains(path) { openTabPaths.append(path) }
        return true
    }

    func restoreRecoveredFiles(_ files: [RecoverableFile], of offered: [RecoverableFile]) {
        var restored: [String] = []
        for file in files {
            let path = file.destination(openDocuments: OpenDocuments.everywhere)
            openFile(at: path)
            guard let doc = openDocuments[path] else { continue }
            // One step, so that Undo brings back what was there.
            if !doc.content.isSameText(as: file.cachedContent) {
                doc.change(to: file.cachedContent, basedOn: doc.content)
            }
            if file.isDraft { doc.markAsUnsavedDraft() }
            restored.append(path)
        }
        if let first = restored.first { selectedFilePath = first }
        // The text has a new copy before the old one goes.
        UnsavedChangesManager.shared.updateCrashCopies()
        CrashCopies.shared.restored(files, of: offered)
    }

    func openFile(at path: String) {
        // If this file is being opened permanently, promote it from preview if needed
        if previewTabPath == path {
            previewTabPath = nil
        }
        ensureDocumentLoaded(for: path)
    }

    /// Open a file in preview mode (single-click from file tree).
    /// If there's already a preview tab, replace it.
    func openFileAsPreview(at path: String) {
        // If already open as a permanent tab, just select it
        if openTabPaths.contains(path) && previewTabPath != path {
            openToType(path)
            return
        }
        guard ensureDocumentLoaded(for: path) else { return }

        // Close existing preview tab if different
        if let existing = previewTabPath, existing != path {
            if openDocuments[existing]?.hasUnsavedChanges == true {
                promotePreviewTab()
            } else {
                removeClosedTab(path: existing)
            }
        }

        // Open the new file as preview
        previewTabPath = path
        openToType(path)
    }

    /// Promote the current preview tab to a permanent tab.
    func promotePreviewTab() {
        previewTabPath = nil
    }

    func closeTab(path: String) {
        if pinnedTabPaths.contains(path) {
            HoverTooltipWindow.showAnswer(String(localized: "This tab is pinned. Unpin it to close it."))
            return
        }
        requestTabClosures([path])
    }

    private func removeClosedTab(path: String) {
        openTabPaths.removeAll { $0 == path }
        pinnedTabPaths.remove(path)
        if previewTabPath == path { previewTabPath = nil }
        openDocuments.close(path)
        if selectedFilePath == path { openToType(openTabPaths.last) }
        tabCloseRequest?.paths.removeAll { $0 == path }
    }

    private func requestTabClosures(_ paths: [String]) {
        guard tabCloseRequest == nil else { return }
        tabCloseRequest = TabCloseRequest(paths: paths.filter { !pinnedTabPaths.contains($0) },
                                          originalSelection: selectedFilePath)
        continueClosingTabs()
    }

    func continueClosingTabs() {
        while let path = tabCloseRequest?.paths.first {
            if openDocuments[path]?.hasUnsavedChanges == true {
                selectedFilePath = path
                DispatchQueue.main.async {
                    if tabCloseRequest != nil { activeEditorAlert = .saveChanges }
                }
                return
            }
            removeClosedTab(path: path)
        }
        if let original = tabCloseRequest?.originalSelection, openTabPaths.contains(original) {
            openToType(original)
        }
        tabCloseRequest = nil
    }

    func cancelTabClosures() {
        tabCloseRequest = nil
        activeEditorAlert = nil
    }

    func discardTabAndContinue() {
        if let path = unsavedAlertPath { removeClosedTab(path: path) }
        continueClosingTabs()
    }

    func closeOtherTabs(keeping path: String) {
        openToType(path)
        requestTabClosures(openTabPaths.filter { $0 != path })
    }

    func closeTabsToLeft(of path: String) {
        guard let idx = openTabPaths.firstIndex(of: path) else { return }
        requestTabClosures(Array(openTabPaths[..<idx]))
    }

    func closeTabsToRight(of path: String) {
        guard let idx = openTabPaths.firstIndex(of: path) else { return }
        requestTabClosures(Array(openTabPaths[(idx + 1)...]))
    }

    func closeAllTabs() {
        requestTabClosures(openTabPaths)
    }

    // MARK: - New Untitled File

    func createNewUntitledFile() {
        let resolvedSelectedPath = selectedFilePath.map(fileSystem.resolvePath(_:))
        let path = UntitledFilePlanner.nextUntitledPath(
            selectedFilePath: resolvedSelectedPath,
            projectRoot: fileSystem.rootPath,
            // A name in use in another window would open that window's file.
            openDocumentPaths: Set(OpenDocuments.everywhere.keys)
        )
        openFile(at: path)
        openDocuments[path]?.markAsUnsavedDraft()
        openToType(path)
    }

    // MARK: - New File with Content (from AI Apply)

    func createNewFileWithContent(_ content: String, language: String) {
        let ext = Self.fileExtension(forLanguage: language)
        let resolvedSelectedPath = selectedFilePath.map(fileSystem.resolvePath(_:))
        let path = UntitledFilePlanner.nextUntitledPath(
            selectedFilePath: resolvedSelectedPath,
            projectRoot: fileSystem.rootPath,
            // A name in use in another window would open that window's file.
            openDocumentPaths: Set(OpenDocuments.everywhere.keys),
            preferredExtension: ext
        )
        openFile(at: path)
        openDocuments[path]?.change(to: content, basedOn: "")
        openDocuments[path]?.markAsUnsavedDraft()
        openToType(path)
    }

    private static func fileExtension(forLanguage language: String) -> String {
        let lang = language.lowercased()
        let map: [String: String] = [
            "swift": ".swift", "python": ".py", "py": ".py",
            "javascript": ".js", "js": ".js", "typescript": ".ts", "ts": ".ts",
            "tsx": ".tsx", "jsx": ".jsx",
            "rust": ".rs", "go": ".go", "java": ".java",
            "c": ".c", "cpp": ".cpp", "c++": ".cpp",
            "ruby": ".rb", "rb": ".rb",
            "html": ".html", "css": ".css", "json": ".json",
            "yaml": ".yaml", "yml": ".yaml",
            "shell": ".sh", "bash": ".sh", "sh": ".sh", "zsh": ".zsh",
            "sql": ".sql", "markdown": ".md", "md": ".md",
            "xml": ".xml", "toml": ".toml"
        ]
        return map[lang] ?? ""
    }

    // MARK: - Save All

    func saveAllOpenFiles() {
        let draftPaths = openDocuments.all.compactMap { path, doc in
            doc.hasUnsavedChanges && doc.isUntitledDraft ? path : nil
        }
        if let firstDraftPath = draftPaths.first {
            requestFirstSaveName(for: firstDraftPath, closeAfterSave: false)
            if draftPaths.count > 1 {
                NotificationManager.shared.addNotification(
                    .info("Name untitled drafts before Save All can finish")
                )
            }
        }
        for (path, doc) in openDocuments.all where doc.hasUnsavedChanges && !doc.isUntitledDraft {
            Task { await saveWithFormatting(doc: doc, path: path) }
        }
    }

    func requestFirstSaveName(for draftPath: String, closeAfterSave: Bool) {
        firstSaveDraftPath = draftPath
        firstSaveFileName = URL(fileURLWithPath: draftPath).lastPathComponent
        firstSaveShouldCloseAfter = closeAfterSave
        showFirstSavePrompt = true
    }

    func completeFirstSavePrompt() async {
        guard let draftPath = firstSaveDraftPath,
              let doc = openDocuments[draftPath] else {
            showFirstSavePrompt = false
            firstSaveDraftPath = nil
            firstSaveShouldCloseAfter = false
            return
        }

        let targetPath = UntitledFilePlanner.resolvedFirstSavePath(
            draftPath: draftPath,
            proposedFileName: firstSaveFileName
        )
        if targetPath != draftPath && FileManager.default.fileExists(atPath: targetPath) {
            NotificationManager.shared.addNotification(
                .error("Save failed", detail: "\(URL(fileURLWithPath: targetPath).lastPathComponent) already exists.")
            )
            return
        }

        let shouldCloseAfterSave = firstSaveShouldCloseAfter
        remapDraftDocument(from: draftPath, to: targetPath)
        showFirstSavePrompt = false
        firstSaveDraftPath = nil
        firstSaveShouldCloseAfter = false

        await saveWithFormatting(doc: doc, path: targetPath)

        let directory = (targetPath as NSString).deletingLastPathComponent
        fileSystem.refreshDirectory(path: directory)
        fileSystem.revealFile(path: targetPath)

        if shouldCloseAfterSave {
            guard !doc.hasUnsavedChanges else { cancelTabClosures(); return }
            removeClosedTab(path: targetPath)
            continueClosingTabs()
        }
    }

    private func remapDraftDocument(from oldPath: String, to newPath: String) {
        guard let doc = openDocuments[oldPath] else { return }
        doc.prepareForFirstSave(at: newPath)
        OpenDocuments.rename(oldPath, to: newPath)
        editorActionsLogger.info(
            "Promoted untitled draft from \(oldPath, privacy: .private(mask: .hash)) to \(newPath, privacy: .private(mask: .hash))"
        )
    }

    /// A draft got its name, here or in the question asked before closing.
    func followRename(from oldPath: String, to newPath: String) {
        openTabPaths = openTabPaths.filter { $0 != newPath }.map { $0 == oldPath ? newPath : $0 }
        tabCloseRequest?.paths = tabCloseRequest?.paths.map { $0 == oldPath ? newPath : $0 } ?? []

        if pinnedTabPaths.contains(oldPath) {
            pinnedTabPaths.remove(oldPath)
            pinnedTabPaths.insert(newPath)
        }
        if previewTabPath == oldPath {
            previewTabPath = newPath
        }
        if selectedFilePath == oldPath {
            selectedFilePath = newPath
        }
        caret.rename(oldPath, to: newPath)
        if let session = mergeConflictSessions.removeValue(forKey: oldPath) {
            mergeConflictSessions[newPath] = session
        }
        // At once: the window or Burin may close right after this.
        if let workspace = fileSystem.workspace, restoredRoot == workspace.primary.path {
            workspaceManager.saveImmediately(state: currentWorkspaceState(), for: workspace)
        }
    }

    // MARK: - Utilities

    func relativePath(for path: String) -> String {
        guard let root = fileSystem.rootPath else { return path }
        if path.hasPrefix(root) {
            let relative = String(path.dropFirst(root.count))
            return relative.hasPrefix("/") ? String(relative.dropFirst()) : relative
        }
        return path
    }

    func isMarkdownFile(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return ext == "md" || ext == "markdown"
    }

    // MARK: - Merge conflict session

    func mergeConflictSession(for path: String, content: String) -> MergeConflictSession {
        if let existing = mergeConflictSessions[path] {
            return existing
        }
        let session = MergeConflictSession(content: content, filePath: path)
        mergeConflictSessions[path] = session
        return session
    }

    // MARK: - Diff View

    @ViewBuilder
    var diffViewSheet: some View {
        if let path = selectedFilePath, let root = fileSystem.rootPath {
            GitDiffView(
                filePath: path,
                projectRoot: root,
                gitService: gitService,
                themeManager: themeManager
            )
            .frame(minWidth: 900, minHeight: 500)
        } else {
            Text("No file selected")
                .frame(width: 300, height: 100)
        }
    }

    // MARK: - Empty State

    /// Centered when it fits; scrolls in a short window instead of making the
    /// center column taller than the window.
    var emptyState: some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 12) {
                    if fileSystem.rootPath == nil {
                        WelcomeScreenView(
                            colors: colors,
                            recentProjects: recentProjects,
                            onOpenFolder: { fileSystem.openFolderDialog() },
                            onOpenProject: { path in fileSystem.openFolder(at: path) },
                            onNewProject: { showNewProjectWizard = true },
                            onShowOnboarding: { showOnboarding = true },
                            availableHeight: proxy.size.height
                        )
                    } else {
                        projectLandingState
                    }
                }
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
        .background(colors.editorBackground)
    }

    @ViewBuilder
    private var projectLandingState: some View {
        if isOpeningProject {
            // One quiet line while the project opens; the landing's title,
            // version, and hints wait until there is something to act on.
            HStack(spacing: BurinSpacing.xsm) {
                ProgressView().controlSize(.small)
                Text(L10n.ProjectLanding.opening)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(colors.editorLineNumber)
            }
            .padding(24)
        } else {
            projectLandingContent
        }
    }

    private var projectLandingContent: some View {
        VStack(spacing: 18) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 34))
                .foregroundColor(BurinColors.accent.opacity(0.85))

            Text(L10n.ProjectLanding.title(fileSystem.projectName))
                .font(.burin(BurinFontSize.title, weight: .semibold))
                .foregroundColor(colors.editorForeground)

            Text(L10n.ProjectLanding.version(appVersionString))
                .font(.burin(BurinFontSize.body))
                .foregroundColor(colors.editorLineNumber.opacity(0.8))

            if !projectLandingSuggestions.isEmpty {
                VStack(spacing: 10) {
                    Text(L10n.ProjectLanding.suggestedFiles)
                        .font(.burin(BurinFontSize.subheadline, weight: .medium))
                        .foregroundColor(colors.panelForeground)
                    Text(L10n.ProjectLanding.suggestedFilesHint)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(colors.editorLineNumber)

                    HStack(spacing: 12) {
                        ForEach(projectLandingSuggestions, id: \.self) { path in
                            ProjectLandingFileButton(
                                path: path,
                                projectRoot: fileSystem.rootPath,
                                colors: colors,
                                action: {
                                    openFile(at: path)
                                    openToType(path)
                                }
                            )
                        }
                    }
                    .frame(maxWidth: 780)
                }
            } else {
                Text(L10n.ProjectLanding.noSuggestions)
                    .font(.burin(BurinFontSize.subheadline))
                    .foregroundColor(colors.editorLineNumber)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            Text(L10n.ProjectLanding.quickOpenHint)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(colors.editorLineNumber.opacity(0.6))
        }
        .padding(24)
    }

    // MARK: - Breadcrumb Navigation

    func handleBreadcrumbTap(_ segment: BreadcrumbSegment, currentFilePath: String) {
        guard segment.fullPath != nil else { return }
        switch segment.kind {
        case .folder, .project:
            // Reveal the folder in the sidebar by expanding it
            fileSystem.revealFile(path: currentFilePath)
        case .file:
            // Already viewing this file — no-op
            break
        case .scope:
            // Could scroll to scope in future — no-op for now
            break
        }
    }

    func handleBreadcrumbSiblingSelected(_ path: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return }
        if isDir.boolValue {
            fileSystem.revealDirectory(path: path)
            highlightedDirectoryPath = path
        } else {
            fileSystem.revealFile(path: path)
            openFile(at: path)
            openToType(path)
        }
    }

    // MARK: - Git Actions

    func handleGitPush() {
        Task {
            do {
                try await gitService.push()
                if let root = fileSystem.rootPath {
                    gitService.refresh(projectRoot: root)
                }
                NotificationManager.shared.addNotification(.success("Pushed successfully"))
            } catch {
                showFailure(String(localized: "Push failed"), error)
            }
        }
    }

    func handleGitPull() {
        Task {
            do {
                try await gitService.pull()
                if let root = fileSystem.rootPath {
                    gitService.refresh(projectRoot: root)
                }
                NotificationManager.shared.addNotification(.success("Pulled successfully"))
            } catch {
                showFailure(String(localized: "Pull failed"), error)
            }
        }
    }

    /// For something the person asked for, over the window they asked in.
    private func showFailure(_ title: String, _ error: Error) {
        guard let window = services.window else {
            return NotificationManager.shared.addNotification(.error(title, detail: error.localizedDescription))
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window)
    }

    // MARK: - Workspace State Persistence

    func currentWorkspaceState() -> WorkspaceState {
        let tabStates = openTabPaths.map { path in
            WorkspaceState.TabState(
                filePath: path,
                cursorPosition: caret.linesByPath[path],
                scrollOffset: nil
            )
        }
        return WorkspaceState(
            openTabPaths: openTabPaths,
            selectedFilePath: selectedFilePath,
            expandedDirectoryPaths: Array(fileSystem.expandedDirectoryPaths).sorted(),
            fileTreeWidth: Double(paneSizes.fileTree),
            llmPanelWidth: Double(paneSizes.assistant),
            terminalHeight: Double(paneSizes.terminal),
            showTerminal: showTerminal,
            showLLMPanel: showLLMPanel,
            showMinimap: true,
            splitPanes: nil,
            pinnedTabPaths: Array(pinnedTabPaths),
            previewTabPath: previewTabPath,
            tabStates: tabStates,
            openCanvasIds: openCanvases.map { $0.canvasId },
            activeCanvasId: activeCanvasId,
            isHomeTabOpen: isHomeTabOpen,
            isHomeTabActive: isHomeTabActive,
            lastSaved: Date()
        )
    }

    func saveWorkspaceState() {
        guard let workspace = fileSystem.workspace else { return }
        // Until the last tabs are back, saving would lose them.
        if restoredRoot == workspace.primary.path { workspaceManager.save(state: currentWorkspaceState(), for: workspace) }
        UnsavedChangesManager.shared.updateCrashCopies()
    }

    /// Keeps a project's tabs for next time and closes them.
    func leaveProjectTabs(of workspace: Workspace?) {
        if let workspace {
            if restoredRoot == workspace.primary.path {
                // At once, because this project may be the next one opened again.
                workspaceManager.saveImmediately(state: currentWorkspaceState(), for: workspace)
            }
            resetEditorStateForWorkspaceSwitch()
            gitHubService.leave(workspace.primary.path)
        }
        restoredRoot = nil
    }

    /// Brings a project's last tabs back, once, however often and from whichever
    /// mode it is opened. They come back behind what the user opened meanwhile.
    func bringBackProjectTabs(of root: String) {
        guard restoredRoot != root, fileSystem.workspace?.primary.path == root else { return }
        restoreWorkspaceState()
        restoredRoot = root
        saveWorkspaceState()
    }

    private func restoreWorkspaceState() {
        guard let workspace = fileSystem.workspace,
              let state = workspaceManager.load(for: workspace) else { return }
        let root = workspace.primary.path
        // A file asked for from outside Burin opens right after this.
        let isFileComing = conversation.pendingSystemIntegrationAction?.action.opensSpecificFile(inProject: root) == true
        let canSelect = hasNothingOpen && !isFileComing

        paneSizes.fileTree = CGFloat(state.fileTreeWidth)
        paneSizes.assistant = CGFloat(state.llmPanelWidth)
        paneSizes.terminal = CGFloat(state.terminalHeight)
        showTerminal = state.showTerminal
        showLLMPanel = state.showLLMPanel
        fileSystem.restoreExpandedDirectories(state.expandedDirectoryPaths)

        // Restore open tabs and selected file
        // One preview at a time: what the person looks at now comes first.
        let openedMeanwhile = openTabPaths
        for path in state.openTabPaths where path != state.previewTabPath { openFile(at: path) }
        if let preview = state.previewTabPath, state.openTabPaths.contains(preview),
           previewTabPath == nil, !openedMeanwhile.contains(preview), ensureDocumentLoaded(for: preview) {
            previewTabPath = preview
        }
        if canSelect, let selected = state.selectedFilePath ?? state.openTabPaths.first {
            selectedFilePath = selected
        }

        // Restore pinned tabs
        if let pinned = state.pinnedTabPaths {
            pinnedTabPaths = Set(pinned.filter { state.openTabPaths.contains($0) })
        }

        // Restore per-tab cursor positions
        if let tabStates = state.tabStates {
            for tab in tabStates {
                if let line = tab.cursorPosition {
                    caret.linesByPath[tab.filePath] = line
                }
            }
            // Scroll the selected file to its saved cursor position
            if canSelect, let selected = selectedFilePath,
               let line = state.tabState(for: selected)?.cursorPosition {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    NotificationCenter.default.post(
                        name: .editorScrollToLine,
                        object: nil,
                        userInfo: ["line": line]
                    )
                }
            }
        }

        restoreCanvasState(from: state, canSelect: canSelect)
        if state.isHomeTabOpen == true {
            isHomeTabOpen = true
            dashboardHomeViewModel.configure(projectRoot: root)
            if canSelect, state.isHomeTabActive == true {
                activateHomeDashboard()
            }
        }
    }

    /// Meanwhile the person may open something, or another project, which has
    /// nothing open either and must not get this one's file.
    func openInitialProjectLandingIfNeeded(_ opening: UUID?, of root: String?) async {
        guard hasNothingOpen else { return }

        let preferred = await fileSystem.preferredLandingFilePath()
        guard isStill(opening, root), hasNothingOpen else { return }
        if let preferred {
            openFile(at: preferred)
            selectedFilePath = preferred
            projectLandingSuggestions = []
            return
        }

        let suggestions = await fileSystem.landingSuggestions(limit: 3)
        guard isStill(opening, root), hasNothingOpen else { return }
        projectLandingSuggestions = suggestions
    }

    /// Nothing is on screen for this project yet, so the landing state is still
    /// the right thing to show.
    private var hasNothingOpen: Bool {
        fileSystem.rootPath != nil
            && selectedFilePath == nil
            && openTabPaths.isEmpty
            && activeCanvasId == nil
            && activeMultibufferId == nil
            && !isHomeTabActive
    }

    func configureConversation() async {
        guard let workspace = fileSystem.workspace else { return }
        let root = workspace.primary.path
        lspManager.configure(projectRoot: root)
        terminalTabManager.updateDefaultWorkingDirectory(root)
        let model = modelRegistry.selectedModel
        let generation = conversation.executionGeneration
        conversation.configure(apiKey: "", workspace: workspace)
        if conversation.pendingSystemIntegrationAction?.belongs(to: root) == true {
            conversation.pendingSystemIntegrationAction?.carryAcrossBinding(
                from: generation, to: conversation.executionGeneration
            )
        }
        CompanionBridge.shared.bind(conversation)
        conversation.markSelectedModel(model.id, hasExistingConversation: !conversation.entries.isEmpty)
        if !conversation.entries.isEmpty {
            conversation.compressHistoryIfNeeded()
        }
        // Last, because it walks the project tree: everything above is cheap
        // and should land before the launcher finishes detecting (bc#6610).
        await RunConfigurationManager.shared.loadForProject(root)
    }

    func launchPreferredRunConfiguration() {
        guard canLaunchProjectCommand() else { return }
        let manager = RunConfigurationManager.shared
        guard let config = manager.configurationToRun(in: fileSystem.rootPath, activeFilePath: selectedFilePath) else {
            // Where one is made.
            if fileSystem.rootPath == nil { NSSound.beep() } else { showRunConfigurationEditor = true }
            return
        }
        launchRunConfiguration(config)
    }

    func launchRunConfiguration(_ config: RunConfiguration) {
        guard canLaunchProjectCommand() else { return }
        let request = TerminalLaunchRequest(
            configuration: config,
            projectRoot: fileSystem.rootPath
        )
        guard !request.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NotificationManager.shared.addNotification(.error("Run configuration has no command."))
            return
        }

        showTerminal = true
        bottomPanelTab = .terminal
        terminalTabManager.launch(request)
        RunConfigurationManager.shared.selectConfiguration(id: config.id)
    }

    func canLaunchProjectCommand() -> Bool {
        guard let root = fileSystem.rootPath else { return true }
        guard let syncStatus = worktreeSyncStatusStore.status(for: root), syncStatus.isBlocking else { return true }
        NotificationManager.shared.addNotification(.info(syncStatus.message))
        return false
    }

}

private struct ProjectLandingFileButton: View {
    let path: String
    let projectRoot: String?
    let colors: ThemeColors
    let action: () -> Void

    @State private var isHovered = false

    private var fileName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    private var relativePath: String {
        guard let projectRoot else { return path }
        if path.hasPrefix(projectRoot + "/") {
            return String(path.dropFirst(projectRoot.count + 1))
        }
        return path
    }

    var body: some View {
        let iconName = iconForFile(path)
        let hoveredBackground = isHovered ? BurinColors.surfaceSelected.opacity(0.7) : colors.panelBackground.opacity(0.65)
        let borderColor = isHovered ? BurinColors.accent.opacity(0.5) : BurinColors.borderSubtle

        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: iconName)
                        .font(.burin(BurinFontSize.title))
                        .foregroundColor(BurinColors.accent)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(colors.editorLineNumber.opacity(0.7))
                }

                Text(fileName)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(colors.panelForeground)
                    .lineLimit(1)

                Text(relativePath)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(colors.editorLineNumber)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, minHeight: 108, alignment: .topLeading)
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                    .fill(hoveredBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .shadow(color: isHovered ? BurinColors.accent.opacity(0.16) : .clear, radius: 12, y: 5)
        .shadow(color: isHovered ? .black.opacity(0.08) : .clear, radius: 6, y: 3)
        .scaleEffect(isHovered ? 1.015 : 1)
        .animation(BurinMotion.quick, value: isHovered)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Open \(fileName)")
        .accessibilityHint(relativePath)
    }
}

private var appVersionString: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
}
