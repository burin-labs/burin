//
//  DiffPreviewView.swift
//  burin
//
//  Core model for pending agent edits and their hunk-level diffs.
//  Contains DiffEngine (standard-library diff), the PendingEdit model, and the
//  DiffReviewStyle preference. PendingEditsManager (the single review model)
//  lives in DiffPreviewView+Subviews.swift.
//

import BurinCore
import Foundation
import SwiftUI

// MARK: - DiffHunk

/// Represents a single chunk of a unified diff.
enum DiffLineType: Equatable {
    case context
    case addition
    case deletion
}

struct DiffLine: Identifiable, Equatable {
    let id = UUID()
    let type: DiffLineType
    let text: String
    /// Line number in the old file (nil for additions)
    let oldLineNumber: Int?
    /// Line number in the new file (nil for deletions)
    let newLineNumber: Int?
}

struct DiffHunk: Identifiable, Equatable {
    let id = UUID()
    let lines: [DiffLine]
    /// Starting line in old file
    let oldStart: Int
    /// Starting line in new file
    let newStart: Int

    var hasChanges: Bool {
        lines.contains { $0.type != .context }
    }

    var additionCount: Int { lines.filter { $0.type == .addition }.count }
    var deletionCount: Int { lines.filter { $0.type == .deletion }.count }
}

// MARK: - DiffEngine

/// Projects Swift's collection difference into the edit script used by previews and gutters.
struct DiffEngine {
    /// Compute a unified diff between old and new text, returning an array of DiffHunks.
    /// Each hunk contains context lines (up to `contextLines` surrounding changes) plus the changes themselves.
    static func diff(oldText: String, newText: String, contextLines: Int = 3) -> [DiffHunk] {
        let oldLines = splitLines(oldText)
        let newLines = splitLines(newText)

        let editScript = Self.editScript(old: oldLines, new: newLines)
        let rawLines = buildDiffLines(editScript: editScript, old: oldLines, new: newLines)
        return groupIntoHunks(rawLines, contextLines: contextLines)
    }

    // MARK: - Line splitting

    private static func splitLines(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        // Split preserving the line content without trailing newlines
        var lines: [String] = []
        text.enumerateLines { line, _ in
            lines.append(line)
        }
        // If text ends with newline, the last "line" is empty but enumerateLines skips it;
        // we keep it consistent by not adding a phantom empty line.
        return lines
    }

    // MARK: - Shared edit script

    /// Edit operations produced by the diff algorithm.
    enum EditOp: Equatable {
        case equal(oldIndex: Int, newIndex: Int)
        case insert(newIndex: Int)
        case delete(oldIndex: Int)
    }

    /// Expand changed offsets into a forward script, with deletions before insertions.
    /// Swift owns matching and backtracking; this only restores unchanged elements
    /// and their coordinates for presentation. It works for both lines and word tokens.
    static func editScript(old: [String], new: [String]) -> [EditOp] {
        let difference = new.difference(from: old)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var oldIndex = 0
        var newIndex = 0
        var ops: [EditOp] = []
        while oldIndex < old.count || newIndex < new.count {
            if removed.contains(oldIndex) {
                ops.append(.delete(oldIndex: oldIndex))
                oldIndex += 1
            } else if inserted.contains(newIndex) {
                ops.append(.insert(newIndex: newIndex))
                newIndex += 1
            } else {
                ops.append(.equal(oldIndex: oldIndex, newIndex: newIndex))
                oldIndex += 1
                newIndex += 1
            }
        }
        return ops
    }

    // MARK: - Build DiffLines from EditScript

    private static func buildDiffLines(editScript: [EditOp], old: [String], new: [String]) -> [DiffLine] {
        var lines: [DiffLine] = []
        var oldLineNum = 1
        var newLineNum = 1

        for op in editScript {
            switch op {
            case .equal:
                let text = old[oldLineNum - 1]
                lines.append(DiffLine(type: .context, text: text, oldLineNumber: oldLineNum, newLineNumber: newLineNum))
                oldLineNum += 1
                newLineNum += 1
            case .delete(let oldIndex):
                lines.append(DiffLine(type: .deletion, text: old[oldIndex], oldLineNumber: oldLineNum, newLineNumber: nil))
                oldLineNum += 1
            case .insert(let newIndex):
                lines.append(DiffLine(type: .addition, text: new[newIndex], oldLineNumber: nil, newLineNumber: newLineNum))
                newLineNum += 1
            }
        }

        return lines
    }

    // MARK: - Group into Hunks

    private static func groupIntoHunks(_ allLines: [DiffLine], contextLines: Int) -> [DiffHunk] {
        if allLines.isEmpty { return [] }

        // Find indices of changed lines
        let changeIndices = allLines.indices.filter { allLines[$0].type != .context }
        if changeIndices.isEmpty { return [] } // No changes at all

        var hunks: [DiffHunk] = []

        // Group changes that are within contextLines*2 of each other
        var groups: [[Int]] = []
        var currentGroup: [Int] = []

        for idx in changeIndices {
            if let last = currentGroup.last, idx - last > contextLines * 2 {
                groups.append(currentGroup)
                currentGroup = [idx]
            } else {
                currentGroup.append(idx)
            }
        }
        if !currentGroup.isEmpty {
            groups.append(currentGroup)
        }

        for group in groups {
            guard let firstChange = group.first, let lastChange = group.last else { continue }

            let start = max(0, firstChange - contextLines)
            let end = min(allLines.count - 1, lastChange + contextLines)

            let hunkLines = Array(allLines[start...end])

            let oldStart = hunkLines.first(where: { $0.oldLineNumber != nil })?.oldLineNumber ?? 1
            let newStart = hunkLines.first(where: { $0.newLineNumber != nil })?.newLineNumber ?? 1

            hunks.append(DiffHunk(lines: hunkLines, oldStart: oldStart, newStart: newStart))
        }

        return hunks
    }
}

