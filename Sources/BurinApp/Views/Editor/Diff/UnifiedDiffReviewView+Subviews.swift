//
//  UnifiedDiffReviewView+Subviews.swift
//  burin
//

import BurinCore
import SwiftUI

// MARK: - Semantic changeset

/// Harn-owned symbol summary shown before the ordinary file/hunk review.
struct ReviewChangesetSummaryView: View {
    let changeset: HarnReviewChangeset

    private var headline: String {
        let counts = changeset.counts
        if changeset.semanticChangeCount == 0 {
            return "\(L10n.AgentDiff.noSymbolBehaviorChanges), \(counts.filesReshapedOnly) reshaped-only"
        }
        return "\(counts.signaturesChanged) signature\(counts.signaturesChanged == 1 ? "" : "s") changed (\(counts.exportedSignaturesChanged) public/exported), +\(counts.symbolsAdded) −\(counts.symbolsRemoved), \(counts.symbolsRenamed) renamed, \(counts.symbolsMoved) moved"
    }

    private var scope: String {
        var parts = [
            "\(changeset.counts.filesStructural) structural",
            "\(changeset.counts.filesReshapedOnly) reshaped-only"
        ]
        if changeset.counts.filesDegraded > 0 {
            parts.append("\(changeset.counts.filesDegraded) degraded")
        }
        return parts.metadataJoined()
    }

