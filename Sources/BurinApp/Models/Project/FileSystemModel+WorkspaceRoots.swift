//
//  FileSystemModel+WorkspaceRoots.swift
//  BurinApp
//

import AppKit
import Foundation

extension FileSystemModel {
    func chooseAdditionalRootPath() -> String? {
        chooseWorkspaceDirectory(message: "Choose a folder to add to this workspace")
    }

    func chooseReanchorWorkspacePath() -> String? {
        chooseWorkspaceDirectory(message: "Choose a folder to re-anchor this session")
    }

    func chooseHandoffTargetPath() -> String? {
        chooseWorkspaceDirectory(message: "Choose a folder to open in a new handoff window")
    }

    private func chooseWorkspaceDirectory(message: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = message

        if panel.runModal() == .OK, let url = panel.url {
            return ProjectSecurityScopeManager.shared.prepareProjectURL(url, bookmarkData: nil).url.path
        }
        return nil
    }

    @discardableResult
    func mountWorkspaceRoot(
        path: String,
        mountMode: MountMode,
        mountedAt: Date = Date()
    ) -> WorkspaceRootMountChange {
        guard var workspace else { return .missingWorkspace }
        let change = workspace.addOrUpdateAdditionalRoot(
            path: path,
            mountMode: mountMode,
            mountedAt: mountedAt
        )
        guard change.didChange else { return change }
        self.workspace = workspace
        projectName = workspace.primary.displayName
        return change
    }
}
