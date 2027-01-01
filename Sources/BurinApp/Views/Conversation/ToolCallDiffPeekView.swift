//
//  ToolCallDiffPeekView.swift
//  burin
//
//  Inline diff-peek for a transcript edit tool call. Mirrors the TUI's pinned
//  `/peek` (TUI #2699): when a row is peeked, the edit's unified diff renders
//  inline directly under the row, reusing the same syntax-aware structural
//  renderer the agent-edit review surface uses (`DiffSyntaxRenderer`, #2703).
//
//  Large diffs hand off to the editor file-open seam (`.openFileInEditor`) —
//  the IDE's parallel to the TUI's `/peek open` spill-to-`$PAGER` — instead of
//  rendering thousands of lines inline.
//
//  Render-only: this never mutates the edit or the transcript. The peeked
//  pin lives in `ToolCallExpansionStore` (BurinApp UI state).
//

import BurinCore
import SwiftUI

// MARK: - Peek content extraction

/// Old/new text + file path pulled from an edit tool call's arguments, ready to
/// feed the shared `DiffEngine`. Pure value type so it is cheap to recompute in
/// a view body.
struct ToolCallDiffPeek: Equatable {
    let filePath: String
    let oldText: String
    let newText: String

    /// Total diff lines (changes + context) the inline renderer would emit.
    var diffLineCount: Int {
        DiffEngine.diff(oldText: oldText, newText: newText, contextLines: 3)
            .reduce(0) { $0 + $1.lines.count }
    }

    /// Whether the edit actually changes anything to show.
    var hasChange: Bool { oldText != newText }

    /// Build a peek from a tool-call entry, or nil when the call is not a
    /// peekable file edit (no path, or no extractable old/new text). Keeps the
    /// key lookups permissive across the edit/write tool dialects:
    /// `old`/`old_string`/`target` for the removed side, `new`/`new_string`/
    /// `content` for the added side, and a whole-file `content` for writes.
    static func from(entry: ToolCallEntry) -> ToolCallDiffPeek? {
        guard let object = entry.rawInput?.objectValue else { return nil }
        guard let path = firstString(object, keys: ["path", "file", "file_path"]),
              !path.isEmpty else { return nil }

        let oldText = firstString(object, keys: ["old", "old_string", "old_str", "target"])
        let newText = firstString(object, keys: ["new", "new_string", "new_str"])
        let content = firstString(object, keys: ["content"])

        // Search/replace edit: explicit old + new spans.
        if let oldText, let newText {
            return ToolCallDiffPeek(filePath: path, oldText: oldText, newText: newText)
        }
        // Whole-file write/create: old side is empty, new side is the body.
        if let content {
            return ToolCallDiffPeek(filePath: path, oldText: "", newText: content)
        }
        // Pure-insertion edit (only a new span supplied).
        if let newText {
            return ToolCallDiffPeek(filePath: path, oldText: "", newText: newText)
        }
        return nil
    }

    private static func firstString(_ object: [String: ACPValue], keys: [String]) -> String? {
        for key in keys {
            if let value = object[key]?.stringValue, !value.isEmpty {
                return value
            }
        }
        return nil
    }
}

// MARK: - Peek view

/// Renders a pinned inline diff peek for an edit tool call. Small diffs render
/// inline via `DiffSyntaxRenderer`; large diffs show a hand-off button that
/// opens the file in the editor (the IDE's `/peek open` analogue).
struct ToolCallDiffPeekView: View {
    let peek: ToolCallDiffPeek
    let inlineLineBudget: Int
    @ObservedObject private var themeManager = ThemeManager.shared

    private var hunks: [DiffHunk] {
        DiffEngine.diff(oldText: peek.oldText, newText: peek.newText, contextLines: 3)
    }

    private var exceedsBudget: Bool {
        peek.diffLineCount > inlineLineBudget
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header

            if !peek.hasChange {
                Text("No change to preview")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            } else if exceedsBudget {
                largeDiffHandoff
            } else {
                inlineDiff
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Diff preview for \(fileName)")
    }

    private var fileName: String {
        URL(fileURLWithPath: peek.filePath).lastPathComponent
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "plus.forwardslash.minus")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
            Text(fileName)
                .font(AgentTypography.font(10, weight: .medium, minimum: 9).monospaced())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
    }

    private var inlineDiff: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(hunks) { hunk in
                let rendered = DiffSyntaxRenderer.attributedLines(
                    for: hunk,
                    filePath: peek.filePath,
                    fontSize: BurinFontSize.label,
                    colors: themeManager.colors,
                    tint: lineTextColor
                )
                ForEach(Array(hunk.lines.enumerated()), id: \.element.id) { index, line in
                    peekLineView(line, text: rendered[index])
                }
            }
        }
        .textSelection(.enabled)
    }

    private var largeDiffHandoff: some View {
        HStack(spacing: 6) {
            Text("\(peek.diffLineCount)-line diff is too large to preview inline")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
            Spacer()
            Button {
                NotificationCenter.default.post(
                    name: .openFileInEditor,
                    object: nil,
                    userInfo: ["filePath": peek.filePath, Notification.isFromPerson: true]
                )
            } label: {
                Label("Open in editor", systemImage: "arrow.up.right.square")
                    .font(AgentTypography.font(10, minimum: 9))
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Open the file in the editor to review the full diff")
            .accessibilityLabel("Open \(fileName) in editor")
        }
    }

    // MARK: - Per-line rendering

    private func peekLineView(_ line: DiffLine, text: AttributedString) -> some View {
        HStack(spacing: 0) {
            Text(linePrefix(line.type))
                .font(.burin(BurinFontSize.label, weight: .bold, design: .monospaced))
                .foregroundColor(linePrefixColor(line.type))
                .frame(width: 12)
            Text(text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .background(lineBackground(line.type))
    }

    private func linePrefix(_ type: DiffLineType) -> String {
        switch type {
        case .addition: return "+"
        case .deletion: return "-"
        case .context: return " "
        }
    }

    private func linePrefixColor(_ type: DiffLineType) -> Color {
        switch type {
        case .addition: return .green
        case .deletion: return .red
        case .context: return .secondary.opacity(0.4)
        }
    }

    private func lineTextColor(_ type: DiffLineType) -> Color {
        switch type {
        case .addition: return .green
        case .deletion: return .red
        case .context: return .secondary
        }
    }

    private func lineBackground(_ type: DiffLineType) -> Color {
        switch type {
        case .addition: return .green.opacity(0.08)
        case .deletion: return .red.opacity(0.08)
        case .context: return .clear
        }
    }
}
