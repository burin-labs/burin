//
//  UnifiedDiffReviewView.swift
//  burin
//
//  The unified, cross-file agent-edit review surface (#1471). One scrollable
//  multibuffer where the reviewer sees every pending edit from a turn grouped
//  by file, accepts/rejects per hunk or per file, hand-edits a proposed change
//  before accepting, and sees post-edit LSP diagnostics inline. Backed by the
//  single `PendingEditsManager` queue — there is no parallel per-file review
//  model. Keyboard-driven (n/p between hunks, a/r to act) and VoiceOver
//  navigable via a hunks rotor.
//

import SwiftUI

// MARK: - Hunk reference

/// Stable address of one hunk within the review surface, used for keyboard
/// focus and the VoiceOver rotor.
struct ReviewHunkRef: Hashable {
    let editId: UUID
    let hunkIndex: Int
}

// MARK: - UnifiedDiffReviewView

/// Aggregated multi-file diff review panel shown as a sheet after the agent
/// completes edits. This is the primary trust surface for agentic code changes.
struct UnifiedDiffReviewView: View {
    @ObservedObject var editsManager: PendingEditsManager
    @ObservedObject var diagnosticsManager = DiagnosticsManager.shared
    @Environment(\.dismiss) private var dismiss

    @FocusState private var keyboardFocused: Bool
    @State private var focusedHunk: ReviewHunkRef?
    @Namespace private var rotorNamespace

    /// Every edit the surface is reviewing this turn (pending + just-resolved).
    private var edits: [PendingEdit] { editsManager.pendingEdits }

    var pendingCount: Int { edits.filter { $0.status == .pending }.count }
    var acceptedCount: Int { edits.filter { $0.status == .accepted }.count }
    var rejectedCount: Int { edits.filter { $0.status == .rejected }.count }
    var hasAnyPending: Bool { pendingCount > 0 }
    private var hasOpenQuestion: Bool { edits.contains { $0.status == .pending && $0.refusal == nil } }

    private var totalAdditions: Int { edits.reduce(0) { $0 + $1.totalAdditions } }
    private var totalDeletions: Int { edits.reduce(0) { $0 + $1.totalDeletions } }

