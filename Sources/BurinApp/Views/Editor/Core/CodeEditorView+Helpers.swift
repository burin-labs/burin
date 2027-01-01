//
//  CodeEditorView+Helpers.swift
//  burin
//

import SwiftUI
import os
import AppKit
import LSPClient

private let editorHelpersLogger = Logger(subsystem: "com.burin.code", category: "CodeEditorHelpers")

private struct DeferredEditorAnalysisResult: Sendable {
    let foldRanges: [FoldRange]
    let scopes: [ScopeRange]?
    let tests: [TestItem]
}

extension CodeEditorView {
    @ViewBuilder
    func primaryEditorSurface() -> some View {
        let fileBreakpoints = debugManager.breakpoints[filePath] ?? []
        let breakpointLineSet = Set(fileBreakpoints.filter(\.enabled).map(\.line))
        let verifiedBreakpointLineSet = Set(fileBreakpoints.filter { $0.enabled && $0.verified }.map(\.line))
        let breakpointEligibility = BreakpointSupportPolicy.eligibility(
            forFilePath: filePath,
            languageId: language,
            displayName: ProjectStateManager.shared.effectiveDisplayName(forPath: filePath)
        )
        let executionLine: Int? = debugManager.currentFile == filePath
            ? debugManager.currentLine
            : nil

        NativeCodeEditorView(
            text: .constant(document.content),
            document: document,
            font: themeManager.editorNSFont,
            textColor: swuiColorToNSColor(colors.editorForeground),
            backgroundColor: swuiColorToNSColor(colors.editorBackground),
            language: language,
            themeColors: colors,
            filePath: filePath,
            diagnostics: fileDiagnostics,
            gitGutterInfo: fileGitGutter,
            foldRanges: foldingState.foldRanges,
            foldedLines: foldingState.foldedLines,
            showBlame: showBlame,
            blameLines: fileBlameLines,
            enableGhostText: enableGhostText,
            diffHighlightLines: diffHighlightLines,
            testLines: gutterData.testLines,
            breakpointLines: breakpointLineSet,
            verifiedBreakpointLines: verifiedBreakpointLineSet,
            currentExecutionLine: executionLine,
            allowsBreakpointInteraction: breakpointEligibility.isAllowed,
            breakpointSuppressionReason: breakpointEligibility.reason,
            onFoldToggle: { line in foldingState.toggleFold(at: line) },
            onRunTest: { testItem in
                let runner = TestRunnerService.shared
                if let root = ProjectStateManager.shared.projectRoot {
                    runner.runSingleTest(testName: testItem.name, filePath: filePath, projectRoot: root)
                }
            },
            onBreakpointToggle: { line in
                toggleBreakpoint(at: line, showSuppressionToast: false)
            },
            onBreakpointCommand: { line in
                toggleBreakpoint(at: line, showSuppressionToast: true)
            },
            onEditorAction: handleEditorAction,
            gutterData: gutterData,
            highlighter: highlighter,
            lineIndex: lineIndex
        )
    }

    private func toggleBreakpoint(at line: Int, showSuppressionToast: Bool) {
        let eligibility = BreakpointSupportPolicy.eligibility(
            forFilePath: filePath,
            languageId: language,
            displayName: ProjectStateManager.shared.effectiveDisplayName(forPath: filePath)
        )
        guard eligibility.isAllowed else {
            if showSuppressionToast, let reason = eligibility.reason {
                NotificationManager.shared.addNotification(.info(reason))
            }
            return
        }

        let projectRoot = ProjectStateManager.shared.projectRoot
            ?? URL(fileURLWithPath: filePath).deletingLastPathComponent().path
        debugManager.toggleBreakpoint(
            filePath: filePath,
            line: line,
            projectRoot: projectRoot
        )
    }

    // MARK: - Rename Sheet

