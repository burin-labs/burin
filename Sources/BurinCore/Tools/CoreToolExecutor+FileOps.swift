//
//  CoreToolExecutor+FileOps.swift
//  BurinCore
//
//  Filesystem mutation primitives used by `HarnHostServer`'s
//  `workspace.write_text` / `workspace.delete` / `workspace.move` /
//  `workspace.create_directory` host capabilities. These integrate with
//  the executor's IDE state — change tracking in `changedFiles`, LSP diagnostic injection via
//  `appendDiagnostics`, and cache invalidation through
//  `InvalidationCascade` — so the agent loop and IDE timeline stay in
//  sync after every mutation.
//
//  Read-side primitives (read_file, list_directory) and the read-only
//  outline / search / git tools migrated to Harn pipelines. They reach
//  Swift through the read-only `workspace.read_text` / `workspace.list`
//  / `workspace.search` host capabilities, none of which need the IDE
//  state these methods carry.
//

import Foundation
import Crypto

enum FileWriteDisposition: String, Sendable, Equatable {
    case applied
    case failed
    case noOp = "no_op"
    case staleBase = "stale_base"
}

struct FileWriteOutcome: Sendable, Equatable {
    let message: String
    let disposition: FileWriteDisposition
    let currentHash: String?
    let afterHash: String?
    let bytesWritten: Int

    var isError: Bool {
        disposition == .failed || disposition == .staleBase
    }

    var succeeded: Bool {
        disposition == .applied || disposition == .noOp
    }

    static func refused(_ reason: String) -> FileWriteOutcome {
        FileWriteOutcome(message: reason, disposition: .failed, currentHash: nil, afterHash: nil, bytesWritten: 0)
    }
}

extension CoreToolExecutor {

    // MARK: - Write

    /// Every change of a file goes through here. It waits for the one before it,
    /// and is refused when the reply that asks for it was stopped meanwhile.
    private func changingFiles<Answer>(else refused: (String) -> Answer, _ change: () -> Answer) -> Answer {
        Self.fileMutationLock.withLock { _ in HostRequest.refusal.map(refused) ?? change() }
    }

    public func writeFile(_ input: [String: Any]) -> (String, Bool) {
        let outcome = changingFiles(else: FileWriteOutcome.refused) {
            writeFileUnlocked(input)
        }
        return (outcome.message, outcome.isError)
    }

    func compareSwapText(_ input: [String: Any]) -> FileWriteOutcome {
        changingFiles(else: FileWriteOutcome.refused) {
            guard let path = input["path"] as? String,
                  let content = input["content"] as? String,
                  let expectedHash = input["expected_hash"] as? String else {
                return FileWriteOutcome(
                    message: "Missing required parameters: path, content, expected_hash",
                    disposition: .failed,
                    currentHash: nil,
                    afterHash: nil,
                    bytesWritten: 0
                )
            }
            let resolved = resolvePath(path)
            if let error = validatePathInProject(resolved) {
                return FileWriteOutcome(
                    message: error,
                    disposition: .failed,
                    currentHash: nil,
                    afterHash: nil,
                    bytesWritten: 0
                )
            }
            guard let currentData = try? Data(contentsOf: URL(fileURLWithPath: resolved)) else {
                return FileWriteOutcome(
                    message: "Guarded edit requires an existing file at \(path). No bytes were written.",
                    disposition: .failed,
                    currentHash: nil,
                    afterHash: nil,
                    bytesWritten: 0
                )
            }
            let currentHash = Self.contentHashLabel(currentData)
            guard currentHash == expectedHash else {
                return FileWriteOutcome(
                    message: "The file changed after the anchored read. Re-read it before retrying; no bytes were written.",
                    disposition: .staleBase,
                    currentHash: currentHash,
                    afterHash: Self.contentHashLabel(Data(content.utf8)),
                    bytesWritten: 0
                )
            }
            let afterData = Data(content.utf8)
            let afterHash = Self.contentHashLabel(afterData)
            if currentData == afterData {
                return FileWriteOutcome(
                    message: "No content change for \(path)",
                    disposition: .noOp,
                    currentHash: currentHash,
                    afterHash: afterHash,
                    bytesWritten: 0
                )
            }
            let write = writeFileUnlocked(input.merging(["overwrite": true]) { _, new in new })
            return FileWriteOutcome(
                message: write.message,
                disposition: write.disposition,
                currentHash: currentHash,
                afterHash: write.disposition == .applied || write.disposition == .noOp ? afterHash : nil,
                bytesWritten: write.disposition == .applied ? afterData.count : 0
            )
        }
    }

