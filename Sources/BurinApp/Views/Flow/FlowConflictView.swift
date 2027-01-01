//
//  FlowConflictView.swift
//  burin
//
//  Typed Flow atom conflict resolver. Semantic conflicts stay structured and
//  never fall back to git conflict marker text.
//

import SwiftUI
import CollaborationEngine

struct FlowConflictView: View {
    let conflict: FlowConflict
    let isPending: Bool
    let onResolve: (FlowConflictResolutionKind) -> Void

    private var recommendedKind: FlowConflictResolutionKind {
        conflict.suggestedResolutions.first(where: \.isRecommended)?.kind
            ?? (conflict.overlapKind == .nonOverlapping ? .acceptBoth : .deferToHuman)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            header
            if let summary = conflict.summary, !summary.isEmpty {
                Text(summary)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            atomComparison
            if !conflict.suggestedResolutions.isEmpty {
                suggestedResolutions
            }
            resolutionBar
        }
        .padding(BurinSpacing.sm)
        .background(BurinColors.warningSubtle)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("flow.conflict.\(conflict.id)")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: BurinSpacing.xsm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.orange)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: BurinSpacing.xs) {
                        title.lineLimit(1)
                        overlapLabel
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        title
                        overlapLabel
                    }
                }
                Text(commonPathLabel)
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if isPending {
                ProgressView()
                    .scaleEffect(0.7)
                    .frame(width: 18, height: 18)
            }
        }
    }

    private var title: some View {
        Text(L10n.FlowSliceReview.conflictTitle)
            .font(.burin(BurinFontSize.body, weight: .semibold))
    }

    private var overlapLabel: some View {
        Text(conflict.overlapKind.displayLabel)
            .font(.burin(BurinFontSize.caption, weight: .bold))
            .lineLimit(1)
            .foregroundColor(BurinColors.warning)
            .padding(.horizontal, BurinSpacing.xs)
            .padding(.vertical, 1)
            .background(BurinColors.warningMuted)
            .continuousCornerRadius(BurinCornerRadius.xs)
    }

    private var commonPathLabel: String {
        if conflict.atomA.displayPath == conflict.atomB.displayPath {
            return conflict.atomA.displayPath
        }
        return "\(conflict.atomA.displayPath) <-> \(conflict.atomB.displayPath)"
    }

    private var atomComparison: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: BurinSpacing.sm) {
                atomColumn(label: L10n.FlowSliceReview.conflictAtomA, atom: conflict.atomA)
                Divider()
                atomColumn(label: L10n.FlowSliceReview.conflictAtomB, atom: conflict.atomB)
            }
            VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                atomColumn(label: L10n.FlowSliceReview.conflictAtomA, atom: conflict.atomA)
                Divider()
                atomColumn(label: L10n.FlowSliceReview.conflictAtomB, atom: conflict.atomB)
            }
        }
    }

    private func atomColumn(label: String, atom: FlowSliceAtomEntry) -> some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            HStack(alignment: .top, spacing: BurinSpacing.xs) {
                FlowPersonaAvatar(persona: atom.persona, principal: atom.principal, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label.uppercased())
                        .font(.burin(BurinFontSize.micro, weight: .bold))
                        .foregroundColor(.secondary)
                    Text(atom.persona)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .lineLimit(1)
                    Text(atom.principal)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if let summary = atom.summary, !summary.isEmpty {
                Text(summary)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(String(atom.atomId.prefix(12)) + "...")
                .font(.burin(BurinFontSize.caption, design: .monospaced))
                .foregroundColor(.secondary)
            compactDiff(atom)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func compactDiff(_ atom: FlowSliceAtomEntry) -> some View {
        if atom.hunks.isEmpty {
            Text(L10n.FlowSliceReview.conflictNoDiff)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(atom.hunks.prefix(2).enumerated()), id: \.offset) { _, hunk in
                    ForEach(Array(hunk.lines.prefix(6).enumerated()), id: \.offset) { _, line in
                        diffLine(line)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceTint)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    private func diffLine(_ line: FlowSliceDiffLine) -> some View {
        HStack(spacing: 4) {
            Text(line.kind.prefix)
                .font(.burin(BurinFontSize.caption, weight: .bold, design: .monospaced))
                .foregroundColor(line.kind.foregroundColor)
                .frame(width: 10)
            Text(line.text)
                .font(.burin(BurinFontSize.caption, design: .monospaced))
                .foregroundColor(line.kind.foregroundColor)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, BurinSpacing.xs)
        .padding(.vertical, 1)
        .background(line.kind.backgroundColor)
    }

    private var suggestedResolutions: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.FlowSliceReview.conflictSuggestions.uppercased())
                .font(.burin(BurinFontSize.micro, weight: .bold))
                .foregroundColor(.secondary)
            ForEach(conflict.suggestedResolutions) { suggestion in
                HStack(alignment: .top, spacing: BurinSpacing.xs) {
                    Image(systemName: suggestion.kind == recommendedKind ? "sparkles" : "lightbulb")
                        .foregroundColor(suggestion.kind == recommendedKind ? .orange : .secondary)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(suggestion.title ?? suggestion.kind.displayLabel)
                            .font(.burin(BurinFontSize.caption, weight: .semibold))
                        if let summary = suggestion.summary, !summary.isEmpty {
                            Text(summary)
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                }
            }
        }
    }

    private var resolutionBar: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 128), spacing: BurinSpacing.xs)],
            alignment: .leading,
            spacing: BurinSpacing.xs
        ) {
            ForEach(FlowConflictResolutionKind.allCases, id: \.self) { kind in
                Button(action: { onResolve(kind) }, label: {
                    Label(kind.displayLabel, systemImage: kind.iconName)
                        .labelStyle(.titleAndIcon)
                })
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .buttonStyle(kind == recommendedKind ? .burinPrimary : .burinStandard)
                .keyboardShortcut(kind.shortcut, modifiers: [])
                .disabled(isPending)
                .help(kind.keyboardHelp)
                .accessibilityIdentifier("flow.conflict.\(kind.rawValue)")
            }
        }
    }
}

