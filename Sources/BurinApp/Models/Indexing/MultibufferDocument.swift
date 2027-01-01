//
//  MultibufferDocument.swift
//  burin
//
//  Multibuffer data model: holds editable excerpts from multiple files.
//  Changes save back to the original source files on disk.
//

import BurinCore
import Foundation
import SwiftUI

// MARK: - MultibufferExcerpt

/// A single editable excerpt from a source file, shown within a multibuffer.
struct MultibufferExcerpt: Identifiable {
    let id = UUID()
    let sourceFilePath: String
    /// 1-based line range in the original file
    var sourceLineRange: ClosedRange<Int>
    /// The editable text content of this excerpt
    var content: String
    /// Original content at creation time, used to detect changes
    var originalContent: String
    /// Number of context lines above/below the match
    let contextLines: Int

    var isDirty: Bool { content != originalContent }

    /// Relative file path for display
    var relativePath: String {
        URL(fileURLWithPath: sourceFilePath).lastPathComponent
    }
}

struct MultibufferSaveResult {
    let savedPaths: [String]
    let errors: [String]
}

private struct MultibufferFileSave {
    let path: String
    let before: String
    let after: String
    let edits: [MultibufferExcerpt]
}

// MARK: - MultibufferDocument

/// A virtual document composed of excerpts from multiple files.
/// Supports editing and saving changes back to source files.
@MainActor
class MultibufferDocument: ObservableObject, Identifiable {
    let id = UUID()
    @Published var title: String
    @Published var excerpts: [MultibufferExcerpt]
    @Published var isSaving = false

    /// Grouped excerpts by file path, preserving order of first appearance
    var fileGroups: [(filePath: String, excerpts: [MultibufferExcerpt])] {
        var seen: [String: Int] = [:]
        var groups: [(filePath: String, excerpts: [MultibufferExcerpt])] = []
        for excerpt in excerpts {
            if let idx = seen[excerpt.sourceFilePath] {
                groups[idx].excerpts.append(excerpt)
            } else {
                seen[excerpt.sourceFilePath] = groups.count
                groups.append((filePath: excerpt.sourceFilePath, excerpts: [excerpt]))
            }
        }
        return groups
    }

    var hasDirtyExcerpts: Bool {
        excerpts.contains { $0.isDirty }
    }

    var dirtyFileCount: Int {
        Set(excerpts.filter { $0.isDirty }.map { $0.sourceFilePath }).count
    }

    init(title: String, excerpts: [MultibufferExcerpt]) {
        self.title = title
        self.excerpts = excerpts
    }

    /// Update excerpt content by ID
    func updateExcerpt(id: UUID, newContent: String) {
        guard let idx = excerpts.firstIndex(where: { $0.id == id }) else { return }
        excerpts[idx].content = newContent
    }

    /// Save all dirty excerpts back to their source files.
    /// Processes files in order, applying changes from bottom to top within each file
    /// to preserve line numbers for earlier excerpts.
    func saveAll() async -> MultibufferSaveResult {
        isSaving = true
        defer { isSaving = false }

        var errors: [String] = []
        var savedPaths: [String] = []

        // Group dirty excerpts by file
        var dirtyByFile: [String: [MultibufferExcerpt]] = [:]
        for excerpt in excerpts where excerpt.isDirty {
            dirtyByFile[excerpt.sourceFilePath, default: []].append(excerpt)
        }

        var plans: [MultibufferFileSave] = []
        for (filePath, fileExcerpts) in dirtyByFile.sorted(by: { $0.key < $1.key }) {
            do {
                let fileContent = try String(contentsOfFile: filePath, encoding: .utf8)
                var lines = fileContent.components(separatedBy: "\n")

                // Sort excerpts by line range descending so we patch from bottom up
                let sorted = fileExcerpts.sorted { $0.sourceLineRange.lowerBound > $1.sourceLineRange.lowerBound }
                var previousStart = lines.count
                var conflict: String?
                for excerpt in sorted {
                    let startIdx = excerpt.sourceLineRange.lowerBound - 1
                    let endIdx = excerpt.sourceLineRange.upperBound - 1
                    guard startIdx >= 0, endIdx < lines.count else {
                        conflict = "The edited lines no longer exist."
                        break
                    }
                    guard endIdx < previousStart else {
                        conflict = "The edited excerpts overlap."
                        break
                    }
                    guard lines[startIdx...endIdx].joined(separator: "\n") == excerpt.originalContent else {
                        conflict = "The edited lines changed on disk."
                        break
                    }
                    previousStart = startIdx

                    let newLines = excerpt.content.components(separatedBy: "\n")
                    lines.replaceSubrange(startIdx...endIdx, with: newLines)
                }
                if let conflict {
                    errors.append("\(URL(fileURLWithPath: filePath).lastPathComponent): \(conflict)")
                } else {
                    plans.append(MultibufferFileSave(
                        path: filePath, before: fileContent, after: lines.joined(separator: "\n"), edits: sorted
                    ))
                }
            } catch {
                errors.append("\(URL(fileURLWithPath: filePath).lastPathComponent): \(error.localizedDescription)")
            }
        }
        guard errors.isEmpty else { return MultibufferSaveResult(savedPaths: [], errors: errors) }
        for plan in plans {
            do {
                guard try String(contentsOfFile: plan.path, encoding: .utf8) == plan.before else {
                    errors.append("\(URL(fileURLWithPath: plan.path).lastPathComponent): The file changed while saving.")
                    continue
                }
                try ProjectFile.write(plan.after, to: plan.path, by: .person())
                savedPaths.append(plan.path)
                refreshExcerpts(path: plan.path, content: plan.after, saved: plan.edits)
            } catch {
                errors.append("\(URL(fileURLWithPath: plan.path).lastPathComponent): \(error.localizedDescription)")
            }
        }
        return MultibufferSaveResult(savedPaths: savedPaths, errors: errors)
    }

    private func refreshExcerpts(path: String, content: String, saved: [MultibufferExcerpt]) {
        let lines = content.components(separatedBy: "\n")
        let ordered = saved.sorted { $0.sourceLineRange.lowerBound < $1.sourceLineRange.lowerBound }
        func shiftedBoundary(_ position: Int, end: Bool) -> Int {
            var delta = 0
            for edit in ordered {
                let start = edit.sourceLineRange.lowerBound - 1
                let finish = edit.sourceLineRange.upperBound
                let count = edit.content.components(separatedBy: "\n").count
                if position <= start { break }
                if position < finish { return start + delta + (end ? count : 0) }
                delta += count - (finish - start)
            }
            return position + delta
        }
        for index in excerpts.indices where excerpts[index].sourceFilePath == path {
            let old = excerpts[index].sourceLineRange
            let start = shiftedBoundary(old.lowerBound - 1, end: false)
            let end = shiftedBoundary(old.upperBound, end: true)
            guard start >= 0, start < end, end <= lines.count else { continue }
            excerpts[index].sourceLineRange = (start + 1)...end
            let text = lines[start..<end].joined(separator: "\n")
            excerpts[index].content = text
            excerpts[index].originalContent = text
        }
    }
}
