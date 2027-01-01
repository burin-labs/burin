//
//  CodeEditorView.swift
//  burin
//
//  Code editor pane with multi-language syntax highlighting, line numbers,
//  LSP integration (Go to Definition, Rename, etc.), and context menu.
//

import SwiftUI
import AppKit
import LSPClient

struct CodeEditorView: View {
    @ObservedObject var document: DocumentModel
    @ObservedObject var themeManager: ThemeManager
    let filePath: String
    /// Set for the pane that files open in.
    var selection: SelectedFile?

    /// Callback to navigate to a file (e.g., from Go to Definition)
    var onNavigate: ((String, Int?) -> Void)?

    /// Callback to request an AI fix for a diagnostic (filePath, line, message)
    var onFixWithAI: ((String, Int, String) -> Void)?
    var isFocusedPane = true
    /// The user clicked into the text, which the pane around it can't see.
    var onFocus: (() -> Void)?

    @ObservedObject var lspManager = LSPManager.shared
    @ObservedObject var diagnosticsManager = DiagnosticsManager.shared
    @ObservedObject var gitGutter = GitGutterService.shared
    /// The window this editor is in; an open file can change in one behind.
    @Environment(\.projectWindowServices) var projectWindow
    @State var lineCount = 1
    @State var hoverPopover: String?
    @State var showRenameSheet = false
    @State var renameNewName = ""
    @State var pendingRenameAction: EditorAction?
    @State var documentVersion = 1
    @State var hoveredDiagnosticLine: Int?
    @State var find = FindState()
    @State var goToLine = GoToLineState()
    @State var showMinimap = EditorFeatureSettings.shared.isEnabled(.minimap)
    @State var showReferencesPanel = false
    @State var referencesResults: [LSPLocation] = []
    @StateObject var foldingState = CodeFoldingState()
    @ObservedObject var blameService = GitBlameService.shared
    @ObservedObject var debugManager = DebugManager.shared
    @State var showBlame = false
    @State var enableGhostText = UserDefaults.standard.bool(forKey: "enableGhostText")
    @StateObject var gutterData = GutterData()
    /// One highlighter per open document: the editor and its minimap share its
    /// incrementally edited parse tree.
    @State var highlighter = MultiLanguageHighlighter()
    /// Line starts of the open text, maintained by the editor's coordinator.
    @State var lineIndex = EditorLineIndex()
    @ObservedObject var pendingEditsManager = PendingEditsManager.shared
    @FocusState var isEditorFocused: Bool
    @FocusState var isRenameFieldFocused: Bool
    @FocusState var isGoToLineFieldFocused: Bool
    @State var viewportState = EditorViewportState()
    @State var cachedScopes: [ScopeRange]?
    @State var deferredAnalysisTask: Task<Void, Never>?
    @State var editorSelections: [EditorSelection] = [EditorSelection(location: 0)]
    @State var probeInlineState: EditorProbeInlineState?

    @State var inlineEdit = InlineEditState()
    @ObservedObject var inlineEditService = InlineEditService.shared

    var language: String {
        ProjectStateManager.shared.effectiveLanguageId(forPath: filePath)
    }

    var colors: ThemeColors { themeManager.colors }

    var conflictCount: Int {
        GitConflictHighlighter.conflictCount(document.content)
    }

    var fileDiagnostics: [DiagnosticEntry] {
        diagnosticsManager.diagnostics(forFile: filePath)
    }

    var fileGitGutter: GitGutterInfo {
        gitGutter.gutterInfo[filePath] ?? .empty
    }