extension FlowConflictOverlapKind {
    var displayLabel: String {
        switch self {
        case .nonOverlapping: return L10n.FlowSliceReview.conflictNonOverlapping
        case .textRange: return L10n.FlowSliceReview.conflictTextRange
        case .semanticIntent: return L10n.FlowSliceReview.conflictSemanticIntent
        case .sameSymbol: return L10n.FlowSliceReview.conflictSameSymbol
        case .dependency: return L10n.FlowSliceReview.conflictDependency
        case .invariant: return L10n.FlowSliceReview.conflictInvariant
        case .unknown(let value): return value.replacingOccurrences(of: "_", with: " ")
        }
    }
}

extension FlowConflictResolutionKind {
    var displayLabel: String {
        switch self {
        case .acceptA: return L10n.FlowSliceReview.conflictAcceptA
        case .acceptB: return L10n.FlowSliceReview.conflictAcceptB
        case .acceptBoth: return L10n.FlowSliceReview.conflictAcceptBoth
        case .manualMerge: return L10n.FlowSliceReview.conflictManualMerge
        case .deferToHuman: return L10n.FlowSliceReview.conflictDeferToHuman
        }
    }

    var iconName: String {
        switch self {
        case .acceptA: return "a.circle"
        case .acceptB: return "b.circle"
        case .acceptBoth: return "arrow.triangle.merge"
        case .manualMerge: return "square.and.pencil"
        case .deferToHuman: return "person.crop.circle.badge.questionmark"
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .acceptA: return "1"
        case .acceptB: return "2"
        case .acceptBoth: return "3"
        case .manualMerge: return "m"
        case .deferToHuman: return "d"
        }
    }

    var keyboardHelp: String {
        switch self {
        case .acceptA: return L10n.FlowSliceReview.conflictAcceptAHelp
        case .acceptB: return L10n.FlowSliceReview.conflictAcceptBHelp
        case .acceptBoth: return L10n.FlowSliceReview.conflictAcceptBothHelp
        case .manualMerge: return L10n.FlowSliceReview.conflictManualMergeHelp
        case .deferToHuman: return L10n.FlowSliceReview.conflictDeferToHumanHelp
        }
    }
}

