//
//  EditorView+CenterColumn.swift
//  burin
//
//  The column between the side panes: tabs, breadcrumbs, the open document
//  and the bottom panel.
//

import BurinCore
import CanvasCore
import SwiftUI

extension EditorView {
    var centerColumn: some View {
        VStack(spacing: 0) {
            tabBar
            PanelBoundaryDivider()

            if showProjectSearch, let root = fileSystem.rootPath {
                ChoosingFile(selection: services.selection) { file in
                    ProjectSearchView(
                        isPresented: $showProjectSearch,
                        selectedFilePath: file,
                        projectRoot: root,
                        onEditAll: { results, query in
                            if let doc = MultibufferService.shared.createFromSearchResults(results, query: query) {
                                openMultibuffers.append(doc)
                                activeMultibufferId = doc.id
                                selectedFilePath = nil
                                isHomeTabActive = false
                                showProjectSearch = false
                            }
                        }
                    )
                }
                Divider()
            }

            FollowingFile(selection: services.selection) { path in
                if let path {
                    breadcrumbBar(for: path)
                    Divider()
                }

                if let path, let document = openDocuments[path] {
                    Observing(document) { documentArea(for: path, document: $0) }
                } else {
                    pagesWithoutDocument
                }
            }

            if debugBar.isVisible(isDebugging: debugManager.isDebugging) {
                FollowingFile(selection: services.selection) { _ in
                    WorkbenchDebugBar(
                        debugManager: debugManager,
                        showSessionPane: Binding {
                            showSessionPane
                        } set: { isShown in
                            showSessionPane = isShown
                            if isShown { paneSizes.askedFor = .sessions }
                        },
                        onPlay: { triggerDebugForActiveFile() },
                        onRerun: { rerunLastDebug() },
                        canPlay: isActiveFileDebuggable
                    )
                }
            }

            if showTerminal {
                WorkbenchBottomPanel(
                    sizes: paneSizes,
                    content: bottomPanel.background(colors.panelBackground)
                )
            }
        }
    }

    private func breadcrumbBar(for path: String) -> some View {
        HStack(spacing: 0) {
            NavigationHistoryControls(
                history: navigationHistory,
                onNavigateBack: navigateBack,
                onNavigateForward: navigateForward
            )
            .padding(.leading, 6)

            Observing(caret) { caret in
                BreadcrumbsView(
                    projectName: fileSystem.projectName,
                    filePath: path,
                    projectRoot: fileSystem.rootPath ?? "",
                    currentScope: caret.scope,
                    onSegmentTap: { segment in
                        handleBreadcrumbTap(segment, currentFilePath: path)
                    },
                    onSiblingSelected: { siblingPath in
                        handleBreadcrumbSiblingSelected(siblingPath)
                    }
                )
            }
            Spacer()

            // Split controls
            HStack(spacing: 4) {
                BurinIconButton(title: L10n.Accessibility.splitEditorRight,
                                systemImage: "rectangle.split.2x1",
                                help: L10n.SplitEditor.splitRightHint) {
                    splitState.split(direction: .horizontal)
                }

                BurinIconButton(title: L10n.Accessibility.splitEditorDown,
                                systemImage: "rectangle.split.1x2",
                                help: L10n.SplitEditor.splitDownHint) {
                    splitState.split(direction: .vertical)
                }
            }
            .padding(.trailing, 4)

            // Preview toggle: built-in markdown, or any
            // extension `editor.preview` matching this file.
            if isMarkdownFile(path) || extensionRegistry.previewer(forFile: path) != nil {
                BurinIconButton(title: L10n.Accessibility.toggleMarkdownPreview,
                                systemImage: showMarkdownPreview ? "eye.fill" : "eye",
                                help: "Switch between source and the rendered preview",
                                tint: showMarkdownPreview ? BurinColors.accent : .secondary) {
                    showMarkdownPreview.toggle()
                }
                .padding(.trailing, 8)
            }
        }
        .background(BurinColors.surfaceChrome)
    }

