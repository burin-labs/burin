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
        Result {
            try changingFiles { try ToolPath(path, roots: environment.allProjectRoots).write(Data(content.utf8)) }
        }
    }

    /// The same rule as in `CoreToolExecutor`, for a host that has none: every
    /// change of a file waits for the one before it, and is refused when the run
    /// that asks for it was stopped meanwhile.
    func changingFiles<Answer>(_ change: () throws -> Answer) throws -> Answer {
        try fileMutationFallbackLock.withLock { _ in
            if HostRequest.refusal != nil { throw HostRequest.Stopped() }
            return try change()
        }
    }
}
