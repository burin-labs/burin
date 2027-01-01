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
        let targetName = URL(fileURLWithPath: envelope.targetPrimaryPath, isDirectory: true).lastPathComponent
        let chat = conversation.chatHistory.createConversation(title: "Handoff: \(targetName)")
        conversation.seedHandoff(envelope)
        conversation.savedConversationID = chat
        openEditorLocation(from: envelope, in: workspace)
        showLLMPanel = true
        NotificationManager.shared.addNotification(
            .success(
                "Opened handoff",
                detail: targetName
            )
        )
    }

    private func launchHandoff(_ envelope: HandoffEnvelope) {
        if HandoffLaunchStore.shared.launch(envelope) {
            NotificationManager.shared.addNotification(
                .success(
                    "Opening handoff window",
                    detail: URL(fileURLWithPath: envelope.targetPrimaryPath, isDirectory: true).lastPathComponent
                )
            )
        }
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