    var renameSheet: some View {
        VStack(spacing: 16) {
            Text(L10n.EditorHelpers.renameSymbol)
                .font(.system(.headline, design: .monospaced))

            TextField(L10n.EditorHelpers.newNamePlaceholder, text: $renameNewName)
                .textFieldStyle(.burin)
                .font(.burin(BurinFontSize.subheadline, design: .monospaced))
                .focused($isRenameFieldFocused)
                .onSubmit { performRename() }
                .accessibilityLabel(L10n.EditorHelpers.newNamePlaceholder)

            HStack {
                Button(L10n.Common.cancel) {
                    showRenameSheet = false
                    renameNewName = ""
                }
                .keyboardShortcut(.cancelAction)

                Button(L10n.Common.rename) { performRename() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(renameNewName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
        .onAppear {
            DispatchQueue.main.async {
                isRenameFieldFocused = true
            }
        }
    }

    // MARK: - References List

    var referencesListView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.EditorHelpers.references(referencesResults.count))
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold, design: .monospaced))
                Spacer()
                                Button(action: { showReferencesPanel = false }, label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(referencesResults.enumerated()), id: \.offset) { _, ref in
                        Button(action: {
                            showReferencesPanel = false
                            let targetLine = ref.range.start.line + 1
                            onNavigate?(ref.filePath, targetLine)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                NotificationCenter.default.post(
                                    name: .editorFlashLine,
                                    object: nil,
                                    userInfo: [
                                        "line": targetLine,
                                        "filePath": ref.filePath
                                    ]
                                )
                            }
                                                }, label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: ref.filePath).lastPathComponent)
                                    .font(.burin(BurinFontSize.body, weight: .medium, design: .monospaced))
                                    .foregroundColor(.primary)

