import Foundation

extension HarnHostServer {
    func handleFSWriteFile(params: ACPValue?) -> ACPValue {
        guard let obj = params?.objectValue,
              let path = obj["path"]?.stringValue,
              let content = obj["content"]?.stringValue else {
            return .object(["error": .string("missing path or content")])
        }
        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        if let error = validateWorkspacePath(fullPath) {
            return .object([
                "success": .bool(false),
                "message": .string(error),
                "is_error": .bool(true)
            ])
        }

        if let toolExecutor = environment.toolExecutor {
            let overwrite = obj["overwrite"]?.boolValue ?? true
            let input: [String: Any] = [
                "path": path, "content": content, "overwrite": overwrite
            ]
            let (message, isError) = toolExecutor.writeFile(input)
            if isError {
                return .object(["success": .bool(false), "message": .string(message)])
            }
        } else if let failure = fallbackWrite(path: path, fullPath: fullPath, content: content) {
            return .object([
                "success": .bool(false),
                "message": .string(failure),
                "is_error": .bool(true)
            ])
        }

        environment.notifyFilesChanged([fullPath])
        return .object(["success": .bool(true)])
    }

    private func fallbackWrite(path: String, fullPath: String, content: String) -> String? {
        fileMutationFallbackLock.withLock { _ in
            do {
                try MutationDirectories.ensureParent(
                    ofFile: fullPath,
                    action: "write",
                    displayPath: path,
                    projectRoot: environment.projectRoot
                )
                try content.write(toFile: fullPath, atomically: true, encoding: .utf8)
                return nil
            } catch {
                return MutationDirectories.failureMessage(error, context: "failed to write \(path)")
            }
        }
    }
}
