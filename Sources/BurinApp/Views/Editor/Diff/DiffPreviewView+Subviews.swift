//
//  DiffPreviewView+Subviews.swift
//  burin
//

import Foundation
import BurinCore
import BurinServices
import SwiftUI

// MARK: - PendingEditsManager

@MainActor
class PendingEditsManager: ObservableObject {
    static let shared = PendingEditsManager()

    @Published var pendingEdits: [PendingEdit] = []
    @Published var reviewChangeset: HarnReviewChangeset?

    /// User preference for diff review style (inline vs modal)
    @Published var diffReviewStyle: DiffReviewStyle {
        didSet {
            UserDefaults.standard.set(diffReviewStyle.rawValue, forKey: "burin_diffReviewStyle")
        }
    }

    var hasPendingEdits: Bool {
        pendingEdits.contains { $0.status == .pending }
    }

    var pendingCount: Int {
        pendingEdits.filter { $0.status == .pending }.count
    }

    private init() {
        self.diffReviewStyle = DiffReviewStyle.persisted(
            UserDefaults.standard.string(forKey: "burin_diffReviewStyle")
        )
    }

    func addPendingEdit(
        filePath: String,
        oldContent: String,
        newContent: String,
        toolName: String,
        writer: ProjectFile.Writer,
        existedBefore: Bool = true
    ) {
        var edit = PendingEdit(
            filePath: filePath,
            oldContent: oldContent,
            newContent: newContent,
            toolName: toolName,
            writer: writer,
            existedBefore: existedBefore
        )
        edit.initializeHunkStatuses()
        pendingEdits.append(edit)
    }

    /// Record an agent edit that stays applied without a decision, so the
    /// review surface lists it as accepted instead of holding it pending. Disk
    /// already holds `newContent`; nothing is written and no review decision is
    /// logged, because nobody made one.
    func recordKeptEdit(
        filePath: String,
        oldContent: String,
        newContent: String,
        toolName: String,
        writer: ProjectFile.Writer,
        existedBefore: Bool = true
    ) {
        var edit = PendingEdit(
            filePath: filePath,
            oldContent: oldContent,
            newContent: newContent,
            toolName: toolName,
            writer: writer,
            existedBefore: existedBefore
        )
        edit.initializeHunkStatuses()
        for index in edit.hunkStatuses.indices {
            edit.hunkStatuses[index].status = .accepted
        }
        edit.status = .accepted
        edit.keptWithoutReview = true
        pendingEdits.append(edit)
    }

    /// Record the reviewer's hand-edited replacement for a pending edit's
    /// proposed content. Accepting afterwards applies this version verbatim.
    func setEditedContent(editId: UUID, content: String) {
        guard let index = pendingEdits.firstIndex(where: { $0.id == editId }) else { return }
        pendingEdits[index].editedContent = (content == pendingEdits[index].newContent) ? nil : content
    }

    func acceptEdit(id: UUID) {
        guard let index = pendingEdits.firstIndex(where: { $0.id == id }) else { return }
        for h in pendingEdits[index].hunkStatuses.indices {
            pendingEdits[index].hunkStatuses[h].status = .accepted
        }
        resolveEdit(editIdx: index)
    }

    func rejectEdit(id: UUID) {
        guard let index = pendingEdits.firstIndex(where: { $0.id == id }) else { return }
        for h in pendingEdits[index].hunkStatuses.indices {
            pendingEdits[index].hunkStatuses[h].status = .rejected
        }
        resolveEdit(editIdx: index)
    }

    /// Accept a single hunk within a pending edit.
    /// When all hunks are resolved, the overall edit is resolved by applying
    /// only the accepted hunks.
    func acceptHunk(editId: UUID, hunkIndex: Int) {
        guard let editIdx = pendingEdits.firstIndex(where: { $0.id == editId }),
              hunkIndex < pendingEdits[editIdx].hunkStatuses.count else { return }
        pendingEdits[editIdx].hunkStatuses[hunkIndex].status = .accepted
        resolveIfAllHunksDecided(editIdx: editIdx)
    }

