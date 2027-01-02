//
//  ReviewedFile.swift
//  burin
//
//  How the review, Undo, `/undo` and `/redo` change a file.
//

import BurinCore
import Foundation
import LSPClient

@MainActor
enum ReviewedFile {
    enum Refusal: LocalizedError {
        case changed(String)
        case notText(String)

        var errorDescription: String? {
            switch self {
            case .changed(let path): L10n.AgentDiff.changedSince(path)
            case .notText(let path): L10n.AgentDiff.notText(path)
            }
        }
    }

    @discardableResult
    static func undo(_ change: ChangedFile, by writer: ProjectFile.Writer) throws -> Bool {
        guard change.hadText else { throw Refusal.notText(shown(change.fullPath, by: writer)) }
        return try replace(
            change.after, with: change.before, at: change.fullPath, hasOtherChanges: change.hasOtherChanges,
            permissions: change.permissions, by: writer
        )
    }

    /// Puts `wanted` where `left` is. Nil is no file. Nothing is written if the
    /// file, or its unsaved text in an open tab, is anything else by now.
    /// - Returns: false if the file was that way already.
    @discardableResult
    static func replace(
        _ left: String?, with wanted: String?, at path: String, hasOtherChanges: Bool = false,
        permissions: Int? = nil, by writer: ProjectFile.Writer
    ) throws -> Bool {
        var place: ToolPath?
        if case .assistant(let roots) = writer { place = try ToolPath(path, roots: roots) }
        let now: Data?
        if let place {
            now = try place.read()
        } else if FileManager.default.fileExists(atPath: path) {
            now = try Data(contentsOf: URL(fileURLWithPath: path))
        } else {
            now = nil
        }
        let goal = wanted.map { Data($0.utf8) }
        guard now != goal else { return false }
        guard !hasOtherChanges, now == left.map({ Data($0.utf8) }), !hasOtherText(than: wanted, inTabOf: path) else {
            throw Refusal.changed(shown(path, by: writer))
        }
        if let goal {
            try ProjectFile.write(goal, to: path, by: writer)
            if let permissions {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
            }
        } else if let place {
            try place.remove()
        } else {
            try FileManager.default.removeItem(atPath: path)
        }
        return true
    }

    private static func hasOtherText(than wanted: String?, inTabOf path: String) -> Bool {
        guard let document = OpenDocuments.document(at: path), document.hasUnsavedChanges else { return false }
        return wanted.map { !document.content.isSameText(as: $0) } ?? true
    }

    static func shown(_ path: String, by writer: ProjectFile.Writer) -> String {
        guard case .assistant(let roots) = writer, let root = roots.first, path.hasPrefix(root + "/") else {
            return (path as NSString).lastPathComponent
        }
        return String(path.dropFirst(root.count + 1))
    }
}
