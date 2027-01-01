//
//  CodeEditorView+Subviews.swift
//  burin
//

import BurinCore
import SwiftUI
import os
import AppKit
import LSPClient

private let editorSubviewsLogger = Logger(subsystem: "com.burin.code", category: "CodeEditorSubviews")

// MARK: - Diagnostic Popover View

struct DiagnosticPopoverView: View {
    let mark: DiagnosticGutterMark
    let filePath: String
    let diagnosticEntries: [DiagnosticEntry]
    let onDismiss: () -> Void
    var onFixWithAI: ((String, Int, String) -> Void)?
    @State private var codeActions: [LSPCodeAction] = []
    @State private var isLoadingActions = false
    @State private var pendingPreview: CodeActionPreviewItem?

    private var lineDiagnostics: [DiagnosticEntry] {
        diagnosticEntries.filter { $0.line == mark.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: mark.severity == .error ? "xmark.circle.fill" :
                        mark.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .foregroundColor(mark.severity.swiftUIColor)
                    .font(.burin(BurinFontSize.body))
                Text(mark.severity.label.uppercased())
                    .font(.burin(BurinFontSize.label, weight: .bold, design: .monospaced))
                    .foregroundColor(mark.severity.swiftUIColor)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Diagnostics.dismiss)
                .accessibilityLabel(L10n.Diagnostics.dismiss)
                .accessibilityHint("Close this diagnostic popover")
            }

