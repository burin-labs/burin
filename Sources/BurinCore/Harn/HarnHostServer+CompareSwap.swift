import Foundation

extension HarnHostServer {
    func handleFSCompareSwapText(params: ACPValue?) -> ACPValue {
        guard let obj = params?.objectValue,
              let path = obj["path"]?.stringValue,
              let content = obj["content"]?.stringValue,
              let expectedHash = obj["expected_hash"]?.stringValue else {
            return compareSwapFailure("missing path, content, or expected_hash")
        }
        let input: [String: Any] = [
            "path": path,
            "content": content,
            "expected_hash": expectedHash,
            "overwrite": true
        ]
        let outcome = if let toolExecutor = environment.toolExecutor {
            toolExecutor.compareSwapText(input)
        } else {
            compareSwapFallback(path: path, content: content, expectedHash: expectedHash)
        }
        if outcome.disposition == .applied {
            environment.notifyFilesChanged([HarnHostServer.resolvePath(path, root: environment.projectRoot)])
        }
        return compareSwapResponse(outcome, expectedHash: expectedHash)
    }

    private func compareSwapFallback(path: String, content: String, expectedHash: String) -> FileWriteOutcome {
        fileMutationFallbackLock.withLock { _ in
            do {
                let place = try ToolPath(path, roots: environment.allProjectRoots)
                return try CoreToolExecutor.compareSwap(
                    content, at: place, path: path, expectedHash: expectedHash
                ) { _ in
                    let written = try place.write(Data(content.utf8))
                    return "Wrote \(OutputManager.lineCount(content)) lines to \(path)\(written.note)"
                }
            } catch {
                return .failed(BlockingPathComponentError.message(error, context: "failed to write \(path)"))
            }
        }
    }

    private func compareSwapFailure(_ message: String) -> ACPValue {
        .object([
            "success": .bool(false),
            "result": .string(FileWriteDisposition.failed.rawValue),
            "message": .string(message)
        ])
    }

    private func compareSwapResponse(_ outcome: FileWriteOutcome, expectedHash: String) -> ACPValue {
        .object([
            "success": .bool(outcome.succeeded),
            "result": .string(outcome.disposition.rawValue),
            "stale_base": .bool(outcome.disposition == .staleBase),
            "current_hash": outcome.currentHash.map(ACPValue.string) ?? .null,
            "before_sha256": outcome.currentHash.map(ACPValue.string) ?? .null,
            "after_sha256": outcome.afterHash.map(ACPValue.string) ?? .null,
            "expected_hash": .string(expectedHash),
            "bytes_written": .int(outcome.bytesWritten),
            "message": .string(outcome.message)
        ])
    }
}
