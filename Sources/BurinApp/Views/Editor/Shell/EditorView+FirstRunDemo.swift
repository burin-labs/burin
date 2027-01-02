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
