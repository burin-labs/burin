//
//  EditorView+FirstRunDemo.swift
//  BurinApp
//

import Foundation

extension EditorView {
    func runFirstRunDemo(_ request: FirstRunDemoLaunchRequest) {
        guard fileSystem.openFolder(at: request.projectPath) else { return }
        FirstRunDemoProject.configureRunMode(for: request)
        showLLMPanel = true
        conversation.chatMode = .agent

        let parserPath = (request.projectPath as NSString).appendingPathComponent("parser.js")
        fileSystem.revealFile(path: parserPath)
        selectedFilePath = parserPath

        Task { @MainActor in
            await Task.yield()
            await configureConversation()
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