            ForEach(lineDiagnostics) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if let code = entry.code, entry.isHarnDiagnostic {
                            HarnDiagnosticCodeChip(code: code)
                        }
                        if let safety = entry.safety {
                            HarnSafetyChip(safety: safety)
                        }
                    }
                    Text(entry.message)
                        .font(.burin(BurinFontSize.body, design: .monospaced))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Quick Fix section, grouped by safety
            if isLoadingActions {
                HStack(spacing: 4) {
                    ProgressView().scaleEffect(0.5).frame(width: 12, height: 12)
                    Text(L10n.Diagnostics.loadingFixes)
                        .font(.burin(BurinFontSize.label, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            } else if !codeActions.isEmpty {
                Divider()
                codeActionGroups
            }

            // Fix with AI button
            if onFixWithAI != nil {
                Divider()
                Button(action: {
                    let message = mark.messages.joined(separator: "; ")
                    onFixWithAI?(filePath, mark.id, message)
                    onDismiss()
                }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: "wand.and.stars")
                            .font(.burin(BurinFontSize.label))
                        Text(L10n.Diagnostics.fixWithAI)
                            .font(.burin(BurinFontSize.label, weight: .medium))
                    }
                    .foregroundColor(BurinColors.accent)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(L10n.Diagnostics.fixWithAI)
                .accessibilityHint("Send this diagnostic to the AI assistant for a fix suggestion")
            }
        }
        .padding(BurinSpacing.sm)
        .frame(maxWidth: 460, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(mark.severity.swiftUIColor.opacity(0.3), lineWidth: 1)
        )
        .padding(.leading, BurinSpacing.sm)
        .onAppear { fetchCodeActions() }
        .sheet(item: $pendingPreview) { preview in
            HarnRepairPreviewSheet(
                action: preview.action,
                resolvedEdit: preview.resolvedEdit,
                onConfirm: {
                    Task { await applyCodeAction(preview.action, resolvedEdit: preview.resolvedEdit) }
                    pendingPreview = nil
                },
                onCancel: { pendingPreview = nil }
            )
        }
    }

    @ViewBuilder
    private var codeActionGroups: some View {
        // Bucket actions by safety, with no-safety actions appended last
        // as plain quickfixes (e.g. non-Harn servers). Safety buckets
        // iterate in declaration order, so format-only / behavior-
        // preserving are listed first and needs-human last.
        let buckets = Dictionary(grouping: codeActions, by: { $0.safety })
        let sortedSafeties: [HarnDiagnosticSafety] = HarnDiagnosticSafety.allCases
            .filter { buckets[$0]?.isEmpty == false }

        ForEach(sortedSafeties, id: \.self) { safety in
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    HarnSafetyChip(safety: safety)
                    if safety.isDestructive {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.burin(BurinFontSize.micro))
                            .foregroundColor(.orange)
                            .help("Destructive change — review the preview before applying")
                            .accessibilityLabel("Destructive change")
                    }
                }
                ForEach(Array((buckets[safety] ?? []).enumerated()), id: \.offset) { _, action in
                    codeActionButton(action)
                }
            }
        }

        if let plain = buckets[nil], !plain.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(plain.enumerated()), id: \.offset) { _, action in
                    codeActionButton(action)
                }
            }
        }
    }

    @ViewBuilder
    private func codeActionButton(_ action: LSPCodeAction) -> some View {
        Button(action: { onCodeActionTapped(action) }, label: {
            HStack(spacing: 4) {
                Image(systemName: action.kind == "quickfix" ? "wrench.fill" : "sparkles")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(action.kind == "quickfix" ? .orange : BurinColors.accent)
                Text(action.title)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .lineLimit(2)
                if action.isPreferred {
                    Image(systemName: "star.fill")
                        .font(.system(size: 7))
                        .foregroundColor(.yellow)
                }
                if let safety = action.safety, !safety.supportsOneClickApply {
                    Text("preview")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                }
            }
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .accessibilityLabel(action.title)
        .accessibilityHint(
            action.safety?.supportsOneClickApply == false
                ? "Preview this suggested fix before applying"
                : "Apply this suggested fix"
        )
    }

    private func onCodeActionTapped(_ action: LSPCodeAction) {
        if let safety = action.safety, !safety.supportsOneClickApply {
            presentPreview(for: action)
            return
        }
        Task { await applyCodeAction(action) }
    }

    /// Show the confirmation sheet for a gated (`scope-local`+) repair. When the
    /// action carries no inline `edit` — a repair whose fix harn-lsp resolves on
    /// demand — fetch the edit first so the sheet previews the real diff instead
    /// of a placeholder.
    private func presentPreview(for action: LSPCodeAction) {
        guard action.edit == nil, let repairId = action.repairId else {
            pendingPreview = CodeActionPreviewItem(action: action)
            return
        }
        isLoadingActions = true
        Task {
            let resolved = await LSPManager.shared.resolveRepairEdit(path: filePath, repairId: repairId)
            await MainActor.run {
                isLoadingActions = false
                pendingPreview = CodeActionPreviewItem(action: action, resolvedEdit: resolved)
            }
        }
    }

    private func fetchCodeActions() {
        let lineDiags = diagnosticEntries.filter { $0.line == mark.id }
        guard !lineDiags.isEmpty else { return }

        isLoadingActions = true
        Task {
            let actions = await LSPManager.shared.codeActions(
                path: filePath,
                line: mark.id,
                character: 0,
                diagnostics: lineDiags
            )
            await MainActor.run {
                codeActions = actions
                isLoadingActions = false
            }
        }
    }

    /// Apply a code action. Uses the action's inline `edit` when present,
    /// otherwise resolves the repair through harn-lsp's `harn.applyRepair`
    /// command (passing any edit already resolved for the preview sheet).
    private func applyCodeAction(_ action: LSPCodeAction, resolvedEdit: LSPWorkspaceEdit? = nil) async {
        var edit = resolvedEdit ?? action.edit
        if edit == nil, let repairId = action.repairId {
            edit = await LSPManager.shared.resolveRepairEdit(path: filePath, repairId: repairId)
        }

        guard let edit else {
            if let repairId = action.repairId {
                editorSubviewsLogger.info("Repair \(repairId, privacy: .public) produced no edit; nothing to apply")
            }
            await MainActor.run { onDismiss() }
            return
        }

        applyWorkspaceEditToDisk(edit)
        await MainActor.run { onDismiss() }
    }

    /// Write a resolved `WorkspaceEdit` to disk, one file at a time. Position
    /// math is delegated to the shared `LSPWorkspaceEditApplier` so multi-file
    /// repairs apply with the same UTF-16 semantics as rename and quick-fixes.
    private func applyWorkspaceEditToDisk(_ edit: LSPWorkspaceEdit) {
        for (uri, textEdits) in edit.changes {
            let path = LSPFileURI.filePath(from: uri)
            guard let data = FileManager.default.contents(atPath: path),
                  let content = String(data: data, encoding: .utf8) else { continue }
            let edited = LSPWorkspaceEditApplier.apply(textEdits, to: content)
            do {
                try ProjectFile.write(edited, to: path, by: .person())
            } catch {
                editorSubviewsLogger.error("Failed to apply code action to \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Repair Preview

/// Identifiable wrapper so `.sheet(item:)` can drive the preview sheet
/// without forcing `LSPCodeAction` to conform to `Identifiable`.
struct CodeActionPreviewItem: Identifiable {
    let id = UUID()
    let action: LSPCodeAction
    /// Edit fetched via `harn.applyRepair` for actions that ship without an
    /// inline `edit`, so the sheet can preview the real diff. `nil` when the
    /// action already carries its edit (or resolution failed).
    var resolvedEdit: LSPWorkspaceEdit?

    init(action: LSPCodeAction, resolvedEdit: LSPWorkspaceEdit? = nil) {
        self.action = action
        self.resolvedEdit = resolvedEdit
    }
}

/// Confirmation sheet shown before applying a non-`behavior-preserving`
/// repair. Renders the safety class prominently and walks through every
/// text edit the LSP server proposes.
struct HarnRepairPreviewSheet: View {
    let action: LSPCodeAction
    /// Edit resolved via `harn.applyRepair` when the action has no inline
    /// `edit`. Preferred over `action.edit` so the diff reflects what apply
    /// will actually write.
    var resolvedEdit: LSPWorkspaceEdit?
    let onConfirm: () -> Void
    let onCancel: () -> Void

    private var previewEdit: LSPWorkspaceEdit? { resolvedEdit ?? action.edit }

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.burin(BurinFontSize.subheadline))
                    .foregroundColor(BurinColors.accent)
                Text("Review repair")
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                Spacer()
                if let safety = action.safety {
                    HarnSafetyChip(safety: safety)
                }
            }

            if let code = action.diagnosticCode {
                HarnDiagnosticCodeChip(code: code)
            }

            Text(action.title)
                .font(.burin(BurinFontSize.body))
                .fixedSize(horizontal: false, vertical: true)

            if let repairId = action.repairId {
                Text("Repair: \(repairId)")
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            if let edit = previewEdit {
                Divider()
                editsSummary(edit)
            } else {
                Text("No inline preview available — this repair will be requested from the server.")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }

            Divider()

            HStack {
                if action.safety?.isDestructive == true {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text("Destructive change")
                            .font(.burin(BurinFontSize.label, weight: .medium))
                            .foregroundColor(.orange)
                    }
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Apply", action: onConfirm)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.burinPrimary)
            }
        }
        .padding(BurinSpacing.md)
        .frame(minWidth: 460, idealWidth: 540, maxWidth: 720)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func editsSummary(_ edit: LSPWorkspaceEdit) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(edit.changes.keys.sorted(), id: \.self) { uri in
                    let path = LSPFileURI.filePath(from: uri)
                    let textEdits = edit.changes[uri] ?? []
                    VStack(alignment: .leading, spacing: 2) {
                        Text((path as NSString).lastPathComponent)
                            .font(.burin(BurinFontSize.label, weight: .semibold, design: .monospaced))
                            .foregroundColor(.primary)
                        ForEach(Array(textEdits.enumerated()), id: \.offset) { _, textEdit in
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Ln \(textEdit.range.start.line + 1)")
                                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                                    .foregroundColor(.secondary)
                                Text(textEdit.newText.isEmpty ? "(delete)" : textEdit.newText)
                                    .font(.burin(BurinFontSize.label, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .padding(4)
                                    .background(Color.green.opacity(0.08))
                                    .continuousCornerRadius(BurinCornerRadius.xs)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxHeight: 240)
    }
}

// MARK: - Inline Hunk Action Bar

/// A floating bar shown above each changed hunk in the editor.
/// Provides per-hunk accept/reject buttons with addition/deletion counts.
struct InlineHunkActionBar: View {
    let additions: Int
    let deletions: Int
    let onAccept: () -> Void
    let onReject: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            // Stats
            HStack(spacing: 3) {
                if additions > 0 {
                    Text("+\(additions)")
                        .font(.burin(BurinFontSize.caption, weight: .bold, design: .monospaced))
                        .foregroundColor(BurinColors.diffAddedStrong)
                }
                if deletions > 0 {
                    Text("-\(deletions)")
                        .font(.burin(BurinFontSize.caption, weight: .bold, design: .monospaced))
                        .foregroundColor(BurinColors.diffRemovedStrong)
                }
            }

            Button(action: onReject) {
                Image(systemName: "xmark")
                    .font(.burin(BurinFontSize.micro, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 16, height: 16)
                    .background(BurinColors.diffRejectFill)
                    .continuousCornerRadius(BurinCornerRadius.xs)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.Diagnostics.rejectChange)
            .accessibilityLabel(L10n.Diagnostics.rejectChange)
            .accessibilityHint("Reject this suggested hunk")

            Button(action: onAccept) {
                Image(systemName: "checkmark")
                    .font(.burin(BurinFontSize.micro, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 16, height: 16)
                    .background(BurinColors.accent)
                    .continuousCornerRadius(BurinCornerRadius.xs)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.Diagnostics.acceptChange)
            .accessibilityLabel(L10n.Diagnostics.acceptChange)
            .accessibilityHint("Accept this suggested hunk")
        }
        .padding(.horizontal, BurinSpacing.xsm)
        .padding(.vertical, BurinSpacing.xxs)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.95))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(BurinColors.accent.opacity(0.3), lineWidth: 0.5)
        )
    }
}
