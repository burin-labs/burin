import Foundation

extension HarnHostServer {
    func handleFSCompareSwapText(params: ACPValue?) -> ACPValue {
        guard let obj = params?.objectValue,
              let path = obj["path"]?.stringValue,
              let content = obj["content"]?.stringValue,
              let expectedHash = obj["expected_hash"]?.stringValue else {
            return compareSwapFailure("missing path, content, or expected_hash")
        }
        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        if let error = validateWorkspacePath(fullPath) {
            return compareSwapFailure(error)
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
            compareSwapFallback(path: path, fullPath: fullPath, content: content, expectedHash: expectedHash)
        }
        if outcome.disposition == .applied {
            environment.notifyFilesChanged([fullPath])
        }
        return compareSwapResponse(outcome, expectedHash: expectedHash)
    }

    private func compareSwapFallback(
        path: String,
        fullPath: String,
        content: String,
        expectedHash: String
    ) -> FileWriteOutcome {
        fileMutationFallbackLock.withLock { _ in
            guard let currentData = try? Data(contentsOf: URL(fileURLWithPath: fullPath)) else {
                return FileWriteOutcome(
                    message: "Guarded edit requires an existing file at \(path). No bytes were written.",
                    disposition: .failed,
                    currentHash: nil,
                    afterHash: nil,
                    bytesWritten: 0
                )
            }
            let currentHash = CoreToolExecutor.contentHashLabel(currentData)
            let afterData = Data(content.utf8)
            let afterHash = CoreToolExecutor.contentHashLabel(afterData)
            guard currentHash == expectedHash else {
                return staleCompareSwapOutcome(currentHash: currentHash, afterHash: afterHash)
            }
            if currentData == afterData {
                return FileWriteOutcome(
                    message: "No content change for \(path)",
                    disposition: .noOp,
                    currentHash: currentHash,
                    afterHash: afterHash,
                    bytesWritten: 0
                )
            }
            return writeCompareSwapPostimage(
                path: path,
                fullPath: fullPath,
                currentHash: currentHash,
                afterData: afterData,
                afterHash: afterHash
            )
        }
    }

    private func writeCompareSwapPostimage(
        path: String,
        fullPath: String,
        currentHash: String,
        afterData: Data,
        afterHash: String
    ) -> FileWriteOutcome {
        do {
            try MutationDirectories.refuseBlocked(
                (fullPath as NSString).deletingLastPathComponent,
                action: "write",
                displayPath: path,
                projectRoot: environment.projectRoot
            )
            let written = try ProjectFile.write(afterData, to: fullPath, by: .assistant(roots: environment.allProjectRoots))
            return FileWriteOutcome(
                message: "Wrote \(OutputManager.lineCount(String(bytes: afterData, encoding: .utf8) ?? "")) lines to \(path)\(written.note)",
                disposition: .applied,
                currentHash: currentHash,
                afterHash: afterHash,
                bytesWritten: afterData.count
            )
        } catch {
            return FileWriteOutcome(
                message: MutationDirectories.failureMessage(error, context: "failed to write \(path)"),
                disposition: .failed,
                currentHash: currentHash,
                afterHash: currentHash,
                bytesWritten: 0
            )
        }
    }

    private func staleCompareSwapOutcome(currentHash: String, afterHash: String) -> FileWriteOutcome {
        FileWriteOutcome(
            message: "The file changed after the anchored read. Re-read it before retrying; no bytes were written.",
            disposition: .staleBase,
            currentHash: currentHash,
            afterHash: afterHash,
            bytesWritten: 0
        )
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
