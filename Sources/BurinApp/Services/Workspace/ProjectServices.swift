import BurinCore
import Foundation

/// What the app holds for one project, however many windows show it.
///
/// Two windows on the same folder share one of these; two folders share
/// nothing. It is made on first use and given up when the last window on the
/// project closes, so the next window starts from what is stored.
///
/// Anything that belongs to a project goes here as a `let`, made with the
/// project's path, and is reached through a conversation's `project`. Give it
/// no way to be pointed at another project.
@MainActor
final class ProjectServices {
    /// The folder as it was first opened. Nil when no project is open.
    let projectRoot: String?
    let chatHistory: ChatHistoryService

    private var windows: Set<ObjectIdentifier> = []
    var hasWindow: Bool { !windows.isEmpty }

    /// A window without a project gets its own, which nothing else can find.
    init(projectRoot: String? = nil) {
        self.projectRoot = projectRoot
        chatHistory = ChatHistoryService(projectRoot: projectRoot)
    }

    func windowOpened(_ window: ObjectIdentifier) {
        windows.insert(window)
        // The same window came back, and no other has opened the project since.
        if let projectRoot, Self.existing(at: projectRoot) == nil {
            Self.projects[Self.key(projectRoot)] = Weak(services: self)
        }
    }

    /// Whether a window opening this project now would get this object.
    var isCurrent: Bool {
        guard let projectRoot else { return true }
        return Self.existing(at: projectRoot) === self
    }

    func windowClosed(_ window: ObjectIdentifier) {
        guard windows.remove(window) != nil, windows.isEmpty else { return }
        // A closed window's conversation can stay in memory for a while.
        if let projectRoot, isCurrent { Self.projects[Self.key(projectRoot)] = nil }
        chatHistory.lastWindowClosed()
    }

    // MARK: - Every project

    private struct Weak { weak var services: ProjectServices? }
    private static var projects: [String: Weak] = [:]

    /// The project at a folder, however its path is spelled.
    static func at(_ path: String) -> ProjectServices {
        if let existing = existing(at: path) { return existing }
        projects = projects.filter { $0.value.services != nil }
        let services = ProjectServices(projectRoot: path)
        projects[key(path)] = Weak(services: services)
        return services
    }

    /// The project at a folder, if something is using it.
    static func existing(at path: String) -> ProjectServices? { projects[key(path)]?.services }

    /// One spelling per folder.
    static func key(_ path: String) -> String {
        HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: path)).projectRoot.path
    }
}