private extension FlowSliceDiffLine.Kind {
    var prefix: String {
        switch self {
        case .added: return "+"
        case .removed: return "-"
        case .context: return " "
        }
    }

    var foregroundColor: Color {
        switch self {
        case .added: return BurinColors.diffAddedStrong
        case .removed: return BurinColors.diffRemovedStrong
        case .context: return .primary
        }
    }

    var backgroundColor: Color {
        switch self {
        case .added: return BurinColors.diffAdded
        case .removed: return BurinColors.diffRemoved
        case .context: return Color.clear
        }
    }
}

#Preview("Typed Flow Conflicts") {
    ScrollView {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            FlowConflictView(
                conflict: FlowConflictPreviewFixtures.semanticConflict,
                isPending: false,
                onResolve: { _ in }
            )
            FlowConflictView(
                conflict: FlowConflictPreviewFixtures.commutingConflict,
                isPending: false,
                onResolve: { _ in }
            )
        }
        .padding()
        .frame(width: 760)
    }
}

private enum FlowConflictPreviewFixtures {
    static let semanticConflict = FlowConflict(
        conflictId: "conflict-router-policy",
        atomA: atom(
            id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            persona: "fixer",
            summary: "Routes admin traffic through the billing middleware.",
            oldLine: "router.use(\"/admin\", authMiddleware)",
            newLine: "router.use(\"/admin\", billingMiddleware, authMiddleware)"
        ),
        atomB: atom(
            id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            persona: "archivist",
            summary: "Preserves the documented auth-first invariant for admin routes.",
            oldLine: "router.use(\"/admin\", authMiddleware)",
            newLine: "router.use(\"/admin\", authMiddleware, auditMiddleware)"
        ),
        overlapKind: .semanticIntent,
        suggestedResolutions: [
            FlowConflictSuggestedResolution(
                kind: .manualMerge,
                title: "Merge middleware order manually",
                summary: "Keep auth first, then audit, then billing.",
                isRecommended: true
            ),
            FlowConflictSuggestedResolution(kind: .deferToHuman)
        ],
        summary: "Both atoms update the same route policy with incompatible middleware ordering."
    )

    static let commutingConflict = FlowConflict(
        conflictId: "conflict-independent-docs",
        atomA: atom(
            id: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
            persona: "ship-captain",
            summary: "Adds retry-budget notes to the runbook.",
            oldLine: "## Retry budget",
            newLine: "Retry budget is capped at three attempts."
        ),
        atomB: atom(
            id: "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
            persona: "author",
            summary: "Adds dashboard links to the same runbook section.",
            oldLine: "## Retry budget",
            newLine: "Dashboard: /observability/retry-budget"
        ),
        overlapKind: .nonOverlapping,
        suggestedResolutions: [
            FlowConflictSuggestedResolution(
                kind: .acceptBoth,
                title: "Accept both atoms",
                summary: "The edits commute even though they touched the same section.",
                isRecommended: true
            )
        ],
        summary: "The atoms overlap by section, but their final text does not conflict."
    )

    private static func atom(
        id: String,
        persona: String,
        summary: String,
        oldLine: String,
        newLine: String
    ) -> FlowSliceAtomEntry {
        FlowSliceAtomEntry(
            atomId: id,
            sequence: 0,
            displayPath: "Sources/App/Router.swift",
            summary: summary,
            principal: persona == "author" ? "riley" : "agent-\(String(id.prefix(4)))",
            persona: persona,
            agentRunId: "run-preview",
            toolCallId: "tool-preview",
            traceId: "trace-preview",
            transcriptRef: "transcript:preview",
            timestamp: "2026-04-29T12:00:00.000Z",
            hunks: [
                FlowSliceDiffHunk(
                    oldStart: 24,
                    oldLines: 1,
                    newStart: 24,
                    newLines: 1,
                    lines: [
                        FlowSliceDiffLine(kind: .removed, text: oldLine, oldNumber: 24),
                        FlowSliceDiffLine(kind: .added, text: newLine, newNumber: 24)
                    ]
                )
            ]
        )
    }
}
