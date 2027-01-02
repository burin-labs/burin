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
        services.go(to: .init(path: parserPath, line: 26, isMarked: true), takesKeyboard: false)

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
        }
    }
}