    public static func contentHashLabel(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).hexEncodedString()
    }

    private func writeFileUnlocked(_ input: [String: Any]) -> FileWriteOutcome {
        guard let path = input["path"] as? String,
              let content = input["content"] as? String else {
            return FileWriteOutcome(
                message: "Missing required parameters: path, content",
                disposition: .failed,
                currentHash: nil,
                afterHash: nil,
                bytesWritten: 0
            )
        }

        let resolved = resolvePath(path)

        if let err = validatePathInProject(resolved) {
            return FileWriteOutcome(
                message: err,
                disposition: .failed,
                currentHash: nil,
                afterHash: nil,
                bytesWritten: 0
            )
        }
        let fileExistedBefore = fm.fileExists(atPath: resolved)

        // Block overwrites of existing files unless explicitly allowed.
        // Auto-allow overwrite when the existing file is empty (common LLM pattern:
        // model creates empty file to "create directory", then tries to write content).
        let overwrite = input["overwrite"] as? Bool ?? false
        if !overwrite && fm.fileExists(atPath: resolved) {
            let existingSize = (try? fm.attributesOfItem(atPath: resolved)[.size] as? UInt64) ?? 1
            if existingSize > 0 {
                return FileWriteOutcome(
                    message: "File already exists: \(path). Refusing to replace existing content without explicit overwrite permission.",
                    disposition: .failed,
                    currentHash: nil,
                    afterHash: nil,
                    bytesWritten: 0
                )
            }
        }

        let writeOldContent = (try? String(contentsOfFile: resolved, encoding: .utf8)) ?? ""
        return persistFile(
            path: path,
            resolved: resolved,
            content: content,
            previousContent: writeOldContent,
            existedBefore: fileExistedBefore
        )
    }

    private func persistFile(
        path: String,
        resolved: String,
        content: String,
        previousContent: String,
        existedBefore: Bool
    ) -> FileWriteOutcome {
        do {
            // A file where a directory is needed is refused, never removed:
            // `README.md/x` must not destroy README.md.
            try MutationDirectories.ensureParent(
                ofFile: resolved,
                action: "write",
                displayPath: path,
                projectRoot: projectRoot
            )
            try content.write(toFile: resolved, atomically: true, encoding: .utf8)
            fileReadCache = fileReadCache.filter { !$0.key.hasPrefix(resolved) }
            let lineCount = OutputManager.lineCount(content)
            changedFiles.append(ChangedFile(
                path: path,
                toolName: "write_file",
                summary: "\(lineCount) lines written",
                oldContent: previousContent,
                newContent: content,
                existedBefore: existedBefore
            ))
            InvalidationCascade.invalidateCaches(path: resolved, projectRoot: projectRoot)
            let msg = appendDiagnostics(to: "Wrote \(lineCount) lines to \(path)", forFile: path)
            return FileWriteOutcome(
                message: msg,
                disposition: .applied,
                currentHash: nil,
                afterHash: Self.contentHashLabel(Data(content.utf8)),
                bytesWritten: Data(content.utf8).count
            )
        } catch {
            return FileWriteOutcome(
                message: MutationDirectories.failureMessage(error, context: "Failed to write file"),
                disposition: .failed,
                currentHash: nil,
                afterHash: nil,
                bytesWritten: 0
            )
        }
    }

    // MARK: - Delete

    public func deleteFile(_ input: [String: Any]) -> (String, Bool) {
        changingFiles(else: { ($0, true) }, { deleteFileUnlocked(input) })
    }

    private func deleteFileUnlocked(_ input: [String: Any]) -> (String, Bool) {
        let path = (input["path"] as? String) ?? ""
        guard !path.isEmpty else { return ("Path is required", true) }
        let resolved = resolvePath(path)

        if let err = validatePathInProject(resolved) {
            return (err, true)
        }

        guard fm.fileExists(atPath: resolved) else {
            return ("File not found: \(path)", true)
        }

        let url = URL(fileURLWithPath: resolved)
        let deletedContent = (try? String(contentsOfFile: resolved, encoding: .utf8)) ?? ""
        do {
            #if canImport(AppKit)
            // macOS — move to system Trash so the user can recover via Finder.
            // Routed through `trashHandler` so tests can stub it out and avoid
            // leaving artifacts in the developer's real `~/.Trash`.
            try trashHandler(url)
            fileReadCache = fileReadCache.filter { !$0.key.hasPrefix(resolved) }
            changedFiles.append(ChangedFile(
                path: path,
                toolName: "delete_file",
                summary: "moved to Trash",
                oldContent: deletedContent,
                newContent: "",
                existedBefore: true
            ))
            InvalidationCascade.invalidateCaches(path: resolved, projectRoot: projectRoot)
            return ("Moved to Trash: \(path)", false)
            #else
            // Linux/Windows — no uniform system trash. Stash into `.burin/trash/`.
            let trashDir = try BurinGitignoreManager.ensureProjectBurinSubdirectory(
                projectRoot: projectRoot,
                relativePath: "trash"
            )
            let timestamp = Int(Date().timeIntervalSince1970)
            let stashed = (trashDir as NSString).appendingPathComponent("\(timestamp)-\(url.lastPathComponent)")
            try fm.moveItem(atPath: resolved, toPath: stashed)
            fileReadCache = fileReadCache.filter { !$0.key.hasPrefix(resolved) }
            changedFiles.append(ChangedFile(
                path: path,
                toolName: "delete_file",
                summary: "moved to .burin/trash/",
                oldContent: deletedContent,
                newContent: "",
                existedBefore: true
            ))
            InvalidationCascade.invalidateCaches(path: resolved, projectRoot: projectRoot)
            return ("Moved to .burin/trash/: \(path)", false)
            #endif
        } catch {
            return ("Failed to delete \(path): \(error.localizedDescription)", true)
        }
    }

    // MARK: - Move / Create Directory

    public func moveFile(_ input: [String: Any]) -> (String, Bool) {
        changingFiles(else: { ($0, true) }, { moveFileUnlocked(input) })
    }

    private func moveFileUnlocked(_ input: [String: Any]) -> (String, Bool) {
        let path = input["path"] as? String ?? ""
        let newPath = input["new_path"] as? String ?? ""
        guard !path.isEmpty, !newPath.isEmpty else {
            return ("Missing required parameters: path, new_path", true)
        }
        let resolved = resolvePath(path)
        let resolvedNew = resolvePath(newPath)
        if let err = validatePathInProject(resolved) {
            return (err, true)
        }
        if let err = validatePathInProject(resolvedNew) {
            return (err, true)
        }
        do {
            try MutationDirectories.ensureParent(
                ofFile: resolvedNew,
                action: "move \(path) to",
                displayPath: newPath,
                projectRoot: projectRoot
            )
            try FileManager.default.moveItem(atPath: resolved, toPath: resolvedNew)
            InvalidationCascade.invalidateCaches(path: resolved, projectRoot: projectRoot)
            InvalidationCascade.invalidateCaches(path: resolvedNew, projectRoot: projectRoot)
            return ("Moved \(path) → \(newPath)", false)
        } catch {
            return (MutationDirectories.failureMessage(error, context: "Error moving \(path)"), true)
        }
    }

    public func createDirectory(_ input: [String: Any]) -> (String, Bool) {
        changingFiles(else: { ($0, true) }, { createDirectoryUnlocked(input) })
    }

    private func createDirectoryUnlocked(_ input: [String: Any]) -> (String, Bool) {
        let path = input["path"] as? String ?? ""
        guard !path.isEmpty else {
            return ("Missing required parameter: path", true)
        }
        let resolved = resolvePath(path)
        if let err = validatePathInProject(resolved) {
            return (err, true)
        }
        do {
            try MutationDirectories.ensure(
                directory: resolved,
                action: "create directory",
                displayPath: path,
                projectRoot: projectRoot
            )
            InvalidationCascade.invalidateCaches(path: resolved, projectRoot: projectRoot)
            return ("Created directory \(path)", false)
        } catch {
            return (MutationDirectories.failureMessage(error, context: "Error creating directory \(path)"), true)
        }
    }
}
