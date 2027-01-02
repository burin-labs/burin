//
//  CodeEditorView+Body.swift
//  burin
//
//  Extension containing the body view, notification handlers, and
//  content change observers for CodeEditorView.
//

import SwiftUI

extension CodeEditorView {

    // MARK: - Gutter Helpers

    var gutterMarks: [DiagnosticGutterMark] {
        fileDiagnostics.gutterMarks()
    }

    func gutterMark(forLine line: Int) -> DiagnosticGutterMark? {
        gutterMarks.first { $0.id == line - 1 }
    }

    func probeOverlayOffset(forLine line: Int) -> CGFloat {
        CGFloat(max(0, line - 1)) * (themeManager.baseFontSize + 4) + 4
    }

    // MARK: - Inline Diff Highlights

    /// Compute inline diff highlight lines for the current file from pending edits.
    var diffHighlightLines: [Int: DiffLineHighlight] {
        let pendingForFile = pendingEditsManager.pendingEdits.filter {
            $0.filePath == filePath && $0.status == .pending
        }
        guard let edit = pendingForFile.last else { return [:] }

        let hunks = edit.hunks
        var result: [Int: DiffLineHighlight] = [:]

        for (hunkIdx, hunk) in hunks.enumerated() {
            if hunkIdx < edit.hunkStatuses.count && edit.hunkStatuses[hunkIdx].status != .pending {
                continue
            }

            for line in hunk.lines {
                if case .addition = line.type, let lineNum = line.newLineNumber {
                    result[lineNum] = .added
                }
            }
        }
        return result
    }

    /// Describes a hunk overlay position for the per-hunk accept/reject buttons
    struct HunkOverlayInfo: Identifiable {
        let id: Int
        let editId: UUID
        let firstLine: Int
        let additions: Int
        let deletions: Int
    }

    /// Compute per-hunk overlay positions for pending edits on the current file
    var hunkOverlays: [HunkOverlayInfo] {
        let pendingForFile = pendingEditsManager.pendingEdits.filter {
            $0.filePath == filePath && $0.status == .pending
        }
        guard let edit = pendingForFile.last else { return [] }

        let hunks = edit.hunks
        var overlays: [HunkOverlayInfo] = []

        for (hunkIdx, hunk) in hunks.enumerated() {
            if hunkIdx < edit.hunkStatuses.count && edit.hunkStatuses[hunkIdx].status != .pending {
                continue
            }

            let firstNewLine = hunk.lines.first(where: { $0.newLineNumber != nil })?.newLineNumber ?? 1
            let additions = hunk.lines.filter { $0.type == .addition }.count
            let deletions = hunk.lines.filter { $0.type == .deletion }.count

            overlays.append(HunkOverlayInfo(
                id: hunkIdx,
                editId: edit.id,
                firstLine: firstNewLine,
                additions: additions,
                deletions: deletions
            ))
        }
        return overlays
    }

    // MARK: - Notification Handlers

