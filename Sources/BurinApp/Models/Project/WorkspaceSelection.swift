@MainActor
final class WorkspaceSelection {
    static let shared = WorkspaceSelection()

    private(set) var projectRoot: String?

    func configure(workspace: Workspace?) {
        projectRoot = workspace?.primary.path
    }
}
