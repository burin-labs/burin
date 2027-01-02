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
             .openConversation(_, let projectPath):
            path = projectPath
        case .openCanonicalSession(_, let projectPath):
            path = projectPath
        case .startDemo:
            path = nil
        }
        return path.map { ($0 as NSString).standardizingPath }
    }

    /// The project this is about, also when it is the one to open.
    var projectPath: String? {
        if case .openProject(let path) = self { return (path as NSString).standardizingPath }
        return requestedProjectPath
    }

    /// A file opens in the project of its window, whose folder can lie further up.
    func moved(to project: String?) -> Self {
        guard let project, case .openFile(let path, _) = self else { return self }
        return .openFile(path: path, projectPath: project)
    }

    /// What was asked for, in a message.
    var subject: String {
        switch self {
        case .openProject(let path), .openFile(let path, _): (path as NSString).lastPathComponent
        case .runAgentTask: "Your task"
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

/// Gives a request to open something to the window it is for, whoever asked.
@MainActor
final class SystemIntegrationActionHandler {
    static let shared = SystemIntegrationActionHandler()
    /// How long a project may take to open before someone is told.
    static var patience = Duration.seconds(20)

    /// Requests no window can take yet.
    private var waiting: [SystemIntegrationAction] = []
    /// Their projects, each of which a new window was made for.
    private var awaited: Set<String?> = []

    private init() {}

    func handle(_ action: SystemIntegrationAction) {
        waiting.append(action)
        handOut()
    }

    /// Every window calls this when it is there.
    func handOut() {
        var left: [SystemIntegrationAction] = []
        for action in takeWaiting() {
            guard let window = ProjectWindows.shared.window(for: action) else {
                left.append(action)
                continue
            }
            ProjectWindows.shared.show(window)
            window.take(action.moved(to: window.projectPath))
        }
        waiting = left + waiting
        guard !ProjectWindows.shared.isStarting else { return }
        let projects = Set(waiting.map(\.projectPath))
        let new = projects.subtracting(awaited)
        awaited = projects
        for _ in new { ProjectWindows.shared.openNew() }
    }

    func takeWaiting() -> [SystemIntegrationAction] {
        defer { waiting = [] }
        return waiting
    }

    /// A window can't open this any more. Another one with the project does, or
    /// a message names what was not opened.
    func handOver(_ action: SystemIntegrationAction, because reason: String) {
        if let path = action.projectPath, ProjectWindows.shared.open.contains(where: { $0.projectPath == path }) {
            handle(action)
        } else {
            NotificationManager.shared.addNotification(.warning(
                "\(action.subject) was not opened", detail: "\(reason) Open it again."
            ))
        }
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
        SystemIntegrationActionHandler.shared.handle(action)
    }
}