// MARK: - PendingEditStatus

enum PendingEditStatus: Equatable {
    case pending
    case accepted
    case rejected
}

// MARK: - PendingHunkStatus

/// Tracks acceptance state for individual hunks within a pending edit.
struct PendingHunkStatus: Identifiable, Equatable {
    let id: Int  // hunk index
    var status: PendingEditStatus = .pending
}

// MARK: - PendingEdit

struct PendingEdit: Identifiable, Equatable {
    let id = UUID()
    let filePath: String
    let oldContent: String
    let newContent: String
    let toolName: String
    /// Whose edit it is, and so how accepting or rejecting it may write.
    let writer: ProjectFile.Writer
    var status: PendingEditStatus = .pending
    /// Per-hunk acceptance status for inline diff review
    var hunkStatuses: [PendingHunkStatus] = []
    /// Whether the file existed on disk before this edit. When false and the
    /// edit is rejected, the file is removed rather than reverted to empty
    /// content.
    var existedBefore: Bool = true
    /// Reviewer's hand-edited replacement for `newContent`. When non-nil it is
    /// what gets written on accept, overriding per-hunk selection. `nil` means
    /// the proposed content is unchanged.
    var editedContent: String?
    /// Kept by the default review style with no decision from anyone. The
    /// editor bar offers Undo for these instead of Accept and Reject.
    var keptWithoutReview = false

    init(
        filePath: String,
        oldContent: String,
        newContent: String,
        toolName: String,
        writer: ProjectFile.Writer,
        existedBefore: Bool = true
    ) {
        self.filePath = filePath
        self.oldContent = oldContent
        self.newContent = newContent
        self.toolName = toolName
        self.writer = writer
        self.existedBefore = existedBefore
    }

    var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }

    /// Content to apply when the whole edit is accepted: the reviewer's
    /// hand-edited version when present, otherwise the agent's proposal.
    var contentToAccept: String {
        editedContent ?? newContent
    }

    /// Whether the reviewer has hand-edited the proposed content.
    var isEdited: Bool {
        editedContent != nil && editedContent != newContent
    }

    /// Lazily computed hunks from old/new content
    var hunks: [DiffHunk] {
        DiffEngine.diff(oldText: oldContent, newText: newContent, contextLines: 3)
    }

    /// Number of pending hunks
    var pendingHunkCount: Int {
        hunkStatuses.filter { $0.status == .pending }.count
    }

    /// Number of accepted hunks.
    var acceptedHunkCount: Int {
        hunkStatuses.filter { $0.status == .accepted }.count
    }

    /// Number of rejected hunks.
    var rejectedHunkCount: Int {
        hunkStatuses.filter { $0.status == .rejected }.count
    }

    /// Total additions across all hunks
    var totalAdditions: Int {
        hunks.flatMap(\.lines).filter { $0.type == .addition }.count
    }

    /// Total deletions across all hunks
    var totalDeletions: Int {
        hunks.flatMap(\.lines).filter { $0.type == .deletion }.count
    }

    /// Initialize hunk statuses from computed hunks
    mutating func initializeHunkStatuses() {
        let hunkCount = hunks.count
        hunkStatuses = (0..<hunkCount).map { PendingHunkStatus(id: $0) }
    }

    static func == (lhs: PendingEdit, rhs: PendingEdit) -> Bool {
        lhs.id == rhs.id
            && lhs.filePath == rhs.filePath
            && lhs.oldContent == rhs.oldContent
            && lhs.newContent == rhs.newContent
            && lhs.toolName == rhs.toolName
            && lhs.status == rhs.status
            && lhs.hunkStatuses == rhs.hunkStatuses
            && lhs.existedBefore == rhs.existedBefore
            && lhs.editedContent == rhs.editedContent
            && lhs.keptWithoutReview == rhs.keptWithoutReview
    }
}

// MARK: - DiffReviewStyle

/// How agent edits, which are already on disk when a turn ends, are surfaced.
enum DiffReviewStyle: String, CaseIterable {
    /// Edits are kept as applied. The transcript change summary, the review
    /// surface, `/undo`, and rewind still show and revert them.
    case automatic
    /// Edits wait in the in-editor banner for accept or reject.
    case inline
    /// Edits wait in the review sheet, opened after each turn.
    case modal

    /// A fresh install keeps edits. Someone who picked a review style keeps it,
    /// because the stored raw value still decodes.
    static let defaultStyle: DiffReviewStyle = .automatic

    static func persisted(_ rawValue: String?) -> DiffReviewStyle {
        rawValue.flatMap(DiffReviewStyle.init(rawValue:)) ?? defaultStyle
    }

    /// Whether this turn's edits wait for an accept or reject decision.
    var holdsEditsForReview: Bool { self != .automatic }

    var label: String {
        switch self {
        case .automatic: return String(localized: "Keep automatically")
        case .inline: return String(localized: "Inline")
        case .modal: return String(localized: "Modal")
        }
    }
}
