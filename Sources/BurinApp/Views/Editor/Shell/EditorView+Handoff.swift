//
//  EditorView+Handoff.swift
//  BurinApp
//

import Foundation

extension EditorView {
    func handleOpenHandoffCommandSelection() {
        guard fileSystem.workspace != nil || !conversation.projectRoot.isEmpty else {
            NotificationManager.shared.addNotification(.error("Open a project before handing off a task"))
            return
        }
        guard let path = fileSystem.chooseHandoffTargetPath() else { return }
        let envelope = HandoffEnvelopeBuilder.build(
            targetPath: path,
            workspace: fileSystem.workspace,
            conversation: conversation,
            selectedFilePath: selectedFilePath,
            selectedLine: caret.line,
            selectedColumn: caret.column,
            openTabPaths: openTabPaths
        )
        launchHandoff(envelope)
    }

    func seedPendingHandoffIfNeeded(for workspace: Workspace) {
        guard let envelope = HandoffLaunchStore.shared.consume(for: workspace) else { return }
        // A new chat would stop the reply being written.
        if !conversation.isProcessing, !conversation.admittingTurn {
            let targetName = URL(fileURLWithPath: envelope.targetPrimaryPath, isDirectory: true).lastPathComponent
            let chat = conversation.chatHistory.createConversation(title: "Handoff: \(targetName)")
            conversation.clearConversation()
            conversation.savedChatID = chat
        }
        services.fillMessageBox(envelope.message)
        openEditorLocation(from: envelope, in: workspace)
    }

    private func launchHandoff(_ envelope: HandoffEnvelope) {
        HandoffLaunchStore.shared.launch(envelope)
    }

    private func openEditorLocation(from envelope: HandoffEnvelope, in workspace: Workspace) {
        guard let location = envelope.editorLocation,
              let resolvedPath = location.resolvedRegularFilePath(
                  in: HandoffWorkspaceAnchor(workspace: workspace)
              ) else {
            return
        }
        let fileContents = (try? String(contentsOfFile: resolvedPath, encoding: .utf8)) ?? ""
        let openState = location.openState(filePath: resolvedPath, fileContents: fileContents)

        openFile(at: openState.filePath)
        guard let line = openState.line.map({ max(1, $0) }) else { return selectedFilePath = openState.filePath }
        caret.move(toLine: line, column: max(1, openState.column ?? 1), in: openState.filePath)
        services.go(
            to: .init(path: openState.filePath, line: line, isMarked: true, selections: openState.selectionRanges),
            takesKeyboard: false
        )
    }
}
