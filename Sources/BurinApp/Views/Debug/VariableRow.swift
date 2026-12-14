//
//  VariableRow.swift
//  burin
//
//  One line in the Locals / Watch panels. Handles three layout modes:
//  inline (short value), collapsed long value (big hitbox reveals full
//  text), and expanded long value (multi-line scrollable block). Dict /
//  list rows make the whole row clickable to expand children, with the
//  familiar plain-button hover treatment used elsewhere in the IDE.
//

import SwiftUI
import LSPClient

struct VariableRow: View {
    let variable: DAPVariable
    let indent: Int
    let hasChildren: Bool
    let isChildrenExpanded: Bool
    let isLongValue: Bool
    let isValueExpanded: Bool
    let onToggleChildren: () -> Void
    let onToggleValue: () -> Void
    /// Called when the user commits an inline edit via Return. The
    /// returned `error` populates an inline diagnostic shown below
    /// the field so the user can fix a typo without losing the draft.
    /// When `nil`, the row renders without an edit affordance.
    let onCommitEdit: ((String) async -> String?)?

    @State private var isHovered = false
    @State private var isEditing = false
    @State private var editDraft: String = ""
    @State private var editError: String?

    /// Resolved once per render via the registry; nil means the row
    /// falls back to the default monospace value text. Cached through
    /// `var` + lazy assignment in `body` so the registry lookup cost
    /// doesn't repeat per rebuild.
    private var customRenderer: VariableRenderer? {
        VariableRendererRegistry.shared.first(matching: variable)
    }

    var body: some View {
        let inlinePreview = Self.oneLinePreview(variable.value)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            chevron

            Text(variable.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(BurinColors.accent)
                .lineLimit(1)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .help(variable.name)
                .layoutPriority(1)

            Text("=")
                .font(.system(size: 11))
                .foregroundColor(.secondary)

            if isEditing {
                inlineEditField
            } else if let renderer = customRenderer {
                // Type-keyed custom renderer (#98): Messages[], ToolCall,
                // Plan get bespoke inline displays that match their
                // semantics instead of a generic dict preview. The row
                // still expands the same way via chevron + onToggleChildren.
                renderer.body(for: variable)
            } else if isLongValue && !isValueExpanded {
                collapsedValue(preview: inlinePreview)
            } else if isLongValue {
                // Expanded long value rendered below the header line so
                // wide payloads never push the type label off the row.
                EmptyView()
            } else {
                Text(variable.value)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(variable.value)
                    .onTapGesture(count: 2) { startEditing() }
            }

            Spacer(minLength: 4)

            if let type = variable.type {
                Text(type)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.6))
                    .lineLimit(1)
            }
        }
        .padding(.leading, leadingPad)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(rowHighlight)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { handlePrimaryTap() }
        .overlay(alignment: .bottom) {
            if isLongValue && isValueExpanded {
                // The expanded block lives under the row so the chevron /
                // name / type header stays stable while the full value
                // (which can be thousands of chars) scrolls independently.
                // Placed via overlay-bottom so it inherits row spacing.
                EmptyView()
            }
        }
        // Ensure the expanded value block is actually rendered — overlay
        // would clash with the chevron hit target; use a trailing VStack.
        .modifier(ExpandedValueOverlay(
            visible: isLongValue && isValueExpanded,
            value: variable.value,
            indent: indent,
            onCollapse: onToggleValue
        ))
    }

    /// Inline TextField for editing a scalar local. Commits on Enter;
    /// Escape cancels. Follows Apple's behavior for inline edit rows in
    /// Finder / Xcode — focus snap, padding, no chrome when idle.
    private var inlineEditField: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                TextField("new value", text: $editDraft, onCommit: commitEdit)
                    .textFieldStyle(.burin)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(minWidth: 120)
                Button(action: commitEdit) {
                    Image(systemName: "return")
                        .font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .help("Apply (Return)")
                Button(action: cancelEdit) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .help("Cancel (Esc)")
            }
            if let error = editError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundColor(.red)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func startEditing() {
        guard onCommitEdit != nil else { return }
        editDraft = variable.value
        editError = nil
        isEditing = true
    }

    private func cancelEdit() {
        editDraft = ""
        editError = nil
        isEditing = false
    }

    private func commitEdit() {
        guard let handler = onCommitEdit else { return }
        let draft = editDraft
        Task {
            if let err = await handler(draft) {
                await MainActor.run { editError = err }
            } else {
                await MainActor.run { cancelEdit() }
            }
        }
    }

    private var chevron: some View {
        Group {
            if hasChildren {
                Image(systemName: isChildrenExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 12, height: 12)
            } else {
                Color.clear.frame(width: 12, height: 12)
            }
        }
    }

    private func collapsedValue(preview: String) -> some View {
        Button(action: onToggleValue) {
            HStack(spacing: 4) {
                Text(preview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.primary.opacity(0.07))
            )
        }
        .buttonStyle(.plain)
        .help("Expand — \(variable.value.count) characters")
    }

    private var rowHighlight: some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(Color.primary.opacity(hasChildren && isHovered ? 0.08 : 0.0001))
            .animation(.easeOut(duration: 0.12), value: isHovered)
    }

    private var leadingPad: CGFloat {
        CGFloat(indent) * 12
    }

    private func handlePrimaryTap() {
        if hasChildren {
            onToggleChildren()
        } else if isLongValue {
            onToggleValue()
        }
    }

    private static func oneLinePreview(_ value: String) -> String {
        if let firstLine = value.split(separator: "\n", maxSplits: 1).first {
            return String(firstLine)
        }
        return value
    }
}

/// Attaches an expanded-value block below the header row. Lives in a
/// modifier so `VariableRow.body` stays a single HStack — which keeps
/// `.contentShape(Rectangle())` covering the whole row instead of only
/// the header line.
private struct ExpandedValueOverlay: ViewModifier {
    let visible: Bool
    let value: String
    let indent: Int
    let onCollapse: () -> Void

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            content
            if visible {
                expandedBlock
            }
        }
    }

    private var expandedBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView {
                Text(value)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .foregroundColor(.primary.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(maxHeight: 220)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.4))
            )

            Button(action: onCollapse) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 9, weight: .medium))
                    Text("Collapse")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Collapse this value")
        }
        .padding(.leading, CGFloat(indent) * 12 + 18)
        .padding(.trailing, 6)
        .padding(.bottom, 4)
    }
}
