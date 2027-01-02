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
    /// Files of the last answer that the review can't take back.
    @Published var otherPaths: [String] = []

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
        add(PendingEdit(
            filePath: filePath, oldContent: oldContent, newContent: newContent,
            toolName: toolName, writer: writer, existedBefore: existedBefore
        ))
    }

    /// An edit that is `kept` stays applied without a decision, so the review
    /// lists it as accepted. Disk already holds it; nothing is written and no
    /// decision is logged, because nobody made one.
    ///
    /// Otherwise it joins an undecided edit of the same file that it continues.
    func add(_ edit: PendingEdit, kept: Bool = false) {
        var edit = edit
        if !kept, let index = pendingEdits.firstIndex(where: {
            $0.filePath == edit.filePath && $0.writer == edit.writer && $0.status == .pending
                && !$0.isEdited && $0.change.leadsTo(edit.change)
        }) {
            let change = pendingEdits.remove(at: index).change.followed(by: edit.change)
            guard !change.changesNothing else { return }
            edit = PendingEdit(filePath: edit.filePath, change: change, writer: edit.writer)
        }
        edit.initializeHunkStatuses()
        if kept {
            edit.status = .accepted
            edit.setHunks(.accepted)
            edit.keptWithoutReview = true
        }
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
        resolveEdit(editIdx: index, all: .accepted)
    }

    func rejectEdit(id: UUID) {
        guard let index = pendingEdits.firstIndex(where: { $0.id == id }) else { return }
        resolveEdit(editIdx: index, all: .rejected)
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
    /// content the file should end up with, puts it on disk, updates the edit's
    /// status, and records the decision. An edit whose file can't be changed
    /// stays as it was, with the reason.
    private func resolveEdit(editIdx: Int, all answer: PendingEditStatus? = nil) {
        var edit = pendingEdits[editIdx]
        if let answer { edit.setHunks(answer) }
        let total = edit.hunkStatuses.count
        let accepted = edit.acceptedHunkCount

        var result: String?
        let decision: ReviewDecisionLog.Decision
        if answer == .rejected || (total > 0 && accepted == 0) {
            // A full reject wins even if the reviewer had hand-edited the draft.
            result = edit.change.before
            decision = .rejected
        } else if edit.isEdited {
            let isGone = edit.contentToAccept.isEmpty && (edit.change.before == nil || edit.change.after == nil)
            result = isGone ? nil : edit.contentToAccept
            decision = .edited
        } else if accepted == total {
            decision = .accepted
        } else {
            result = applyAcceptedHunks(edit: edit)
            decision = .partial
        }

        do {
            if decision == .rejected, !edit.change.hadText {
                throw ReviewedFile.Refusal.notText(ReviewedFile.shown(edit.filePath, by: edit.writer))
            }
            // Accepting leaves the file as it is, whoever wrote to it since.
            if decision != .accepted {
                try ReviewedFile.replace(
                    edit.change.after, with: result, at: edit.filePath, hasOtherChanges: edit.change.hasOtherChanges,
                    permissions: decision == .rejected ? edit.change.permissions : nil, by: edit.writer
                )
            }
        } catch {
            pendingEdits[editIdx].setHunks(edit.status)
            pendingEdits[editIdx].refusal = error.localizedDescription
            BurinAccessibilityAnnouncementCenter.announce(error.localizedDescription)
            return
        }
        edit.status = decision == .rejected ? .rejected : .accepted
        edit.refusal = nil
        pendingEdits[editIdx] = edit
        NotificationCenter.default.post(
            name: .agentFilesChanged,
            object: nil,
            userInfo: ["files": [edit.filePath]]
        )
        emitDecision(for: edit, decision: decision)
    }

    private func emitDecision(for edit: PendingEdit, decision: ReviewDecisionLog.Decision) {
        let filePath = edit.filePath
        let toolName = edit.change.toolName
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
        // Newest first, so that each leaves what the one before it left.
        for edit in pendingEdits.reversed() where edit.status == .pending {
            rejectEdit(id: edit.id)
        }
    }

    /// An edit that was refused goes too: its reason was on screen.
    func clearResolved() {
        pendingEdits.removeAll { $0.status != .pending || $0.refusal != nil }
    }

    func beginReviewTurn() {
        reviewChangeset = nil
    }

}
