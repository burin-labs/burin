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
        selectedFilePath = openState.filePath
        if let line = openState.line {
            caret.move(toLine: max(1, line), column: max(1, openState.column ?? 1), in: openState.filePath)
        }

        Task { @MainActor in
            await Task.yield()
            if let line = openState.line {
                let payload: [String: Any] = [
                    "filePath": openState.filePath,
                    "line": max(1, line),
                    "source": "handoff"
                ]
                NotificationCenter.default.post(name: .editorScrollToLine, object: nil, userInfo: payload)
                NotificationCenter.default.post(name: .editorFlashLine, object: nil, userInfo: payload)
            }
            if !openState.selectionRanges.isEmpty {
                NotificationCenter.default.post(
                    name: .setEditorSelections,
                    object: nil,
                    userInfo: [
                        "filePath": openState.filePath,
                        "ranges": openState.selectionRanges
                    ]
                )
            }
        }
    }
}