    /// Reject a single hunk within a pending edit.
    func rejectHunk(editId: UUID, hunkIndex: Int) {
        guard let editIdx = pendingEdits.firstIndex(where: { $0.id == editId }),
              hunkIndex < pendingEdits[editIdx].hunkStatuses.count else { return }
        pendingEdits[editIdx].hunkStatuses[hunkIndex].status = .rejected
        resolveIfAllHunksDecided(editIdx: editIdx)
    }

    /// Resolve an edit once every hunk has a decision (or it has no hunks).
    private func resolveIfAllHunksDecided(editIdx: Int) {
        guard !pendingEdits[editIdx].hunkStatuses.contains(where: { $0.status == .pending }) else { return }
        resolveEdit(editIdx: editIdx)
    }

    /// Single resolution path for every accept/reject trigger. Computes the
    /// content the file should end up with, enforces that on disk (reverting or
    /// removing as needed), updates the edit's status, and records the decision.
    private func resolveEdit(editIdx: Int) {
        let edit = pendingEdits[editIdx]
        let total = edit.hunkStatuses.count
        let accepted = edit.acceptedHunkCount

        let result: String
        let decision: ReviewDecisionLog.Decision
        if total > 0 && accepted == 0 {
            // A full reject wins even if the reviewer had hand-edited the draft.
            result = edit.oldContent
            decision = .rejected
        } else if edit.isEdited {
            result = edit.contentToAccept
            decision = .edited
        } else if accepted == total {
            result = edit.newContent
            decision = .accepted
        } else {
            result = applyAcceptedHunks(edit: edit)
            decision = .partial
        }

        // An empty target means "no file" when the edit created the file or is
        // a deletion; an empty `write_file` to a pre-existing file is a genuine
        // truncation and keeps the (empty) file.
        let removeWhenEmpty = !edit.existedBefore || edit.toolName == "delete_file"
        let applied = enforceDiskState(
            filePath: edit.filePath,
            desired: result,
            removeWhenEmpty: removeWhenEmpty,
            writer: edit.writer
        )
        pendingEdits[editIdx].status = (decision == .rejected || !applied) ? .rejected : .accepted

        guard applied else {
            for hunkIndex in pendingEdits[editIdx].hunkStatuses.indices {
                pendingEdits[editIdx].hunkStatuses[hunkIndex].status = .rejected
            }
            emitDecision(for: pendingEdits[editIdx], decision: .rejected)
            return
        }
        NotificationCenter.default.post(
            name: .agentFilesChanged,
            object: nil,
            userInfo: ["files": [edit.filePath]]
        )
        emitDecision(for: edit, decision: decision)
    }

    /// Make the file at `filePath` hold exactly `desired`. When `desired` is
    /// empty and `removeWhenEmpty` is set (a rejected new file, or an accepted
    /// deletion), the file is removed rather than left as empty content. Writes
    /// are skipped when the file already matches `desired`, avoiding needless
    /// mtime churn / watcher noise when an accepted edit already matches the
    /// applied bytes.
    @discardableResult
    private func enforceDiskState(
        filePath: String, desired: String, removeWhenEmpty: Bool, writer: ProjectFile.Writer
    ) -> Bool {
        let isRemoval = desired.isEmpty && removeWhenEmpty
        do {
            if case .assistant(let roots) = writer {
                let place = try ToolPath(filePath, roots: roots)
                if isRemoval {
                    if try place.exists { try place.remove() }
                } else if try place.read() != Data(desired.utf8) {
                    try place.write(Data(desired.utf8))
                }
            } else if isRemoval {
                guard FileManager.default.fileExists(atPath: filePath) else { return true }
                try FileManager.default.removeItem(atPath: filePath)
            } else if (try? String(contentsOfFile: filePath, encoding: .utf8)) != desired {
                try ProjectFile.write(desired, to: filePath, by: writer)
            }
            return true
        } catch {
            return false
        }
    }