    private var candidateCallerLabels: [String] {
        changeset.candidateCallers.flatMap { candidate in
            candidate.callers.map { caller in
                "\(candidate.symbolName) → \(caller.path):\(caller.line) \(caller.signature)"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(L10n.AgentDiff.changeset, systemImage: "point.3.connected.trianglepath.dotted")
                .font(.burin(BurinFontSize.body, weight: .bold))
                .foregroundColor(.primary)
            Text(headline)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.primary)
            Text(scope)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
            ForEach(Array(changeset.changes.prefix(4).enumerated()), id: \.offset) { _, change in
                Text("• \(label(for: change))")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            if changeset.candidateCallerCount > 0 {
                Text(
                    "\(changeset.candidateCallerCount) candidate caller\(changeset.candidateCallerCount == 1 ? "" : "s"), \(L10n.AgentDiff.nameMatchedCallsHeuristic)"
                )
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                ForEach(Array(candidateCallerLabels.prefix(3).enumerated()), id: \.offset) { _, label in
                    Text("↳ \(label)")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.controlBackgroundColor).opacity(0.65))
        .continuousCornerRadius(BurinCornerRadius.lg)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(L10n.AgentDiff.changeset). \(headline). \(scope)")
    }

    private func label(for change: HarnReviewChangeset.Change) -> String {
        switch change.kind {
        case "renamed":
            return String(localized: "renamed \(change.before?.name ?? "?") → \(change.after?.name ?? "?")")
        case "signature_changed":
            return String(localized: "signature changed: \(change.after?.kind ?? "symbol") \(change.after?.name ?? "?")")
        case "moved":
            return String(localized: "moved \(change.after?.name ?? "?")")
        case "added":
            return String(localized: "added \(change.after?.kind ?? "symbol") \(change.after?.name ?? "?")")
        case "removed":
            return String(localized: "removed \(change.before?.kind ?? "symbol") \(change.before?.name ?? "?")")
        default:
            return change.kind.replacingOccurrences(of: "_", with: " ")
        }
    }
}

// MARK: - UnifiedEditSection

/// One pending edit (a single agent write to a file) within the unified review
/// surface. Renders the file's hunks with per-hunk accept/reject, supports
/// hand-editing the proposed content before accepting, and surfaces the file's
/// post-edit LSP diagnostics inline.
struct UnifiedEditSection: View {
    let edit: PendingEdit
    @ObservedObject var editsManager: PendingEditsManager
    let diagnostics: [DiagnosticEntry]
    @Binding var focusedHunk: ReviewHunkRef?
    let rotorNamespace: Namespace.ID

    @State private var isExpanded = true
    @State private var isEditing = false
    @State private var draft = ""

    private var hunks: [DiffHunk] { edit.hunks }
    private var isPending: Bool { edit.status == .pending }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            fileHeader
            if let refusal = edit.refusal {
                Label(refusal, systemImage: "exclamationmark.triangle")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(BurinColors.warning)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            if isExpanded {
                if isEditing {
                    inlineEditor
                } else {
                    diffContent
                }
                if !diagnostics.isEmpty {
                    diagnosticsSection
                }
            }
            if isPending && !isEditing {
                fileActions
            }
        }
        .background(Color(.controlBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                .stroke(statusBorderColor, lineWidth: 1)
        )
    }

    // MARK: - File Header

    private var fileHeader: some View {
        HStack(spacing: 6) {
            Button(action: { withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() } }, label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .frame(width: 14)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(isExpanded ? L10n.AgentDiff.collapseFile : L10n.AgentDiff.expandFile)

            Image(systemName: fileIcon)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(fileIconColor)

            Text(edit.fileName)
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)

            Text(fileDirectory)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.head)

            if edit.isEdited {
                Text(L10n.AgentDiff.edited)
                    .font(.burin(BurinFontSize.micro, weight: .bold))
                    .foregroundColor(reviewAccent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(reviewAccent.opacity(0.12))
                    .continuousCornerRadius(BurinCornerRadius.xs)
            }

            Spacer()

            HStack(spacing: 6) {
                if edit.totalAdditions > 0 {
                    Text("+\(edit.totalAdditions)")
                        .font(.burin(BurinFontSize.label, weight: .bold))
                        .foregroundColor(BurinColors.diffAddedStrong)
                }
                if edit.totalDeletions > 0 {
                    Text("-\(edit.totalDeletions)")
                        .font(.burin(BurinFontSize.label, weight: .bold))
                        .foregroundColor(BurinColors.diffRemovedStrong)
                }
            }

            statusBadge
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(BurinColors.surfaceTint)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(edit.fileName), +\(edit.totalAdditions) -\(edit.totalDeletions)")
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch edit.status {
        case .pending:
            EmptyView()
        case .accepted:
            Text(L10n.AgentDiff.accepted)
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(BurinColors.diffAdded)
                .continuousCornerRadius(BurinCornerRadius.sm)
        case .rejected:
            Text(L10n.AgentDiff.rejected)
                .font(.burin(BurinFontSize.caption, weight: .bold))
                .foregroundColor(.red)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(BurinColors.diffRemoved)
                .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    private var statusBorderColor: Color {
        switch edit.status {
        case .pending: return BurinColors.borderFocused.opacity(0.625)
        case .accepted: return BurinColors.diffAdded.opacity(2.0)
        case .rejected: return BurinColors.diffRemoved.opacity(2.0)
        }
    }

    // MARK: - Diff content

    private var diffContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if hunks.isEmpty {
                HStack {
                    Spacer()
                    Text(L10n.AgentDiff.noChanges)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                        .padding(.vertical, 12)
                    Spacer()
                }
            } else {
                ForEach(Array(hunks.enumerated()), id: \.offset) { index, hunk in
                    hunkView(index: index, hunk: hunk)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }

    private func hunkStatus(_ index: Int) -> PendingEditStatus {
        index < edit.hunkStatuses.count ? edit.hunkStatuses[index].status : .pending
    }

    private func hunkView(index: Int, hunk: DiffHunk) -> some View {
        let ref = ReviewHunkRef(editId: edit.id, hunkIndex: index)
        let status = hunkStatus(index)
        let isFocused = focusedHunk == ref
        let rendered = DiffSyntaxRenderer.attributedLines(
            for: hunk,
            filePath: edit.filePath,
            fontSize: BurinFontSize.body,
            colors: ThemeManager.shared.colors,
            tint: lineTextColor
        )
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("@@ -\(hunk.oldStart) +\(hunk.newStart) @@")
                    .font(.burin(BurinFontSize.label, weight: .medium, design: .monospaced))
                    .foregroundColor(reviewAccent.opacity(0.8))
                Spacer()
                hunkStatusControls(ref: ref, status: status)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(BurinColors.accentWash.opacity(1.2))

            ForEach(Array(hunk.lines.enumerated()), id: \.element.id) { lineIndex, line in
                diffLineView(line, text: rendered[lineIndex])
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(isFocused ? reviewAccent : BurinColors.surfaceSubtle.opacity(0.8), lineWidth: isFocused ? 1.5 : 0.5)
        )
        .opacity(status == .rejected ? 0.5 : 1.0)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.AgentDiff.hunkLabel(edit.fileName, index + 1, max(edit.hunkStatuses.count, 1)))
        .accessibilityValue(statusLabel(status))
        .accessibilityRotorEntry(id: ref, in: rotorNamespace)
    }

    @ViewBuilder
    private func hunkStatusControls(ref: ReviewHunkRef, status: PendingEditStatus) -> some View {
        if !isPending || status != .pending {
            Text(statusLabel(status))
                .font(.burin(BurinFontSize.micro, weight: .bold))
                .foregroundColor(statusColor(status))
        } else {
            HStack(spacing: 6) {
                Button(action: { editsManager.rejectHunk(editId: ref.editId, hunkIndex: ref.hunkIndex) }, label: {
                    Image(systemName: "xmark")
                        .font(.burin(BurinFontSize.micro, weight: .bold))
                        .foregroundColor(BurinColors.danger)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(L10n.AgentDiff.rejectHunk)

                Button(action: { editsManager.acceptHunk(editId: ref.editId, hunkIndex: ref.hunkIndex) }, label: {
                    Image(systemName: "checkmark")
                        .font(.burin(BurinFontSize.micro, weight: .bold))
                        .foregroundColor(BurinColors.success)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(L10n.AgentDiff.acceptHunk)
            }
        }
    }

    private func statusLabel(_ status: PendingEditStatus) -> String {
        switch status {
        case .pending: return L10n.AgentDiff.pending
        case .accepted: return L10n.AgentDiff.accepted
        case .rejected: return L10n.AgentDiff.rejected
        }
    }

    private func statusColor(_ status: PendingEditStatus) -> Color {
        switch status {
        case .pending: return .secondary
        case .accepted: return BurinColors.success
        case .rejected: return BurinColors.danger
        }
    }

    private func diffLineView(_ line: DiffLine, text: AttributedString) -> some View {
        HStack(spacing: 0) {
            Text(line.oldLineNumber.map { String($0) } ?? "")
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .foregroundColor(.secondary.opacity(0.5))
                .frame(width: 36, alignment: .trailing)
            Text(line.newLineNumber.map { String($0) } ?? "")
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .foregroundColor(.secondary.opacity(0.5))
                .frame(width: 36, alignment: .trailing)
            Text(linePrefix(line.type))
                .font(.burin(BurinFontSize.body, weight: .bold, design: .monospaced))
                .foregroundColor(linePrefixColor(line.type))
                .frame(width: 14)
            Text(text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
        .padding(.horizontal, 4)
        .background(lineBackground(line.type))
    }

    private func linePrefix(_ type: DiffLineType) -> String {
        switch type {
        case .context: return " "
        case .addition: return "+"
        case .deletion: return "-"
        }
    }

    private func linePrefixColor(_ type: DiffLineType) -> Color {
        switch type {
        case .context: return .secondary.opacity(0.3)
        case .addition: return BurinColors.diffAddedStrong
        case .deletion: return BurinColors.diffRemovedStrong
        }
    }

    private func lineTextColor(_ type: DiffLineType) -> Color {
        switch type {
        case .context: return .primary.opacity(0.7)
        case .addition: return BurinColors.diffAddedStrong
        case .deletion: return BurinColors.diffRemovedStrong
        }
    }

    private func lineBackground(_ type: DiffLineType) -> Color {
        switch type {
        case .context: return .clear
        case .addition: return BurinColors.diffAdded
        case .deletion: return BurinColors.diffRemoved
        }
    }

    // MARK: - Inline editor

    private var inlineEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextEditor(text: $draft)
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .frame(minHeight: 160, maxHeight: 360)
                .padding(6)
                .background(Color(.textBackgroundColor))
                .continuousCornerRadius(BurinCornerRadius.sm)
                .overlay(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                        .stroke(reviewAccent.opacity(0.5), lineWidth: 1)
                )
                .accessibilityLabel(L10n.AgentDiff.editProposed)

            HStack {
                Spacer()
                Button(L10n.AgentDiff.cancelEdit) { isEditing = false }
                    .buttonStyle(.plain)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.secondary)
                    .plainButtonHover()

                Button(action: {
                    editsManager.setEditedContent(editId: edit.id, content: draft)
                    isEditing = false
                }, label: {
                    Text(L10n.AgentDiff.saveEdit)
                        .font(.burin(BurinFontSize.label, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(reviewAccent)
                        .continuousCornerRadius(BurinCornerRadius.md)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    // MARK: - Diagnostics

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.AgentDiff.diagnosticCount(diagnostics.count))
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(.secondary)
            ForEach(diagnostics.sorted { $0.severity < $1.severity }) { diagnostic in
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: diagnosticIcon(diagnostic.severity))
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(diagnostic.severity.swiftUIColor)
                    Text("\(diagnostic.line + 1): \(diagnostic.message)")
                        .font(.burin(BurinFontSize.label, design: .monospaced))
                        .foregroundColor(.primary.opacity(0.85))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(diagnostic.severity.label) line \(diagnostic.line + 1): \(diagnostic.message)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle.opacity(0.5))
    }

    private func diagnosticIcon(_ severity: DiagnosticEntry.Severity) -> String {
        switch severity {
        case .error: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        case .hint: return "lightbulb.fill"
        }
    }

    // MARK: - File actions

    private var fileActions: some View {
        HStack(spacing: 8) {
            Spacer()

            Button(action: beginEditing) {
                HStack(spacing: 4) {
                    Image(systemName: "pencil").font(.burin(BurinFontSize.caption))
                    Text(L10n.AgentDiff.editProposed).font(.burin(BurinFontSize.label, weight: .medium))
                }
                .foregroundColor(reviewAccent)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(reviewAccent.opacity(0.12))
                .continuousCornerRadius(BurinCornerRadius.md)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(L10n.AgentDiff.editProposed)
            .accessibilityHint("Hand-edit the proposed content before accepting")

            Button(action: { editsManager.rejectEdit(id: edit.id) }, label: {
                HStack(spacing: 4) {
                    Image(systemName: "xmark").font(.burin(BurinFontSize.caption))
                    Text(L10n.AgentDiff.reject).font(.burin(BurinFontSize.label, weight: .medium))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(BurinColors.diffRejectFill)
                .continuousCornerRadius(BurinCornerRadius.md)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(L10n.AgentDiff.reject)

            Button(action: { editsManager.acceptEdit(id: edit.id) }, label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark").font(.burin(BurinFontSize.caption))
                    Text(L10n.AgentDiff.accept).font(.burin(BurinFontSize.label, weight: .medium))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(reviewAccent)
                .continuousCornerRadius(BurinCornerRadius.md)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(L10n.AgentDiff.accept)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func beginEditing() {
        draft = edit.contentToAccept
        isEditing = true
    }

    // MARK: - File metadata

    private var fileDirectory: String {
        let dir = (edit.filePath as NSString).deletingLastPathComponent
        let components = dir.components(separatedBy: "/")
        if components.count > 2 {
            return components.suffix(2).joined(separator: "/")
        }
        return dir
    }

    private var fileIcon: String {
        let ext = (edit.filePath as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "ts", "tsx", "js", "jsx": return "chevron.left.forwardslash.chevron.right"
        case "py": return "number"
        case "json": return "curlybraces"
        case "md": return "doc.richtext"
        case "html", "css": return "globe"
        case "rs": return "gearshape"
        case "go": return "chevron.left.forwardslash.chevron.right"
        default: return "doc.text"
        }
    }

    private var fileIconColor: Color {
        // Language branding lives in the language registry, not in diff chrome.
        LanguageRegistry.shared.iconColor(forFileName: edit.filePath)
    }
}

// MARK: - Diff Computation Utilities

/// Standalone utility for computing diff statistics without building full views.
/// Used by the in-chat change summary (`FileChange`-based) and by tests.
enum DiffStats {
    struct ReviewSummary {
        let fileCount: Int
        let pendingCount: Int
        let acceptedCount: Int
        let rejectedCount: Int
        let totalAdditions: Int
        let totalDeletions: Int
        let totalHunks: Int

        var hasAnyPending: Bool { pendingCount > 0 }
    }

    struct FileDiffSummary {
        let filePath: String
        let additions: Int
        let deletions: Int
        let hunkCount: Int
    }

    /// Compute diff statistics for a single file change.
    static func summary(oldText: String, newText: String, filePath: String = "", contextLines: Int = 3) -> FileDiffSummary {
        let hunks = DiffEngine.diff(oldText: oldText, newText: newText, contextLines: contextLines)
        let additions = hunks.reduce(0) { $0 + $1.additionCount }
        let deletions = hunks.reduce(0) { $0 + $1.deletionCount }
        return FileDiffSummary(filePath: filePath, additions: additions, deletions: deletions, hunkCount: hunks.count)
    }

    struct AggregateDiffSummary {
        let totalAdditions: Int
        let totalDeletions: Int
        let totalHunks: Int
    }

    /// Compute aggregate diff statistics for multiple file changes.
    static func aggregateSummary(changes: [FileChange], contextLines: Int = 3) -> AggregateDiffSummary {
        var totalAdd = 0
        var totalDel = 0
        var totalHunks = 0
        for change in changes {
            let s = summary(oldText: change.oldContent, newText: change.newContent, filePath: change.filePath, contextLines: contextLines)
            totalAdd += s.additions
            totalDel += s.deletions
            totalHunks += s.hunkCount
        }
        return AggregateDiffSummary(totalAdditions: totalAdd, totalDeletions: totalDel, totalHunks: totalHunks)
    }

    static func reviewSummary(changes: [FileChange], contextLines: Int = 3) -> ReviewSummary {
        let aggregate = aggregateSummary(changes: changes, contextLines: contextLines)
        let pendingCount = changes.filter { $0.status == .pending }.count
        let acceptedCount = changes.filter { $0.status == .accepted }.count
        let rejectedCount = changes.count - pendingCount - acceptedCount

        return ReviewSummary(
            fileCount: changes.count,
            pendingCount: pendingCount,
            acceptedCount: acceptedCount,
            rejectedCount: rejectedCount,
            totalAdditions: aggregate.totalAdditions,
            totalDeletions: aggregate.totalDeletions,
            totalHunks: aggregate.totalHunks
        )
    }
}
