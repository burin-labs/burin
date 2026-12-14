import Foundation
import BurinCore

class ToolExecutor: CoreToolExecutor {
    required init(projectRoot: String) {
        super.init(projectRoot: projectRoot)
    }

    convenience init(workspace: Workspace) {
        self.init(projectRoot: workspace.primary.path)
        apply(workspace: workspace)
    }

    func apply(workspace: Workspace) {
        applyWorkspace(
            projectRoot: workspace.primary.path,
            additionalRoots: workspace.toolAdditionalRootPaths,
            readOnlyAdditionalRoots: workspace.readOnlyAdditionalRootPaths
        )
    }

    /// Get structured file changes for diff preview
    func getFileChanges() -> [ChangedFile] {
        changedFiles
    }

}
