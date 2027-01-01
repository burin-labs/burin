import Foundation

extension HarnHostServer {
    func handleFSWriteFile(params: ACPValue?) -> ACPValue {
        guard let obj = params?.objectValue,
              let path = obj["path"]?.stringValue,
              let content = obj["content"]?.stringValue else {
            return .object(["error": .string("missing path or content")])
        }
        let receipt: String
        if let toolExecutor = environment.toolExecutor {
            let overwrite = obj["overwrite"]?.boolValue ?? true
            let input: [String: Any] = [
                "path": path, "content": content, "overwrite": overwrite
            ]
            let (message, isError) = toolExecutor.writeFile(input)
            if isError {
                return .object(["success": .bool(false), "message": .string(message)])
            }
            receipt = message
        } else {
            switch fallbackWrite(path: path, content: content) {
            case .success(let written):
                receipt = "Wrote \(path)\(written.note)"
            case .failure(let error):
                return .object([
                    "success": .bool(false),
                    "message": .string(BlockingPathComponentError.message(error, context: "failed to write \(path)")),
                    "is_error": .bool(true)
                ])
            }
        }

        environment.notifyFilesChanged([HarnHostServer.resolvePath(path, root: environment.projectRoot)])
        return .object(["success": .bool(true), "message": .string(receipt)])
    }

    private func fallbackWrite(path: String, content: String) -> Result<ProjectFile.Outcome, Error> {
        fileMutationFallbackLock.withLock { _ in
            Result { try ToolPath(path, roots: environment.allProjectRoots).write(Data(content.utf8)) }
        }
    }
}
