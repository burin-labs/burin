//
//  HarnHostServer+WorkspacePathValidation.swift
//  BurinCore
//

import Foundation

extension HarnHostServer {
    func validatedWorkspaceReadPath(_ path: String) -> (resolved: String, error: String?) {
        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        return (fullPath, validateWorkspaceReadPath(fullPath))
    }
}