    private func emitDecision(for edit: PendingEdit, decision: ReviewDecisionLog.Decision) {
        let filePath = edit.filePath
        let toolName = edit.toolName
        let tally = ReviewDecisionLog.HunkTally(
            accepted: edit.acceptedHunkCount,
            rejected: edit.rejectedHunkCount,
            total: edit.hunkStatuses.count
        )
        Task {
            await ReviewDecisionLog.shared.record(
                filePath: filePath,
                toolName: toolName,
                decision: decision,
                tally: tally
            )
        }
    }

    /// Apply only the accepted hunks from a pending edit, keeping rejected hunks' old lines.
    private func applyAcceptedHunks(edit: PendingEdit) -> String {
        let hunks = edit.hunks
        let acceptedIndices = Set(edit.hunkStatuses.filter { $0.status == .accepted }.map { $0.id })

        if acceptedIndices.count == hunks.count { return edit.newContent }
        if acceptedIndices.isEmpty { return edit.oldContent }

        let oldLines = edit.oldContent.isEmpty ? [] : edit.oldContent.components(separatedBy: "\n")
        let newLines = edit.newContent.isEmpty ? [] : edit.newContent.components(separatedBy: "\n")

        var result: [String] = []
        var oldIdx = 0

        for (hunkIdx, hunk) in hunks.enumerated() {
            let hunkOldStart = (hunk.lines.first(where: { $0.oldLineNumber != nil })?.oldLineNumber ?? 1) - 1
            while oldIdx < hunkOldStart && oldIdx < oldLines.count {
                result.append(oldLines[oldIdx])
                oldIdx += 1
            }

            if acceptedIndices.contains(hunkIdx) {
                oldIdx = applyAcceptedHunkLines(hunk.lines, oldIdx: oldIdx, oldLines: oldLines, newLines: newLines, result: &result)
            } else {
                oldIdx = applyRejectedHunkLines(hunk.lines, oldIdx: oldIdx, oldLines: oldLines, result: &result)
            }
        }

        while oldIdx < oldLines.count {
            result.append(oldLines[oldIdx])
            oldIdx += 1
        }

        return result.joined(separator: "\n")
    }

    private func applyAcceptedHunkLines(
        _ lines: [DiffLine], oldIdx: Int,
        oldLines: [String], newLines: [String], result: inout [String]
    ) -> Int {
        var idx = oldIdx
        for line in lines {
            switch line.type {
            case .addition:
                if let newNum = line.newLineNumber, newNum - 1 < newLines.count {
                    result.append(newLines[newNum - 1])
                }
            case .deletion:
                idx += 1
            case .context:
                if let oldNum = line.oldLineNumber, oldNum - 1 < oldLines.count {
                    result.append(oldLines[oldNum - 1])
                }
                idx += 1
            }
        }
        return idx
    }

    private func applyRejectedHunkLines(
        _ lines: [DiffLine], oldIdx: Int,
        oldLines: [String], result: inout [String]
    ) -> Int {
        var idx = oldIdx
        for line in lines {
            switch line.type {
            case .deletion:
                if let oldNum = line.oldLineNumber, oldNum - 1 < oldLines.count {
                    result.append(oldLines[oldNum - 1])
                }
                idx += 1
            case .addition:
                break
            case .context:
                if let oldNum = line.oldLineNumber, oldNum - 1 < oldLines.count {
                    result.append(oldLines[oldNum - 1])
                }
                idx += 1
            }
        }
        return idx
    }

    /// Pending edits for a specific file
    func pendingEditsForFile(_ filePath: String) -> [PendingEdit] {
        pendingEdits.filter { $0.filePath == filePath && $0.status == .pending }
    }

    func acceptAll() {
        for edit in pendingEdits where edit.status == .pending {
            acceptEdit(id: edit.id)
        }
    }

    func rejectAll() {
        for edit in pendingEdits where edit.status == .pending {
            rejectEdit(id: edit.id)
        }
    }

    func clearResolved() {
        pendingEdits.removeAll { $0.status != .pending }
    }

    func beginReviewTurn() {
        reviewChangeset = nil
    }

}
