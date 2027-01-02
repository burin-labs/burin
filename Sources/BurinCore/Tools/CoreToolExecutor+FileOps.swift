//
//  CoreToolExecutor+FileOps.swift
//  BurinCore
//
//  Filesystem mutation primitives used by `HarnHostServer`'s
//  `workspace.write_text` / `workspace.delete` / `workspace.move` /
//  `workspace.create_directory` host capabilities. These integrate with
//  the executor's IDE state — change tracking in `changedFiles` and cache
//  invalidation through `InvalidationCascade` — so the agent loop and IDE
//  timeline stay in sync after every mutation.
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

    static func failed(_ message: String) -> FileWriteOutcome {
        FileWriteOutcome(message: message, disposition: .failed, currentHash: nil, afterHash: nil, bytesWritten: 0)
    }

    var isError: Bool {
        disposition == .failed || disposition == .staleBase
    }

    var succeeded: Bool {
        disposition == .applied || disposition == .noOp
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
        let outcome = changingFiles(else: FileWriteOutcome.failed) {
            writeFileUnlocked(input)
        }
        return (outcome.message, outcome.isError)
    }

    func compareSwapText(_ input: [String: Any]) -> FileWriteOutcome {
        guard let path = input["path"] as? String,
              let content = input["content"] as? String,
              let expectedHash = input["expected_hash"] as? String else {
            return .failed("Missing required parameters: path, content, expected_hash")
        }
        return changingFiles(else: FileWriteOutcome.failed) {
            do {
                let place = try ToolPath(path, roots: writableRoots)
                return try Self.compareSwap(content, at: place, path: path, expectedHash: expectedHash) { previous in
                    try persistFile(path: path, place: place, content: content, previous: previous)
                }
            } catch {
                return .failed(BlockingPathComponentError.message(error, context: "Failed to write file"))
            }
        }
    }

    /// What was compared is what is replaced: both use the same open folder.
    static func compareSwap(
        _ content: String, at place: ToolPath, path: String, expectedHash: String,
        write: (_ previous: Data) throws -> String
    ) throws -> FileWriteOutcome {
        guard let current = try place.read() else {
            return .failed("Guarded edit requires an existing file at \(path). No bytes were written.")
        }
        let after = Data(content.utf8)
        let (currentHash, afterHash) = (contentHashLabel(current), contentHashLabel(after))
        func outcome(_ message: String, _ disposition: FileWriteDisposition, bytes: Int = 0) -> FileWriteOutcome {
            FileWriteOutcome(
                message: message, disposition: disposition,
                currentHash: currentHash, afterHash: afterHash, bytesWritten: bytes
            )
        }
        guard currentHash == expectedHash else {
            return outcome(
                "The file changed after the anchored read. Re-read it before retrying; no bytes were written.", .staleBase
            )
        }
        guard current != after else { return outcome("No content change for \(path)", .noOp) }
        return outcome(try write(current), .applied, bytes: after.count)
    }

    public static func contentHashLabel(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).hexEncodedString()
    }

    private func writeFileUnlocked(_ input: [String: Any]) -> FileWriteOutcome {
        guard let path = input["path"] as? String,
              let content = input["content"] as? String else {
            return .failed("Missing required parameters: path, content")
        }
        do {
            let place = try ToolPath(path, roots: writableRoots)
            let previous = try place.read()
            // Block overwrites of existing files unless explicitly allowed.
            // Auto-allow overwrite when the existing file is empty (common LLM pattern:
            // model creates empty file to "create directory", then tries to write content).
            if input["overwrite"] as? Bool != true, previous?.isEmpty == false {
                return .failed("File already exists: \(path). Refusing to replace existing content without explicit overwrite permission.")
            }
            let message = try persistFile(path: path, place: place, content: content, previous: previous)
            let data = Data(content.utf8)
            return FileWriteOutcome(
                message: message, disposition: .applied, currentHash: nil,
                afterHash: Self.contentHashLabel(data), bytesWritten: data.count
            )
        } catch {
            return .failed(BlockingPathComponentError.message(error, context: "Failed to write file"))
        }
    }

    private func persistFile(path: String, place: ToolPath, content: String, previous: Data?) throws -> String {
        let written = try place.write(Data(content.utf8))
        let lineCount = OutputManager.lineCount(content)
        var change = ChangedFile(
            path: path, fullPath: place.full, toolName: "write_file", summary: "\(lineCount) lines written",
            oldContent: previous.flatMap(Self.text) ?? "", newContent: content, existedBefore: previous != nil
        )
        change.hadText = previous.map { Self.text($0) != nil } ?? true
        record(change, at: place)
        return "Wrote \(lineCount) lines to \(path)\(written.note)"
    }

    private func record(_ change: ChangedFile, at place: ToolPath) {
        var change = change
        change.toolCallID = HostRequest.toolCallID
        changedFiles.append(change)
        InvalidationCascade.invalidateCaches(path: place.full, projectRoot: projectRoot)
    }

    /// Nil when the text would not give back the same bytes.
    private static func text(_ data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        return Data(text.utf8) == data ? text : nil
    }

    // MARK: - For the review

    /// Everything changed since this was last asked.
    public func takeChanges() -> (changes: [ChangedFile], otherPaths: [String]) {
        Self.fileMutationLock.withLock { _ in
            defer { (reviewedChanges, otherChangedPaths) = (changedFiles.count, []) }
            return (Array(changedFiles.dropFirst(reviewedChanges)), otherChangedPaths)
        }
    }

    public func hasChanges(forStep id: String) -> Bool {
        Self.fileMutationLock.withLock { _ in
            changedFiles.dropFirst(reviewedChanges).contains { $0.toolCallID == id }
        }
    }

    /// The editor checks its open tabs and writes under the same lock as the agent.
    /// A later step owns the file even if it wrote the same bytes.
    @MainActor
    public func undoChanges(forStep id: String, restore: (ChangedFile) -> Bool) {
        Self.fileMutationLock.withLock { _ in
            let pending = changedFiles.dropFirst(reviewedChanges)
            let files = pending.filter { $0.toolCallID == id }.perFile()
            var undone: Set<String> = []
            for var file in files {
                let last = pending.last { $0.fullPath == file.fullPath }
                if last?.toolCallID != id || announcedFiles.keys.contains(file.fullPath) {
                    file.hasOtherChanges = true
                }
                if restore(file) { undone.insert(file.fullPath) }
            }
            changedFiles.replaceSubrange(reviewedChanges..., with: pending.filter {
                $0.toolCallID != id || !undone.contains($0.fullPath)
            })
        }
    }

    /// Harn says that it is about to change a file, or has just done so. The
    /// app's own writes are in `changedFiles` already. This adds what a
    /// formatter made of them, and the files that Harn wrote without the app.
    public func keepForReview(_ path: String, written: Bool) {
        Self.fileMutationLock.withLock { _ in
            let place: ToolPath, now: Data?
            do {
                place = try ToolPath(path, roots: writableRoots)
                now = try place.read()
            } catch { return }
            guard written else {
                announcedFiles.updateValue(now, forKey: place.full)
                return
            }
            let announced = announcedFiles.removeValue(forKey: place.full)
            if let announced, announced == now { return }
            guard let index = changedFiles.dropFirst(reviewedChanges).lastIndex(where: { $0.fullPath == place.full }) else {
                if !otherChangedPaths.contains(path) { otherChangedPaths.append(path) }
                return
            }
            let left = ChangedFile.bytes(changedFiles[index].after)
            guard left != now else { return }
            if let announced, announced == left, let text = now.flatMap(Self.text) {
                changedFiles[index].newContent = text
            } else {
                changedFiles[index].hasOtherChanges = true
            }
        }
    }

    // MARK: - Delete

    public func deleteFile(_ input: [String: Any]) -> (String, Bool) {
        changingFiles(else: { ($0, true) }, { deleteFileUnlocked(input) })
    }

    private func deleteFileUnlocked(_ input: [String: Any]) -> (String, Bool) {
        let path = (input["path"] as? String) ?? ""
        guard !path.isEmpty else { return ("Path is required", true) }
        do {
            let place = try ToolPath(path, roots: writableRoots, action: "delete")
            guard try place.exists else { return ("File not found: \(path)", true) }
            // Nothing for a link or a folder, which have no text of their own.
            let previous = ((try? place.read()) ?? nil).flatMap(Self.text)
            let permissions = try? fm.attributesOfItem(atPath: place.full)[.posixPermissions] as? Int
            #if canImport(AppKit)
            // Recoverable in Finder. `trashHandler` lets tests stay out of the
            // real Trash.
            try place.moveToTrash(with: trashHandler)
            let summary = "moved to Trash", message = "Moved to Trash: \(path)"
            #else
            // Linux/Windows have no uniform system Trash.
            let trash = try BurinGitignoreManager.ensureProjectBurinSubdirectory(
                projectRoot: projectRoot,
                relativePath: "trash"
            )
            let name = (place.full as NSString).lastPathComponent
            try place.stash(in: trash, as: "\(Int(Date().timeIntervalSince1970))-\(name)")
            let summary = "moved to .burin/trash/", message = "Moved to .burin/trash/: \(path)"
            #endif
            var change = ChangedFile(
                path: path, fullPath: place.full, toolName: "delete_file", summary: summary,
                oldContent: previous ?? "", newContent: ""
            )
            (change.hadText, change.permissions) = (previous != nil, permissions)
            record(change, at: place)
            return (message, false)
        } catch {
            return (BlockingPathComponentError.message(error, context: "Failed to delete \(path)"), true)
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
        do {
            let place = try ToolPath(path, roots: writableRoots, action: "move")
            let newPlace = try ToolPath(newPath, roots: writableRoots, action: "move \(path) to")
            try place.move(to: newPlace)
            InvalidationCascade.invalidateCaches(path: place.full, projectRoot: projectRoot)
            InvalidationCascade.invalidateCaches(path: newPlace.full, projectRoot: projectRoot)
            return ("Moved \(path) → \(newPath)", false)
        } catch {
            return (BlockingPathComponentError.message(error, context: "Error moving \(path)"), true)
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
        do {
            let place = try ToolPath(path, roots: writableRoots, action: "create directory")
            try place.createFolder()
            InvalidationCascade.invalidateCaches(path: place.full, projectRoot: projectRoot)
            return ("Created directory \(path)", false)
        } catch {
            return (BlockingPathComponentError.message(error, context: "Error creating directory \(path)"), true)
        }
    }
}
