//
//  SystemIntegrationAction.swift
//  BurinApp
//

import Foundation
import AppKit

enum SystemIntegrationAction: Equatable {
    case openProject(path: String)
    case openFile(path: String, projectPath: String)
    case runAgentTask(prompt: String, projectPath: String?, access: AssistantAccess = .automatic)
    /// The person reads the text and sends it.
    case fillMessageBox(text: String, projectPath: String?)
    case openConversation(id: UUID, projectPath: String?)
    case openCanonicalSession(id: String, projectPath: String)
    case startDemo

    var requestedProjectPath: String? {
        let path: String?
        switch self {
        case .openProject:
            path = nil
        case .openFile(_, let projectPath):
            path = projectPath
        case .runAgentTask(_, let projectPath, _),
             .fillMessageBox(_, let projectPath),
             .openConversation(_, let projectPath):
            path = projectPath
        case .openCanonicalSession(_, let projectPath):
            path = projectPath
        case .startDemo:
            path = nil
        }
        return path.map { ($0 as NSString).standardizingPath }
    }

    /// What was asked for, in a message.
    var subject: String {
        switch self {
        case .openProject(let path), .openFile(let path, _): (path as NSString).lastPathComponent
        case .runAgentTask, .fillMessageBox: "Your task"
        case .openConversation, .openCanonicalSession: "The conversation"
        case .startDemo: "The demo"
        }
    }

    var opensSpecificFile: Bool {
        if case .openFile = self { return true }
        return false
    }

    func opensSpecificFile(inProject projectPath: String) -> Bool {
        guard opensSpecificFile,
              let requestedProjectPath else {
            return false
        }
        return (requestedProjectPath as NSString).standardizingPath == (projectPath as NSString).standardizingPath
    }
}

@MainActor
final class SystemIntegrationActionQueue {
    static let shared = SystemIntegrationActionQueue()

    private var actions: [SystemIntegrationAction] = []

    private init() {}

    func enqueue(_ action: SystemIntegrationAction) {
        actions.append(action)
    }

    func drain() -> [SystemIntegrationAction] {
        let pending = actions
        actions.removeAll()
        return pending
    }
}

@MainActor
final class SystemIntegrationActionHandler {
    static let shared = SystemIntegrationActionHandler()
    /// How long a project may take to open before someone is told.
    static var patience = Duration.seconds(20)

    private var handler: ((SystemIntegrationAction) -> Void)?

    private init() {}

    func register(_ handler: @escaping (SystemIntegrationAction) -> Void) {
        self.handler = handler
        for action in SystemIntegrationActionQueue.shared.drain() {
            handler(action)
        }
    }

    func unregister() {
        handler = nil
    }

    @discardableResult
    func handle(_ action: SystemIntegrationAction) -> Bool {
        guard let handler else { return false }
        handler(action)
        return true
    }
}

@MainActor
enum SystemIntegrationActionDispatcher {
    static func dispatch(
        _ action: SystemIntegrationAction,
        activateApp: Bool = true
    ) {
        if activateApp {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        if !SystemIntegrationActionHandler.shared.handle(action) {
            SystemIntegrationActionQueue.shared.enqueue(action)
        }
    }
}