    var fileBlameLines: [BlameLine] {
        blameService.blameData[filePath] ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Find & Replace bar
            if find.isVisible {
                FindReplaceView(
                    isPresented: $find.isVisible,
                    documentContent: Binding(
                        get: { [document] in document.content },
                        set: { [document] in document.change(to: $0, basedOn: document.content) }
                    ),
                    focusRequestToken: find.focusRequestToken,
                    onMatchChange: { matches, currentIndex in
                        find.matchRanges = matches
                        find.currentMatchIndex = currentIndex
                        // Post notification so the native editor can highlight and scroll
                        if !matches.isEmpty, currentIndex < matches.count {
                            let range = matches[currentIndex]
                            let nsRange = NSRange(range, in: document.content)
                            NotificationCenter.default.post(
                                name: .scrollToFindMatch,
                                object: nil,
                                userInfo: [
                                    "range": nsRange,
                                    "matchCount": matches.count,
                                    "allRanges": matches.map { NSRange($0, in: document.content) }
                                ]
                            )
                        } else {
                            // Clear highlights
                            NotificationCenter.default.post(name: .scrollToFindMatch, object: nil, userInfo: ["clear": true])
                        }
                    },
                    onSelectMatchesAsCursors: { matches in
                        let ranges = matches.map { NSRange($0, in: document.content) }
                        NotificationCenter.default.post(
                            name: .setEditorSelections,
                            object: nil,
                            userInfo: [
                                "ranges": ranges,
                                "filePath": filePath
                            ]
                        )
                    }
                )
                Divider()
            }

            // Git conflict markers banner
            if document.hasMergeConflictMarkers {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.merge")
                        .foregroundColor(.orange)
                        .font(.burin(BurinFontSize.body))
                    Text("Merge conflicts detected: \(conflictCount)")
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(.orange)

                    Spacer()

                    Text("Resolve conflicts manually, then save")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.08))
            }

            // Text editor with context menu support + minimap
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        primaryEditorSurface()
                        .accessibilityIdentifier("burin.editorSurface")
                        .overlay(alignment: .topTrailing) {
                            // Per-hunk accept/reject floating bars for inline diff review
                            // Placed as overlay so buttons receive clicks above the NSTextView
                            ZStack(alignment: .topTrailing) {
                                ForEach(hunkOverlays) { overlay in
                                    InlineHunkActionBar(
                                        additions: overlay.additions,
                                        deletions: overlay.deletions,
                                        onAccept: {
                                            pendingEditsManager.acceptHunk(editId: overlay.editId, hunkIndex: overlay.id)
                                        },
                                        onReject: {
                                            pendingEditsManager.rejectHunk(editId: overlay.editId, hunkIndex: overlay.id)
                                        }
                                    )
                                    .padding(.trailing, 8)
                                    .offset(y: CGFloat(max(0, overlay.firstLine - 2)) * (themeManager.baseFontSize + 4))
                                    .transition(.opacity)
                                }
                            }
                            .allowsHitTesting(true)
                        }

                        // Inline diagnostic message overlay with quick fix
                        if let line = hoveredDiagnosticLine, let mark = gutterMark(forLine: line) {
                            DiagnosticPopoverView(
                                mark: mark,
                                filePath: filePath,
                                diagnosticEntries: fileDiagnostics,
                                onDismiss: { hoveredDiagnosticLine = nil },
                                onFixWithAI: onFixWithAI
                            )
                            .offset(y: CGFloat(line - 1) * (themeManager.baseFontSize + 4) + 4)
                            .transition(.opacity)
                        }

                        if let probeInlineState {
                            ProbeResultInlineView(
                                state: probeInlineState,
                                onDismiss: { self.probeInlineState = nil }
                            )
                            .offset(y: probeOverlayOffset(forLine: probeInlineState.line))
                        }

                        // Inline AI edit overlay
                        if inlineEdit.isVisible {
                            VStack {
                                InlineEditOverlay(
                                    isPresented: $inlineEdit.isVisible,
                                    instruction: $inlineEdit.instruction,
                                    selectedCode: inlineEdit.selectedCode,
                                    filePath: filePath,
                                    selectionRange: inlineEdit.selectionRange ?? NSRange(location: 0, length: 0),
                                    onSubmit: { instruction, code, path, range in
                                        inlineEditService.requestEdit(
                                            instruction: instruction,
                                            selectedCode: code,
                                            filePath: path,
                                            selectionRange: range
                                        )
                                    }
                                )
                                Spacer()
                            }
                            .padding(.top, 40)
                            .padding(.horizontal, 20)
                        }

                        // Inline edit result diff preview
                        if let result = inlineEditService.pendingResult {
                            VStack {
                                Spacer()
                                InlineEditResultView(
                                    original: result.originalCode,
                                    edited: result.editedCode,
                                    onAccept: { inlineEditService.acceptResult() },
                                    onReject: { inlineEditService.rejectResult() }
                                )
                            }
                            .padding(20)
                        }

                        // Processing indicator
                        if inlineEditService.isProcessing {
                            VStack {
                                Spacer()
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Generating edit...")
                                        .font(.burin(BurinFontSize.body, design: .monospaced))
                                        .foregroundColor(BurinColors.accent)
                                }
                                .padding(8)
                                .background(Color(nsColor: .controlBackgroundColor).opacity(0.9))
                                .continuousCornerRadius(BurinCornerRadius.md)
                            }
                            .padding(20)
                        }

                        // Sticky scroll headers pinned at the top
                        StickyScrollOverlay(
                            viewportState: viewportState,
                            colors: colors,
                            filePath: filePath
                        )
                    }

                    // Only show minimap when editor is wide enough and file isn't too large
                    if showMinimap && lineCount > 10 && geo.size.width > 400
                        && document.content.utf8.count < 500_000 {
                        Divider()
                        EditorMinimapSidebar(
                            viewportState: viewportState,
                            content: document.content,
                            lineStarts: lineIndex.starts(for: document.content),
                            selections: editorSelections,
                            themeColors: colors,
                            language: language,
                            highlighter: highlighter,
                            totalLines: lineCount,
                            onScrollToLine: { line in
                                NotificationCenter.default.post(
                                    name: .editorScrollToLine,
                                    object: nil,
                                    userInfo: ["line": line, "filePath": filePath]
                                )
                            }
                        )
                    }
                }
            }
            .onChange(of: document.content) { _, newValue in
                handleContentChange(newValue: newValue)
            }
            .onAppear {
                lineCount = lineIndex.starts(for: document.content).count

                // Open document in LSP
                Task { [lspManager, filePath, content = document.content] in
                    await lspManager.openDocument(path: filePath, content: content)
                }

                // Compute initial git gutter
                gitGutter.updateGutter(forFile: filePath, currentContent: document.content)

                scheduleDeferredEditorAnalysis(for: document.content, version: documentVersion)
            }
            .onDisappear {
                deferredAnalysisTask?.cancel()
                Task { [lspManager, filePath] in
                    await lspManager.closeDocument(path: filePath)
                }
                gitGutter.clearGutter(forFile: filePath)
            }
        }
        .background(notificationHandlers)
        .sheet(isPresented: $showRenameSheet) {
            renameSheet
        }
        .sheet(isPresented: $goToLine.isVisible) {
            goToLineSheet
        }
        .popover(isPresented: $showReferencesPanel) {
            referencesListView
        }
    }

}

