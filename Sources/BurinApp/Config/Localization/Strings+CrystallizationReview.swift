//
//  Strings+CrystallizationReview.swift
//  burin
//
//  Strings for the workflow-crystallization review surface (issue #377).
//

import Foundation

extension L10n {
    enum CrystallizationReview {
        static let sidebarTab = String(localized: "Workflows")
        static let header = String(localized: "Learned from your sessions")
        static let inboxEmptyTitle = String(localized: "No crystallization bundles")
        static let inboxEmptyMessage = String(localized: "Drop bundles produced by `harn crystallize ... --bundle <DIR>` into .burin/crystallization/, or import a bundle directory below.")
        static let importButton = String(localized: "Import bundle…")
        static let refreshButton = String(localized: "Refresh")
        static let importErrorTitle = String(localized: "Could not import bundle")

        // Detail
        static let detailEmpty = String(localized: "Select a candidate to review.")
        static let openWorkflow = String(localized: "Open workflow.harn")
        static let openSourceTrace = String(localized: "Open trace fixture")
        static let openSourceUrl = String(localized: "Open source URL")
        static let copyReceiptId = String(localized: "Copy receipt id")
        static let evalPackLabel = String(localized: "Eval pack")
        static let evalPackOpen = String(localized: "Open eval pack")
        static let promotionSection = String(localized: "Promotion / rollback")
        static let stepsSection = String(localized: "Steps")
        static let deterministicHeader = String(localized: "Deterministic steps")
        static let fuzzyHeader = String(localized: "Fuzzy / LLM-required steps")
        static let sideEffectsSection = String(localized: "Side effects")
        static let capabilitiesSection = String(localized: "Capabilities")
        static let secretsSection = String(localized: "Required secrets")
        static let sourcesSection = String(localized: "Source traces")
        static let savingsSection = String(localized: "Estimated savings")
        static let shadowSection = String(localized: "Shadow run")
        static let warningsSection = String(localized: "Warnings")
        static let rejectionsSection = String(localized: "Rejection reasons")
        static let redactionSection = String(localized: "Redaction")
        static let redactionApplied = String(localized: "Applied")
        static let redactionNotApplied = String(localized: "Not applied")

        // Field labels
        static let candidateIdLabel = String(localized: "Candidate id")
        static let externalKeyLabel = String(localized: "External key")
        static let teamLabel = String(localized: "Team")
        static let repoLabel = String(localized: "Repo")
        static let riskLabel = String(localized: "Risk")
        static let confidenceLabel = String(localized: "Confidence")
        static let workflowNameLabel = String(localized: "Workflow")
        static let packageLabel = String(localized: "Package")
        static let kindLabel = String(localized: "Kind")
        static let generatorLabel = String(localized: "Generator")
        static let generatedAtLabel = String(localized: "Generated")

        // Promotion
        static let ownerLabel = String(localized: "Owner")
        static let approverLabel = String(localized: "Approver")
        static let authorLabel = String(localized: "Author")
        static let rolloutPolicyLabel = String(localized: "Rollout policy")
        static let rollbackTargetLabel = String(localized: "Rollback target")
        static let workflowVersionLabel = String(localized: "Version")

        // Savings
        static let modelCallsAvoidedLabel = String(localized: "Model calls avoided")
        static let costSavingsLabel = String(localized: "Cost saved (USD)")
        static let latencySavingsLabel = String(localized: "Wall ms saved")
        static let remainingModelCallsLabel = String(localized: "Remaining model calls")

        // Shadow
        static let shadowPass = String(localized: "Shadow run passed")
        static let shadowFail = String(localized: "Shadow run failed")
        static let shadowComparedFormat = String(localized: "%d source trace(s) compared")

        static func confidencePercent(_ value: Double) -> String {
            String(format: "%.0f%%", value * 100)
        }

        // Filters
        static let kindCandidate = String(localized: "Candidate")
        static let kindPlanOnly = String(localized: "Plan-only")
        static let kindRejected = String(localized: "Rejected")