    @ViewBuilder
    private func documentArea(for path: String, document doc: DocumentModel) -> some View {
        // Pending AI edits banner
        PendingEditsBanner(
            filePath: path,
            editsManager: pendingEditsManager
        )

        // Conflict resolution banner
        if doc.conflict != nil {
            FileConflictBanner(document: doc, themeManager: themeManager)
        }

        // Deleted on disk warning
        if doc.isDeletedOnDisk {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(BurinColors.warning)
                Text(L10n.Editor.deletedOnDisk)
                    .font(.burin(BurinFontSize.body))
                Spacer()
                Button(L10n.Common.save) { Task { await saveDocument(at: path) } }
                    .font(.burin(BurinFontSize.body, weight: .medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(BurinColors.warningSubtle)
        }

        if doc.hasMergeConflictMarkers {
            // Merge conflict editor replaces normal editor
            MergeConflictEditorView(
                session: mergeConflictSession(for: path, content: doc.content),
                themeManager: themeManager
            )
            .onReceive(NotificationCenter.default.publisher(for: .mergeConflictResolved)) { notification in
                guard let info = notification.userInfo,
                      let resolvedPath = info["filePath"] else { return }
                if let resolvedPath = resolvedPath as? String,
                   let resolvedContent = info["content"] as? String,
                   resolvedPath == path {
                    doc.change(to: resolvedContent, basedOn: mergeConflictSession(for: path, content: doc.content).content)
                    mergeConflictSessions.removeValue(forKey: path)
                    Task { await saveDocument(at: path) }
                }
            }
        } else if isMarkdownFile(path) && showMarkdownPreview {
            // Split view: editor + built-in markdown preview
            HSplitView {
                splitEditorWithNavigation
                    .background(colors.editorBackground)

                MarkdownPreviewView(
                    content: doc.content,
                    themeColors: colors
                )
                .frame(minWidth: 200)
            }
        } else if showMarkdownPreview,
                  let preview = extensionRegistry.previewer(forFile: path) {
            // Split view: editor + extension-contributed preview
            HSplitView {
                splitEditorWithNavigation
                    .background(colors.editorBackground)

                ContributionPreviewPane(
                    installed: preview.installed,
                    contribution: preview.contribution,
                    filePath: path,
                    content: doc.content
                )
                .frame(minWidth: 200)
            }
        } else {
            splitEditorWithNavigation
                .background(colors.editorBackground)
        }
    }

    @ViewBuilder
    private var pagesWithoutDocument: some View {
        if let mbId = activeMultibufferId,
                  let mbDoc = openMultibuffers.first(where: { $0.id == mbId }) {
            MultibufferView(
                document: mbDoc,
                colors: colors,
                onOpenFile: { path, _ in
                    activeMultibufferId = nil
                    isHomeTabActive = false
                    openFile(at: path)
                    openToType(path)
                }
            )
        } else if let cid = activeCanvasId,
                  let canvas = openCanvases.first(where: { $0.canvasId == cid }) {
            CanvasContainerView(
                viewModel: canvas,
                themeManager: themeManager,
                onClose: {
                    activeCanvasId = nil
                },
                onOpenFile: { path in
                    activeCanvasId = nil
                    isHomeTabActive = false
                    openFile(at: path)
                    openToType(path)
                },
                onAskAgent: { comment in
                    askAgent(from: comment, on: canvas)
                }
            )
        } else if isHomeTabOpen && isHomeTabActive {
            DashboardHomeView(
                viewModel: dashboardHomeViewModel,
                projectRoot: fileSystem.rootPath,
                onOpenTaskCanvas: { sectionID, card in
                    openTaskCanvas(sectionID: sectionID, cardID: card.id)
                }
            )
        } else {
            emptyState
        }
    }

    private var bottomPanel: some View {
        VStack(spacing: 0) {
            // Bottom panel tab bar
            HStack(spacing: 0) {
                bottomPanelTabButton(L10n.BottomPanel.terminal, tab: .terminal, icon: "terminal")
                Observing(diagnosticsManager) { diagnostics in
                    bottomPanelTabButton(
                        L10n.BottomPanel.problems,
                        tab: .problems,
                        icon: "exclamationmark.triangle",
                        badge: diagnostics.errorCount + diagnostics.warningCount
                    )
                }
                bottomPanelTabButton(
                    L10n.BottomPanel.output,
                    tab: .output,
                    icon: "text.alignleft"
                )
                Spacer()
            }
            .frame(height: 24)
            .background(BurinColors.surfaceChrome)

            Divider()

            // Panel content
            Group {
                switch bottomPanelTab {
                case .terminal:
                    TerminalPaneView(
                        projectRoot: fileSystem.rootPath,
                        tabManager: terminalTabManager
                    )
                case .problems:
                    ChoosingFile(selection: services.selection) {
                        ProblemPanelView(diagnosticsManager: diagnosticsManager, selectedFilePath: $0)
                    }
                case .output:
                    HarnLogsView()
                }
            }
        }
    }
}

/// The debug bar needs to know whether the sessions pane fits, which only the
/// columns around it know.
private struct WorkbenchDebugBar: View {
    @ObservedObject var debugManager: DebugManager
    @Binding var showSessionPane: Bool
    @Environment(\.isSessionPaneVisible) private var isSessionPaneVisible
    let onPlay: () -> Void
    let onRerun: () -> Void
    let canPlay: Bool

    var body: some View {
        DebugBarView(
            debugManager: debugManager,
            showSessionPane: $showSessionPane,
            isSessionPaneVisible: isSessionPaneVisible,
            onPlay: onPlay,
            onRerun: onRerun,
            canPlay: canPlay
        )
    }
}