    /// Flat, ordered list of every still-pending hunk across all pending edits.
    /// Drives n/p navigation and the rotor.
    var orderedHunks: [ReviewHunkRef] {
        edits.filter { $0.status == .pending }.flatMap { edit in
            edit.hunkStatuses
                .filter { $0.status == .pending }
                .map { ReviewHunkRef(editId: edit.id, hunkIndex: $0.id) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            reviewList
            Divider()
            bottomBar
        }
        .frame(minWidth: 720, idealWidth: 940, minHeight: 440, idealHeight: 640)
        .background(Color(.windowBackgroundColor))
        .onDisappear { editsManager.clearResolved() }
    }

    // MARK: - Review list

    private var reviewList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let changeset = editsManager.reviewChangeset {
                        ReviewChangesetSummaryView(changeset: changeset)
                    }
                    if !editsManager.otherPaths.isEmpty {
                        Text(L10n.AgentDiff.otherFilesChanged(editsManager.otherPaths))
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                    }
                    if edits.isEmpty {
                        emptyState
                    } else {
                        ForEach(edits) { edit in
                            UnifiedEditSection(
                                edit: edit,
                                editsManager: editsManager,
                                diagnostics: diagnosticsManager.diagnostics(forFile: edit.filePath),
                                focusedHunk: $focusedHunk,
                                rotorNamespace: rotorNamespace
                            )
                            .id(edit.id)
                        }
                    }
                }
                .padding(16)
            }
            .focusable()
            .focused($keyboardFocused)
            .focusEffectDisabled()
            .onKeyPress("n") { moveFocus(by: 1, proxy: proxy); return .handled }
            .onKeyPress("p") { moveFocus(by: -1, proxy: proxy); return .handled }
            .onKeyPress(.downArrow) { moveFocus(by: 1, proxy: proxy); return .handled }
            .onKeyPress(.upArrow) { moveFocus(by: -1, proxy: proxy); return .handled }
            .onKeyPress("a") { actOnFocusedHunk(accept: true); return .handled }
            .onKeyPress("r") { actOnFocusedHunk(accept: false); return .handled }
            .onKeyPress(.escape) { dismiss(); return .handled }
            .accessibilityRotor(L10n.AgentDiff.hunks) {
                ForEach(orderedHunks, id: \.self) { ref in
                    AccessibilityRotorEntry(rotorLabel(for: ref), id: ref, in: rotorNamespace)
                }
            }
            .onAppear {
                keyboardFocused = true
                if focusedHunk == nil { focusedHunk = orderedHunks.first }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
            Text(L10n.AgentDiff.noPendingChanges)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.doc.fill")
                .font(.burin(BurinFontSize.headline))
                .foregroundColor(reviewAccent)

            Text(L10n.AgentDiff.agentChanges)
                .font(.burin(BurinFontSize.headline, weight: .bold))
                .foregroundColor(.primary)

            Text("(\(L10n.AgentDiff.fileCount(edits.count)))")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)

            HStack(spacing: 6) {
                if totalAdditions > 0 {
                    Text("+\(totalAdditions)")
                        .font(.burin(BurinFontSize.body, weight: .bold))
                        .foregroundColor(BurinColors.diffAddedStrong)
                }
                if totalDeletions > 0 {
                    Text("-\(totalDeletions)")
                        .font(.burin(BurinFontSize.body, weight: .bold))
                        .foregroundColor(BurinColors.diffRemovedStrong)
                }
            }

            Spacer()

            if hasOpenQuestion {
                headerButton(
                    title: L10n.AgentDiff.rejectAll,
                    systemImage: "xmark",
                    background: BurinColors.diffRejectFill,
                    hint: String(localized: "Reject every pending change and close the review")
                ) {
                    editsManager.rejectAll()
                    if !hasAnyPending { dismiss() }
                }
                headerButton(
                    title: L10n.AgentDiff.acceptAll,
                    systemImage: "checkmark",
                    background: reviewAccent,
                    hint: String(localized: "Accept every pending change and close the review")
                ) {
                    editsManager.acceptAll()
                    if !hasAnyPending { dismiss() }
                }
            } else {
                Button(L10n.AgentDiff.done) { dismiss() }
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(reviewAccent)
                    .continuousCornerRadius(BurinCornerRadius.base)
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityHint("Close the review after all changes are resolved")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(.windowBackgroundColor))
    }

    private func headerButton(
        title: String,
        systemImage: String,
        background: Color,
        hint: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage).font(.burin(BurinFontSize.label))
                Text(title).font(.burin(BurinFontSize.body, weight: .medium))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(background)
            .continuousCornerRadius(BurinCornerRadius.base)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .accessibilityLabel(title)
        .accessibilityHint(hint)
    }

    // MARK: - Keyboard navigation

    private func moveFocus(by delta: Int, proxy: ScrollViewProxy) {
        let hunks = orderedHunks
        guard !hunks.isEmpty else { return }
        let currentIndex = focusedHunk.flatMap { hunks.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
        let nextIndex = (currentIndex + delta + hunks.count) % hunks.count
        let target = hunks[nextIndex]
        focusedHunk = target
        withAnimation(.easeInOut(duration: 0.15)) {
            proxy.scrollTo(target.editId, anchor: .center)
        }
    }

    private func actOnFocusedHunk(accept: Bool) {
        guard let ref = focusedHunk ?? orderedHunks.first else { return }
        if accept {
            editsManager.acceptHunk(editId: ref.editId, hunkIndex: ref.hunkIndex)
        } else {
            editsManager.rejectHunk(editId: ref.editId, hunkIndex: ref.hunkIndex)
        }
        // The acted hunk (and possibly its whole edit) is no longer pending, so
        // recompute and land focus on the next remaining hunk.
        focusedHunk = orderedHunks.first { $0 != ref } ?? orderedHunks.first
    }

    private func rotorLabel(for ref: ReviewHunkRef) -> Text {
        guard let edit = edits.first(where: { $0.id == ref.editId }) else {
            return Text(L10n.AgentDiff.hunks)
        }
        return Text(L10n.AgentDiff.hunkLabel(edit.fileName, ref.hunkIndex + 1, edit.hunkStatuses.count))
    }
}