    var notificationHandlers: some View {
        EmptyView()
            .onReceive(document.willSave) { _ in
                Task { [lspManager, filePath] in await lspManager.sendWaitingText(of: filePath) }
                // Only the pane the text came from may correct it; another one
                // can be behind.
                guard document.textSource === lineIndex else { return }
                if let text = lineIndex.correction(of: document.content) { document.change(to: text, basedOn: document.content, by: lineIndex) }
            }
            .onWindowCommand(.findInFile) { _ in
                guard isFocusedPane else { return }
                find.isVisible = true
                find.focusRequestToken = UUID()
            }
            .onWindowCommand(.goToLine) { _ in
                guard isFocusedPane else { return }
                goToLine.text = ""
                goToLine.isVisible = true
            }
            .onWindowCommand(.toggleBlame) { _ in
                showBlame.toggle()
                if showBlame {
                    let dir = (filePath as NSString).deletingLastPathComponent
                    blameService.fetchBlame(filePath: filePath, projectRoot: dir, currentContent: document.content)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .editorVisibleRangeChanged)) { notification in
                if let first = notification.userInfo?["firstLine"] as? Int,
                   let last = notification.userInfo?["lastLine"] as? Int {
                    let sourcePath = notification.userInfo?["filePath"] as? String ?? ""
                    guard sourcePath == filePath, isFromThisEditor(notification) else { return }
                    updateViewport(firstVisibleLine: first, lastVisibleLine: last)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .editorSelectionsChanged)) { notification in
                let sourcePath = notification.userInfo?["filePath"] as? String ?? ""
                guard sourcePath == filePath, isFromThisEditor(notification),
                      let ranges = notification.userInfo?["ranges"] as? [NSRange] else { return }
                editorSelections = ranges.map(EditorSelection.init(range:))
            }
            .onReceive(NotificationCenter.default.publisher(for: .agentFilesChanged)) { notification in
                if let files = notification.userInfo?["files"] as? [String],
                   files.contains(filePath) || files.contains(where: { filePath.hasSuffix($0) }) {
                    document.readDiskChange()
                }
            }
            .onWindowCommand(.inlineAIEdit) { _ in
                guard let selection = codeDestination?.selection(in: lineIndex) else {
                    // The window has one such field, in the editor in use.
                    if inlineEdit.code != nil { inlineEdit = InlineEditState() }
                    return
                }
                // Until the field has the keyboard, a letter would replace the code.
                codeDestination?.editor(with: lineIndex)?.window?.makeFirstResponder(nil)
                inlineEdit.code = selection
                inlineEdit.openings += 1
            }
            .onWindowCommand(.probeTypecheckSelection) { _ in
                guard EditorStateProvider.shared.activeFilePath == filePath else { return }
                runProbeTypecheck(
                    selectedText: EditorStateProvider.shared.selectedText,
                    line: EditorStateProvider.shared.cursorLine
                )
            }
    }

    // MARK: - Inline Edit

    /// Return in the field. It asks the model, and then accepts the answer. A
    /// request that was changed since is a new question.
    func submitInlineEdit() {
        guard let code = inlineEdit.code, !inlineEdit.instruction.isEmpty else { return }
        let request = InlineEditService.Request(instruction: inlineEdit.instruction, code: code.text, range: code.range)
        if request == inlineEdit.asked, let state = inlineEdits.state(in: pane.id, of: document) {
            if case .ready(let result) = state { acceptInlineEdit(result) }
            return
        }
        inlineEdit.asked = request
        inlineEdits.request(request, in: pane.id, of: document)
    }

    func acceptInlineEdit(_ result: InlineEditService.Result) {
        inlineEdits.accept(result, in: pane.id, of: document)
        if inlineEdits.state(in: pane.id, of: document) == nil { closeInlineEdit() }
    }

    /// Ends the model's work too. The editor has its selection as it was.
    func closeInlineEdit() {
        inlineEdits.discard(in: pane.id, of: document)
        inlineEdit = InlineEditState()
        codeDestination?.editor(with: lineIndex)?.takeKeyboard()
    }

    /// Two windows, or both halves of a split, can show one file.
    private func isFromThisEditor(_ notification: Notification) -> Bool {
        guard let source = notification.object as? EditorLineIndex else { return true }
        return source === lineIndex
    }

    // MARK: - Content Change Handler

    /// One post for each change, from the pane it was made in, also when others
    /// show the same file.
    private func postContentChange() {
        let change = lineIndex.takeLineChange()
        let isOwnEdit = document.textSource === lineIndex
        guard isOwnEdit || document.textSource == nil else { return }
        var info: [String: Any] = ["filePath": filePath]
        if isOwnEdit, let change {
            info["line"] = change.line
            info["lineDelta"] = change.delta
        }
        NotificationCenter.default.post(name: .editorContentDidChange, object: nil, userInfo: info)
    }

    func handleContentChange(newValue: String) {
        let signpostState = EditorPerfSignposts.begin("HandleContentChange")
        defer { EditorPerfSignposts.end("HandleContentChange", signpostState) }
        lineCount = lineIndex.starts(for: newValue).count

        if document.hasUnsavedChanges {
            NotificationCenter.default.post(
                name: .previewTabPromote,
                object: projectWindow,
                userInfo: ["filePath": filePath]
            )
        }
        postContentChange()

        documentVersion += 1
        // In a task, so it follows the one that opened the file. It captures
        // only what it needs: `self` would keep the document alive.
        Task { [lspManager, filePath] in
            lspManager.updateDocument(path: filePath, content: newValue)
        }

        gitGutter.updateGutter(forFile: filePath, currentContent: newValue)

        if showBlame {
            blameService.invalidate(filePath: filePath)
        }

        scheduleDeferredEditorAnalysis(for: newValue, version: documentVersion)
    }
}