        // Source modes
        static let sourceLocal = String(localized: "Local bundle")

        // Inbox controls
        static let importBundleAction = String(localized: "Import workflow bundle…")
        static let importContextPackAction = String(localized: "Import context pack…")
        static let showHiddenToggle = String(localized: "Show hidden")
        static let showHiddenHelp = String(localized: "Include accepted, rejected, and snoozed candidates in the list.")
        static let kindContextPack = String(localized: "Context pack")

        // Decision actions
        static let decisionsSection = String(localized: "Decision")
        static let acceptButton = String(localized: "Accept & save to repo")
        static let acceptContextPackButton = String(localized: "Accept & save to .burin/context-packs")
        static let rejectButton = String(localized: "Reject")
        static let snoozeMenuTitle = String(localized: "Snooze…")
        static let snoozeOneDay = String(localized: "1 day")
        static let snoozeOneWeek = String(localized: "1 week")
        static let snoozeOneMonth = String(localized: "30 days")
        static let runShadowButton = String(localized: "Run shadow now")
        static let shadowRunning = String(localized: "Running shadow…")
        static let shadowReplayHeader = String(localized: "Replay")
        static let shadowExitCodeFormat = String(localized: "exit code %d")
        static let decisionAcceptedBadge = String(localized: "accepted")
        static let decisionRejectedBadge = String(localized: "rejected")
        static let clearDecisionButton = String(localized: "Clear decision")
        static let acceptedDestinationLabel = String(localized: "Saved to")
        static let rejectedReasonLabel = String(localized: "Reason")

        // Composition origin (Code Mode crystallization candidates)
        static let compositionBadge = String(localized: "composition")
        static let compositionBadgeHelp = String(localized: "This candidate was mined from repeated Code Mode composition runs.")
        static let compositionOriginSection = String(localized: "Source composition")
        static let compositionRunsLabel = String(localized: "Composition runs")
        static let compositionLanguagesLabel = String(localized: "Snippet language")
        static let compositionSnippetHashLabel = String(localized: "Snippet hash")
        static let compositionBindingHashLabel = String(localized: "Binding manifest hash")
        static let compositionCeilingLabel = String(localized: "Side-effect ceiling")
        static let compositionSchemaVersionLabel = String(localized: "Composition schema")
        static let compositionChildToolsLabel = String(localized: "Child tools")
        static let compositionAllOkLabel = String(localized: "All runs ok")
        static let compositionRunsHeader = String(localized: "Per-run audit")
        static let compositionChildOperationsHeader = String(localized: "Child tool operations")
        static let compositionRunStatusOk = String(localized: "ok")
        static let compositionRunStatusFailed = String(localized: "failed")

        // Context pack detail
        static let contextPackQueriesSection = String(localized: "Queries")
        static let contextPackDocsSection = String(localized: "Docs")
        static let contextPackToolsSection = String(localized: "Tools")
        static let contextPackTriggersSection = String(localized: "Triggers")
        static let contextPackOutputsSection = String(localized: "Output slots")
        static let contextPackEvidenceSection = String(localized: "Evidence")
        static let contextPackRiskSection = String(localized: "Risk / privacy notes")
        static let contextPackSavingsSection = String(localized: "Estimated savings")
        static let contextPackOccurrencesLabel = String(localized: "Occurrences")
        static let contextPackTimeSavedLabel = String(localized: "Time saved (ms)")
        static let contextPackCostSavedLabel = String(localized: "Cost saved (USD)")
        static let contextPackOwnerLabel = String(localized: "Owner")
        static let contextPackRefreshLabel = String(localized: "Refresh policy")
        static let contextPackRecommendedArtifactLabel = String(localized: "Recommended artifact")
        static let contextPackFallbackLabel = String(localized: "Fallback instructions")

        static func decisionSnoozedBadge(_ until: Date) -> String {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return "snoozed until \(formatter.string(from: until))"
        }
    }
}
