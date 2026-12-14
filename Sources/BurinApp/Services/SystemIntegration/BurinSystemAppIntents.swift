//
//  BurinSystemAppIntents.swift
//  BurinApp
//

import Foundation
import AppIntents

struct RunBurinAgentTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Burin Agent Task"
    static let description = IntentDescription("Start a Burin agent task in the current or requested project.")
    static let openAppWhenRun = true

    @Parameter(title: "Prompt")
    var prompt: String

    @Parameter(title: "Project Path")
    var projectPath: String?

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            SystemIntegrationActionDispatcher.dispatch(
                .runAgentTask(prompt: prompt, projectPath: projectPath)
            )
        }
        return .result()
    }
}

struct OpenBurinProjectIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Burin Project"
    static let description = IntentDescription("Open a local project folder in Burin Code.")
    static let openAppWhenRun = true

    @Parameter(title: "Project Path")
    var projectPath: String

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            SystemIntegrationActionDispatcher.dispatch(.openProject(path: projectPath))
        }
        return .result()
    }
}

struct OpenBurinConversationIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Burin Conversation"
    static let description = IntentDescription("Open a saved Burin conversation by ID.")
    static let openAppWhenRun = true

    @Parameter(title: "Conversation ID")
    var conversationID: String

    @Parameter(title: "Project Path")
    var projectPath: String?

    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: conversationID) else {
            throw SystemIntegrationIntentError.invalidConversationID
        }
        await MainActor.run {
            SystemIntegrationActionDispatcher.dispatch(
                .openConversation(id: id, projectPath: projectPath)
            )
        }
        return .result()
    }
}

struct StartBurinDemoIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Burin Demo"
    static let description = IntentDescription("Open the bundled Burin demo project and start the guided agent task.")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            SystemIntegrationActionDispatcher.dispatch(.startDemo)
        }
        return .result()
    }
}

struct BurinSystemAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RunBurinAgentTaskIntent(),
            phrases: [
                "Run a task in \(.applicationName)",
                "Ask \(.applicationName) to run a task"
            ],
            shortTitle: "Run Task",
            systemImageName: "hammer"
        )
        AppShortcut(
            intent: OpenBurinProjectIntent(),
            phrases: [
                "Open a project in \(.applicationName)",
                "Open \(.applicationName) project"
            ],
            shortTitle: "Open Project",
            systemImageName: "folder"
        )
        AppShortcut(
            intent: OpenBurinConversationIntent(),
            phrases: [
                "Open a conversation in \(.applicationName)",
                "Open \(.applicationName) conversation"
            ],
            shortTitle: "Open Conversation",
            systemImageName: "bubble.left.and.bubble.right"
        )
        AppShortcut(
            intent: StartBurinDemoIntent(),
            phrases: [
                "Start the \(.applicationName) demo",
                "Open the \(.applicationName) demo"
            ],
            shortTitle: "Start Demo",
            systemImageName: "play.circle"
        )
    }
}

enum SystemIntegrationIntentError: Error, LocalizedError {
    case invalidConversationID

    var errorDescription: String? {
        switch self {
        case .invalidConversationID:
            return String(localized: "Conversation ID must be a UUID.")
        }
    }
}