// MARK: - Grouped state types

struct FindState {
    /// Whether the find/replace bar is shown.
    var isVisible = false
    /// Changes when the search field should reclaim focus, including repeated Cmd+F presses.
    var focusRequestToken = UUID()
    /// All current match ranges in the document.
    var matchRanges: [Range<String.Index>] = []
    /// Index into `matchRanges` for the currently highlighted match.
    var currentMatchIndex = 0
}

struct GoToLineState {
    /// Whether the go-to-line sheet is shown.
    var isVisible = false
    /// Raw text typed in the line number field.
    var text = ""
}

struct InlineEditState {
    /// Whether the inline AI edit overlay is shown.
    var isVisible = false
    /// The user's natural-language edit instruction.
    var instruction = ""
    /// The code snippet currently selected (shown as context in the overlay).
    var selectedCode = ""
    /// Character range of the selection in the document; nil before the overlay opens.
    var selectionRange: NSRange?
}

final class EditorViewportState: ObservableObject {
    @Published var visibleLineRange: ClosedRange<Int> = 1...50
    @Published var stickyHeaders: [StickyScrollHeader] = []

    func updateVisibleLineRange(_ newRange: ClosedRange<Int>) {
        guard visibleLineRange != newRange else { return }
        visibleLineRange = newRange
    }

    func updateStickyHeaders(_ newHeaders: [StickyScrollHeader]) {
        guard stickyHeaders != newHeaders else { return }
        stickyHeaders = newHeaders
    }
}

private struct StickyScrollOverlay: View {
    @ObservedObject var viewportState: EditorViewportState
    let colors: ThemeColors
    let filePath: String

    var body: some View {
        StickyScrollView(
            headers: viewportState.stickyHeaders,
            colors: colors,
            filePath: filePath
        )
    }
}

private struct EditorMinimapSidebar: View {
    @ObservedObject var viewportState: EditorViewportState
    let content: String
    let lineStarts: [Int]
    let selections: [EditorSelection]
    let themeColors: ThemeColors
    let language: String
    let highlighter: MultiLanguageHighlighter
    let totalLines: Int
    let onScrollToLine: (Int) -> Void

    var body: some View {
        MinimapView(
            content: content,
            lineStarts: lineStarts,
            selections: selections,
            themeColors: themeColors,
            language: language,
            highlighter: highlighter,
            visibleLineRange: viewportState.visibleLineRange,
            totalLines: totalLines,
            onScrollToLine: onScrollToLine
        )
    }
}
