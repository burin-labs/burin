//
//  HarnHostServer+RuntimeWorkspaceHostCapabilities.swift
//  BurinCore
//

import Foundation

extension HarnHostServer {
    func handleRuntimeReadResource(params: ACPValue) -> ACPValue {
        let rawPath = params.objectValue?["path"]?.stringValue ?? ""
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .object([
                "content": .null,
                "error": .string("missing path"),
                "is_error": .bool(true)
            ])
        }

        let bundlePrefix = "Sources/BurinCore/Resources/pipelines/"
        let normalizedPath: String
        if trimmed.hasPrefix(bundlePrefix) {
            normalizedPath = String(trimmed.dropFirst(bundlePrefix.count))
        } else if trimmed.hasPrefix("./") {
            normalizedPath = String(trimmed.dropFirst(2))
        } else {
            normalizedPath = trimmed
        }

        guard let resourceRoot = BurinCoreResources.bundle.resourceURL?.appendingPathComponent("pipelines") else {
            return .object([
                "content": .null,
                "error": .string("pipeline resource root unavailable"),
                "is_error": .bool(true)
            ])
        }

        let resolved = resourceRoot.appendingPathComponent(normalizedPath).standardizedFileURL
        let root = resourceRoot.standardizedFileURL.path
        guard resolved.path == root || resolved.path.hasPrefix(root + "/") else {
            return .object([
                "content": .null,
                "error": .string("resource path escapes pipeline root: \(trimmed)"),
                "is_error": .bool(true)
            ])
        }

        guard let content = try? String(contentsOf: resolved, encoding: .utf8) else {
            return .object([
                "content": .null,
                "error": .string("resource not found: \(normalizedPath)"),
                "is_error": .bool(true)
            ])
        }
        return .object(["content": .string(content)])
    }
    func handleWorkspaceDelete(params: ACPValue) -> ACPValue {
        let path = params.objectValue?["path"]?.stringValue ?? ""
        guard !path.isEmpty else {
            return .object([
                "success": .bool(false),
                "message": .string("missing path")
            ])
        }

        // Allow deletion of temp output files (absolute paths in the system temp directory)
        let tempPrefix = FileManager.default.temporaryDirectory.path
        if path.hasPrefix(tempPrefix) {
            let success = OutputManager.cleanupTempFile(path)
            return .object([
                "success": .bool(success),
                "message": .string(success ? "deleted \(path)" : "failed to delete temp file \(path)")
            ])
        }

        if let toolExec = environment.toolExecutor {
            let (message, isError) = toolExec.deleteFile(["path": path])
            if !isError {
                environment.notifyFilesChanged([path])
            }
            return .object([
                "success": .bool(!isError),
                "message": .string(message)
            ])
        }

        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        if let error = validateWorkspacePath(fullPath) {
            return .object([
                "success": .bool(false),
                "message": .string(error)
            ])
        }
        do {
            try FileManager.default.removeItem(atPath: fullPath)
            InvalidationCascade.invalidateCaches(path: fullPath, projectRoot: environment.projectRoot)
            environment.notifyFilesChanged([fullPath])
            return .object([
                "success": .bool(true),
                "message": .string("deleted \(path)")
            ])
        } catch {
            return .object([
                "success": .bool(false),
                "message": .string("Failed to delete \(path): \(error.localizedDescription)")
            ])
        }
    }
    func handleWorkspaceMove(params: ACPValue) -> ACPValue {
        let path = params.objectValue?["path"]?.stringValue
            ?? params.objectValue?["source_path"]?.stringValue
            ?? ""
        let newPath = params.objectValue?["new_path"]?.stringValue
            ?? params.objectValue?["target_path"]?.stringValue
            ?? ""

        guard !path.isEmpty, !newPath.isEmpty else {
            return .object([
                "success": .bool(false),
                "message": .string("missing path or new_path")
            ])
        }

        if let toolExec = environment.toolExecutor {
            let (message, isError) = toolExec.moveFile([
                "path": path,
                "new_path": newPath
            ])
            if !isError {
                environment.notifyFilesChanged([path, newPath])
            }
            return .object([
                "success": .bool(!isError),
                "message": .string(message)
            ])
        }

        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        let fullNewPath = HarnHostServer.resolvePath(newPath, root: environment.projectRoot)
        if let error = validateWorkspacePath(fullPath) {
            return .object([
                "success": .bool(false),
                "message": .string(error)
            ])
        }
        if let error = validateWorkspacePath(fullNewPath) {
            return .object([
                "success": .bool(false),
                "message": .string(error)
            ])
        }
        do {
            try MutationDirectories.ensureParent(
                ofFile: fullNewPath,
                action: "move \(path) to",
                displayPath: newPath,
                projectRoot: environment.projectRoot
            )
            try FileManager.default.moveItem(atPath: fullPath, toPath: fullNewPath)
            InvalidationCascade.invalidateCaches(path: fullPath, projectRoot: environment.projectRoot)
            InvalidationCascade.invalidateCaches(path: fullNewPath, projectRoot: environment.projectRoot)
            environment.notifyFilesChanged([path, newPath])
            return .object([
                "success": .bool(true),
                "message": .string("moved \(path) → \(newPath)")
            ])
        } catch {
            return .object([
                "success": .bool(false),
                "message": .string(MutationDirectories.failureMessage(error, context: "Failed to move \(path)"))
            ])
        }
    }
    func handleWorkspaceCreateDirectory(params: ACPValue) -> ACPValue {
        let path = params.objectValue?["path"]?.stringValue ?? ""
        guard !path.isEmpty else {
            return .object([
                "success": .bool(false),
                "message": .string("missing path")
            ])
        }

        if let toolExec = environment.toolExecutor {
            let (message, isError) = toolExec.createDirectory(["path": path])
            if !isError {
                environment.notifyFilesChanged([path])
            }
            return .object([
                "success": .bool(!isError),
                "message": .string(message)
            ])
        }

        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        if let error = validateWorkspacePath(fullPath) {
            return .object([
                "success": .bool(false),
                "message": .string(error)
            ])
        }
        do {
            try MutationDirectories.ensure(
                directory: fullPath,
                action: "create directory",
                displayPath: path,
                projectRoot: environment.projectRoot
            )
            InvalidationCascade.invalidateCaches(path: fullPath, projectRoot: environment.projectRoot)
            environment.notifyFilesChanged([path])
            return .object([
                "success": .bool(true),
                "message": .string("created directory \(path)")
            ])
        } catch {
            return .object([
                "success": .bool(false),
                "message": .string(MutationDirectories.failureMessage(error, context: "Failed to create directory \(path)"))
            ])
        }
    }
}
