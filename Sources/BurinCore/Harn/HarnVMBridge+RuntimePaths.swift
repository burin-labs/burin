import Foundation

import BurinHostCoreBindings

extension HarnVMBridge {
    static func agentWorkspaceRoot(projectRoot: String, environment: [String: String]) throws -> String {
        guard !projectRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let paths = runtimePaths(projectRoot: projectRoot, environment: environment),
              !paths.projectRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HarnVMError.workspaceRootRequired
        }
        return paths.projectRoot
    }

    /// Canonical runtime roots Burin expects Harn to use inside a project.
    /// Keeping these explicit makes the host/runtime boundary stable even as
    /// Harn evolves its internal path model.
    public static func runtimePaths(
        projectRoot: String,
        environment: [String: String] = [:]
    ) -> HarnRuntimePaths? {
        guard !projectRoot.isEmpty else { return nil }

        let root = normalizedHarnPath(environment["HARN_PROJECT_ROOT"] ?? projectRoot)
        let stateRoot = environment["HARN_STATE_DIR"]
        let runRoot = environment["HARN_RUN_DIR"]
        let worktreeRoot = environment["HARN_WORKTREE_DIR"]

        return HarnRuntimePaths(
            projectRoot: root,
            stateRoot: stateRoot,
            runRoot: runRoot,
            worktreeRoot: worktreeRoot
        )
    }

    static let modelCallsDisabledKey = "HARN_LLM_CALLS_DISABLED"

    public static func runtimeEnvironment(
        projectRoot: String,
        baseEnvironment: [String: String] = [:]
    ) -> [String: String] {
        var env = baseEnvironment
        guard let paths = runtimePaths(projectRoot: projectRoot, environment: env) else { return env }

        if env["HARN_PROJECT_ROOT"] == nil {
            env["HARN_PROJECT_ROOT"] = paths.projectRoot
        }
        if env["HARN_STATE_DIR"] == nil {
            env["HARN_STATE_DIR"] = prepareDefaultHarnStateDirectory(projectRoot: paths.projectRoot)
        }
        if env["HARN_RUN_DIR"] == nil {
            env["HARN_RUN_DIR"] = paths.runRoot
        }
        if env["HARN_WORKTREE_DIR"] == nil {
            env["HARN_WORKTREE_DIR"] = paths.worktreeRoot
        }
        // With prepared answers, Harn takes those and asks no model: not for the
        // turn, and not for a summary, a name or a caption beside it.
        if TestbenchRunSettings.saved(in: projectRoot).mode == .mock {
            env[modelCallsDisabledKey] = "1"
        }
        return env
    }
}
