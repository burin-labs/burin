//
//  Strings+FlowSlice.swift
//  burin
//
//  Localized strings for the Harn Flow slice review surface (Phase 0).
//

import Foundation

extension L10n {
    enum FlowSliceReview {
        static let tabTitle = String(localized: "Slices")
        static let panelTitle = String(localized: "Slice review")
        static let panelSubtitle = String(localized: "Phase 0 — review Ship Captain proposals")

        static let emptyTitle = String(localized: "No slices to review")
        static let emptyMessage = String(localized: "When the Ship Captain proposes a candidate slice, it will appear here for ≤1-minute review.")

        static let listHeader = String(localized: "Pending review")
        static let captainLabel = String(localized: "Captain")
        static let intentLabel = String(localized: "Intent")
        static let createdLabel = String(localized: "Opened")
        static let updatedLabel = String(localized: "Updated")
        static let summaryStatLabel = String(localized: "Atoms / Conflicts / Invariants / Tests")

        static let conflictsSection = String(localized: "Conflicts")
        static let timelineSection = String(localized: "Timeline")
        static let invariantsSection = String(localized: "Invariants")
        static let testsSection = String(localized: "Required tests")
        static let approvalsSection = String(localized: "Approval chain")
        static let receiptsSection = String(localized: "Receipts")

        static let acceptButton = String(localized: "Accept")
        static let acceptingButton = String(localized: "Accepting…")
        static let requestChangesButton = String(localized: "Request changes")
        static let deferButton = String(localized: "Defer")
        static let dismissButton = String(localized: "Dismiss")
        static let requestChangesPlaceholder = String(localized: "What needs to change before this can ship?")

        static let blockedHint = String(localized: "Blocking invariants must be resolved before this slice can be accepted.")
        static let approvalGated = String(localized: "Captain has flagged this slice for human approval.")
        static let conflictsBlockAcceptHint = String(localized: "Resolve typed Flow conflicts before accepting this slice.")

        static let conflictTitle = String(localized: "Typed atom conflict")
        static let conflictAtomA = String(localized: "Atom A")
        static let conflictAtomB = String(localized: "Atom B")
        static let conflictSuggestions = String(localized: "Suggested resolutions")
        static let conflictNoDiff = String(localized: "No inline diff summary")

        static let conflictNonOverlapping = String(localized: "Non-overlapping")
        static let conflictTextRange = String(localized: "Text range")
        static let conflictSemanticIntent = String(localized: "Semantic intent")
        static let conflictSameSymbol = String(localized: "Same symbol")
        static let conflictDependency = String(localized: "Dependency")
        static let conflictInvariant = String(localized: "Invariant")

        static let conflictAcceptA = String(localized: "Accept A")
        static let conflictAcceptB = String(localized: "Accept B")
        static let conflictAcceptBoth = String(localized: "Accept both")
        static let conflictManualMerge = String(localized: "Manual merge")
        static let conflictDeferToHuman = String(localized: "Defer to human")

        static let conflictAcceptAHelp = String(localized: "Press 1 to keep atom A.")
        static let conflictAcceptBHelp = String(localized: "Press 2 to keep atom B.")
        static let conflictAcceptBothHelp = String(localized: "Press 3 to keep both commuting atoms.")
        static let conflictManualMergeHelp = String(localized: "Press M to request a manual merge.")
        static let conflictDeferToHumanHelp = String(localized: "Press D to defer this conflict to a human.")

        static let evidenceAtom = String(localized: "atom")
        static let evidenceCitation = String(localized: "citation")
        static let evidenceText = String(localized: "note")
        static let viewTranscript = String(localized: "Open transcript")
        static let viewToolCall = String(localized: "Open tool call")
        static let openCitation = String(localized: "Open link")
        static let copyAtomId = String(localized: "Copy atom id")

        static let errorRequestChangesEmpty = String(localized: "Add a comment before requesting changes.")
        static let errorNoSliceSelected = String(localized: "Select a slice before submitting a decision.")

        static let verdictAllow = String(localized: "Allow")
        static let verdictWarn = String(localized: "Warn")
        static let verdictBlock = String(localized: "Block")
        static let verdictRequireApproval = String(localized: "Approval")

        static let testStatusPending = String(localized: "Pending")
        static let testStatusRunning = String(localized: "Running")
        static let testStatusPassed = String(localized: "Passed")
        static let testStatusFailed = String(localized: "Failed")
        static let testStatusSkipped = String(localized: "Skipped")
        static let testStatusError = String(localized: "Error")

        static let stateProposed = String(localized: "Proposed")
        static let stateUnderReview = String(localized: "Under review")
        static let stateApproved = String(localized: "Approved")
        static let stateChangesRequested = String(localized: "Changes requested")
        static let stateDeferred = String(localized: "Deferred")
        static let stateWithdrawn = String(localized: "Withdrawn")
        static let stateMerged = String(localized: "Merged")
        static let stateBlocked = String(localized: "Blocked")

        static func atomCountSummary(_ count: Int) -> String {
            String(localized: "Atoms: \(count)")
        }
        static func conflictCountSummary(_ count: Int) -> String {
            String(localized: "Conflicts: \(count)")
        }
        static func invariantCountSummary(_ count: Int) -> String {
            String(localized: "Invariants: \(count)")
        }
        static func testCountSummary(_ count: Int) -> String {
            String(localized: "Tests: \(count)")
        }

        static func atomDisplay(_ persona: String, _ principal: String) -> String {
            String(localized: "\(persona), \(principal)")
        }
    }
}