                                HStack(spacing: 4) {
                                    Text("Line \(ref.range.start.line + 1)")
                                        .font(.burin(BurinFontSize.label, design: .monospaced))
                                        .foregroundColor(.secondary)

                                    Text(referenceContextLine(ref))
                                        .font(.burin(BurinFontSize.label, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .background(Color.clear)
                        .onHover { hovering in
                            if hovering {
                                NSCursor.pointingHand.push()
                            } else {
                                NSCursor.pop()
                            }
                        }

                        if ref.filePath != referencesResults.last?.filePath ||
                           ref.range.start.line != referencesResults.last?.range.start.line {
                            Divider().padding(.leading, 10)
                        }
                    }
                }
            }
        }
        .frame(width: 380, height: min(CGFloat(referencesResults.count) * 50 + 40, 350))
    }

    /// Extract a trimmed context line from the file for a reference location.
    private func referenceContextLine(_ ref: LSPLocation) -> String {
        let data: String
        do {
            data = try String(contentsOfFile: ref.filePath, encoding: .utf8)
        } catch {
            editorHelpersLogger.error("Failed to read reference context line from \(ref.filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return ""
        }
        let lines = data.components(separatedBy: "\n")
        let lineIndex = ref.range.start.line
        guard lineIndex >= 0, lineIndex < lines.count else { return "" }
        return lines[lineIndex].trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Go to Line Sheet

    var goToLineSheet: some View {
        VStack(spacing: 16) {
            Text(L10n.EditorHelpers.goToLine)
                .font(.system(.headline, design: .monospaced))

            HStack(spacing: 8) {
                TextField(L10n.EditorHelpers.lineNumberPlaceholder(lineCount), text: $goToLine.text)
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.subheadline, design: .monospaced))
                    .focused($isGoToLineFieldFocused)
                    .onSubmit { performGoToLine() }
                    .accessibilityLabel(L10n.EditorHelpers.goToLine)

                Text("/ \(lineCount)")
                    .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            if let num = Int(goToLine.text), num < 1 || num > lineCount {
                Text(L10n.EditorHelpers.lineOutOfRange(lineCount))
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.red)
            }

            HStack {
                Button(L10n.Common.cancel) {
                    goToLine.isVisible = false
                    goToLine.text = ""
                }
                .keyboardShortcut(.cancelAction)

                Button(L10n.EditorHelpers.go) { performGoToLine() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(Int(goToLine.text).map { $0 < 1 || $0 > lineCount } ?? true)
            }
        }
        .padding(20)
        .frame(width: 300)
        .onAppear {
            DispatchQueue.main.async {
                isGoToLineFieldFocused = true
            }
        }
    }

    private func performGoToLine() {
        guard let targetLine = Int(goToLine.text),
              targetLine >= 1, targetLine <= lineCount else { return }
        goToLine.isVisible = false
        goToLine.text = ""

        // Post a notification with the target line so the native editor can scroll to it
        NotificationCenter.default.post(
            name: .editorScrollToLine,
            object: nil,
            userInfo: ["line": targetLine, "filePath": filePath]
        )
    }

    // MARK: - Sticky Scroll

    func scheduleDeferredEditorAnalysis(for content: String, version: Int) {
        deferredAnalysisTask?.cancel()

        let analysisContent = content
        let analysisLanguage = language
        let analysisFilePath = filePath
        let analysisExtension = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        let testRunner = TestRunnerService.shared

        deferredAnalysisTask = Task {
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            let analysis = await Task.detached(priority: .utility) {
                DeferredEditorAnalysisResult(
                    foldRanges: FoldRangeDetector.detectRanges(in: analysisContent, language: analysisLanguage),
                    scopes: EditorASTHelper.extractScopes(from: analysisContent, extension: analysisExtension),
                    tests: testRunner.discoverTests(
                        in: analysisContent,
                        language: analysisLanguage,
                        filePath: analysisFilePath
                    )
                )
            }.value

            guard !Task.isCancelled, documentVersion == version else { return }

            cachedScopes = analysis.scopes
            let validFoldStarts = Set(analysis.foldRanges.map(\.startLine))
            let staleFolds = foldingState.foldedLines.subtracting(validFoldStarts)
            if !staleFolds.isEmpty {
                foldingState.foldedLines.subtract(staleFolds)
            }
            foldingState.foldRanges = analysis.foldRanges

            gutterData.testLines = Dictionary(uniqueKeysWithValues: analysis.tests.map { ($0.line, $0) })
        }
    }

    func updateStickyHeaders(firstVisibleLine: Int) {
        viewportState.updateStickyHeaders(
            StickyScrollProvider.computeStickyHeaders(
            for: firstVisibleLine,
            content: document.content,
            lineStarts: lineIndex.starts(for: document.content),
            cachedScopes: cachedScopes,
            foldRanges: foldingState.foldRanges
            )
        )
    }

    func updateViewport(firstVisibleLine: Int, lastVisibleLine: Int) {
        let visibleRange = firstVisibleLine...max(firstVisibleLine, lastVisibleLine)
        viewportState.updateVisibleLineRange(visibleRange)
        updateStickyHeaders(firstVisibleLine: firstVisibleLine)
    }

    // MARK: - Editor Action Handler

    func handleEditorAction(_ action: EditorAction) {
        switch action {
        case .gotoDefinition(let path, let line, let character):
            handleGotoDefinition(path: path, line: line, character: character)
        case .peekDefinition(let path, let line, let character):
            handlePeekDefinition(path: path, line: line, character: character)
        case .findReferences(let path, let line, let character):
            handleFindReferences(path: path, line: line, character: character)
        case .renameSymbol(_, let line, let character):
            handleRenameSymbol(action: action, line: line, character: character)
        case .hoverInfo(let path, let line, let character):
            Task {
                if let result = await lspManager.hover(path: path, line: line, character: character) {
                    await MainActor.run { hoverPopover = result.contents }
                }
            }
        case .openFile(let path, let line):
            onNavigate?(path, line)
        case .captureHypothesis(let path, let line, let selectedText):
            NotificationCenter.default.post(
                name: .captureHumanHypothesis,
                object: nil,
                userInfo: [
                    "rawNote": selectedText,
                    "selectedText": selectedText,
                    "sourceKind": "editor_selection",
                    "sourceLabel": "Editor selection",
                    "filePath": path,
                    "line": line
                ]
            )
        case .probeTypecheck(_, let line, let selectedText):
            runProbeTypecheck(selectedText: selectedText, line: line)
        }
    }

    func runProbeTypecheck(selectedText: String, line: Int) {
        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            NotificationManager.shared.addNotification(.info("Select code before running a probe"))
            return
        }
        let projectRoot = EditorStateProvider.shared.projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !projectRoot.isEmpty else {
            NotificationManager.shared.addNotification(.warning("Open a project before running a probe"))
            return
        }
        guard ProjectPrograms.mayRun(in: projectRoot) else { return }

        let preview = trimmed
            .split(whereSeparator: \.isNewline)
            .prefix(3)
            .map(String.init)
            .joined(separator: " ")
        probeInlineState = EditorProbeInlineState(
            line: max(1, line),
            selectedPreview: String(preview.prefix(80)),
            phase: .running
        )

        Task {
            do {
                let result = try await HarnProbeService().runTypecheck(
                    fragment: trimmed,
                    projectRoot: projectRoot
                )
                await MainActor.run {
                    probeInlineState?.phase = .completed(result)
                    let notification = result.passed
                        ? AppNotification.success("Probe typecheck passed", detail: result.observed)
                        : AppNotification.warning("Probe typecheck failed", detail: result.observed)
                    NotificationManager.shared.addNotification(notification)
                }
            } catch {
                await MainActor.run {
                    let message = error.localizedDescription
                    probeInlineState?.phase = .failed(message)
                    NotificationManager.shared.addNotification(.error("Probe typecheck failed", detail: message))
                }
            }
        }
    }

    private func symbolName(atLine line: Int, character: Int) -> String? {
        let lines = document.content.components(separatedBy: "\n")
        guard line < lines.count else { return nil }
        let lineText = lines[line]
        let nsLine = lineText as NSString
        guard character < nsLine.length else { return nil }
        let wordRange = nsLine.rangeOfWord(at: character)
        guard wordRange.length > 0 else { return nil }
        return nsLine.substring(with: wordRange)
    }

    private func handleGotoDefinition(path: String, line: Int, character: Int) {
        Task {
            let locations = await lspManager.gotoDefinition(path: path, line: line, character: character)
            await MainActor.run {
                if let first = locations.first {
                    let targetLine = first.range.start.line + 1
                    let isOtherFile = first.filePath != filePath
                    onNavigate?(first.filePath, targetLine)
                    DispatchQueue.main.asyncAfter(deadline: .now() + (isOtherFile ? 0.3 : 0.1)) {
                        NotificationCenter.default.post(name: .editorFlashLine, object: nil,
                            userInfo: ["line": targetLine, "filePath": first.filePath])
                    }
                } else {
                    let symbol = symbolName(atLine: line, character: character) ?? "unknown"
                    NotificationManager.shared.addNotification(.info("No definition found", detail: "No definition found for '\(symbol)'"))
                }
            }
        }
    }

    private func handlePeekDefinition(path: String, line: Int, character: Int) {
        Task {
            let locations = await lspManager.gotoDefinition(path: path, line: line, character: character)
            await MainActor.run {
                if let first = locations.first {
                    NotificationCenter.default.post(name: .editorPeekDefinition, object: nil,
                        userInfo: ["location": first, "filePath": filePath])
                } else {
                    let symbol = symbolName(atLine: line, character: character) ?? "unknown"
                    NotificationManager.shared.addNotification(.info("No definition found", detail: "No definition found for '\(symbol)'"))
                }
            }
        }
    }

    private func handleFindReferences(path: String, line: Int, character: Int) {
        Task {
            let refs = await lspManager.findReferences(path: path, line: line, character: character)
            await MainActor.run {
                if refs.count == 1 {
                    let first = refs[0]
                    onNavigate?(first.filePath, first.range.start.line + 1)
                } else if refs.count > 1 {
                    referencesResults = refs
                    showReferencesPanel = true
                } else {
                    let symbol = symbolName(atLine: line, character: character) ?? "unknown"
                    NotificationManager.shared.addNotification(.info("No references found", detail: "No references found for '\(symbol)'"))
                }
            }
        }
    }

    private func handleRenameSymbol(action: EditorAction, line: Int, character: Int) {
        pendingRenameAction = action
        let lines = document.content.components(separatedBy: "\n")
        if line < lines.count {
            let lineText = lines[line]
            let chars = Array(lineText)
            if character < chars.count {
                var start = character
                var end = character
                let identChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
                while start > 0 && chars[start-1].unicodeScalars.allSatisfy({ identChars.contains($0) }) { start -= 1 }
                while end < chars.count && chars[end].unicodeScalars.allSatisfy({ identChars.contains($0) }) { end += 1 }
                renameNewName = String(chars[start..<end])
            }
        }
        showRenameSheet = true
    }

    private func performRename() {
        guard case .renameSymbol(let path, let line, let character) = pendingRenameAction,
              !renameNewName.isEmpty else { return }

        showRenameSheet = false

        Task {
            if let edit = await lspManager.rename(path: path, line: line, character: character, newName: renameNewName) {
                // Apply the edits
                await MainActor.run {
                    applyWorkspaceEdit(edit)
                }
            }
        }

        renameNewName = ""
        pendingRenameAction = nil
    }

    private func applyWorkspaceEdit(_ edit: LSPWorkspaceEdit) {
        for (uri, textEdits) in edit.changes {
            let editPath = uri.hasPrefix("file://") ? String(uri.dropFirst(7)) : uri

            // If editing the current document, update in-memory
            if editPath == filePath {
                let content = document.content
                let lines = content.components(separatedBy: "\n")
                var mutableLines = lines

                // Apply in reverse to preserve positions
                let sorted = textEdits.sorted { a, b in
                    if a.range.start.line != b.range.start.line {
                        return a.range.start.line > b.range.start.line
                    }
                    return a.range.start.character > b.range.start.character
                }

                for te in sorted {
                    let sl = te.range.start.line
                    guard sl < mutableLines.count else { continue }
                    if sl == te.range.end.line {
                        var line = mutableLines[sl]
                        let startIdx = line.index(line.startIndex, offsetBy: min(te.range.start.character, line.count))
                        let endIdx = line.index(line.startIndex, offsetBy: min(te.range.end.character, line.count))
                        line.replaceSubrange(startIdx..<endIdx, with: te.newText)
                        mutableLines[sl] = line
                    }
                }

                document.change(to: mutableLines.joined(separator: "\n"), basedOn: content)
            } else {
                // Edit other files on disk
                if let data = FileManager.default.contents(atPath: editPath),
                   var content = String(data: data, encoding: .utf8) {
                    let lines = content.components(separatedBy: "\n")
                    var mutableLines = lines

                    let sorted = textEdits.sorted { a, b in
                        a.range.start.line > b.range.start.line ||
                        (a.range.start.line == b.range.start.line && a.range.start.character > b.range.start.character)
                    }

                    for te in sorted {
                        let sl = te.range.start.line
                        guard sl < mutableLines.count else { continue }
                        if sl == te.range.end.line {
                            var line = mutableLines[sl]
                            let startIdx = line.index(line.startIndex, offsetBy: min(te.range.start.character, line.count))
                            let endIdx = line.index(line.startIndex, offsetBy: min(te.range.end.character, line.count))
                            line.replaceSubrange(startIdx..<endIdx, with: te.newText)
                            mutableLines[sl] = line
                        }
                    }

                    content = mutableLines.joined(separator: "\n")
                    do {
                        try content.write(toFile: editPath, atomically: true, encoding: .utf8)
                    } catch {
                        editorHelpersLogger.error("Failed to write text edits to \(editPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                    }
                }
            }
        }
    }

}
