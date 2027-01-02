//
//  EditorView+FirstRunDemo.swift
//  BurinApp
//

import Foundation

extension EditorView {
    func runFirstRunDemo(_ request: FirstRunDemoLaunchRequest) {
        // First the prepared answers, then the project: opening it starts work of its own.
        let runs = TestbenchRunSettingsStore.shared
        let earlier = runs.projectRoot
        FirstRunDemoProject.configureRunMode(for: request)
        guard fileSystem.openFolder(at: request.projectPath) else { return runs.configure(projectRoot: earlier) }
        showLLMPanel = true
        conversation.chatMode = .agent

        let parserPath = (request.projectPath as NSString).appendingPathComponent("parser.js")
        fileSystem.revealFile(path: parserPath)
        selectedFilePath = parserPath

        Task { @MainActor in
            await Task.yield()
            configureConversation()
            NotificationCenter.default.post(
                name: .focusAIChatInput,
                object: services,
                userInfo: [
                    AssistiveCommandUserInfoKey.insertText: request.prompt,
                    AssistiveCommandUserInfoKey.appendText: false,
                    AssistiveCommandUserInfoKey.submit: true
                ]
            )
            let location: [AnyHashable: Any] = ["filePath": parserPath, "line": 26]
            NotificationCenter.default.post(name: .editorScrollToLine, object: nil, userInfo: location)
            NotificationCenter.default.post(name: .editorFlashLine, object: nil, userInfo: location)
        }
    }
}
