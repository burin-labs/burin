//
//  CodeBlockView.swift
//  burin
//
//  Syntax-highlighted code block for chat messages with language label,
//  copy button, and optional line numbers. Uses MultiLanguageHighlighter
//  for token-based coloring when available.
//

import SwiftUI
import AppKit

// MARK: - Code Block View

struct CodeBlockView: View {
    let language: String
    let code: String
    var isStreaming = false
    @State private var isCopied = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.codeDestination) private var codeDestination

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header with language label, copy button, and apply button
            HStack {
                Text(displayLanguage)
                    .font(.burin(BurinFontSize.caption, weight: .medium, design: .monospaced))
                    .foregroundColor(.gray)
                Spacer()
                if let codeDestination { ApplyCodeMenu(code: code, language: language, destination: codeDestination) }
                Button(action: copyCode) {
                    HStack(spacing: 3) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.burin(BurinFontSize.caption))
                        Text(isCopied ? "Copied" : "Copy")
                            .font(.burin(BurinFontSize.caption, design: .monospaced))
                    }
                    .foregroundColor(isCopied ? .green : .gray)
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(L10n.Accessibility.copyCode)
            }
            .padding(.horizontal, BurinSpacing.sm)
            .padding(.vertical, BurinSpacing.xs)
            .background(BurinColors.surfaceSubtle)

            // Syntax-highlighted code content
            ScrollView(.horizontal, showsIndicators: false) {
                HighlightedCodeText(code: code, language: language, colorScheme: colorScheme, isStreaming: isStreaming)
                    .padding(BurinSpacing.sm)
            }
        }
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(BurinColors.surfaceSubtle, lineWidth: 0.5)
        )
    }

    private var displayLanguage: String {
        language.isEmpty ? "code" : language.lowercased()
    }

    private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        isCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { isCopied = false }
    }
}

// MARK: - Apply Menu

/// A view of its own, so that only the menu is drawn again when the selection
/// in the editor comes or goes.
private struct ApplyCodeMenu: View {
    let code: String
    let language: String
    @ObservedObject var destination: CodeDestination
    @State private var isApplied = false

    var body: some View {
        Menu {
            Button {
                showApplied(destination.replaceSelection(with: trimmedCode))
            } label: {
                Label("Replace Selection", systemImage: "arrow.left.arrow.right")
            }
            .disabled(!destination.canReplace)

            Button {
                showApplied(destination.insert(trimmedCode))
            } label: {
                Label("Insert at Cursor", systemImage: "text.insert")
            }
            .disabled(!destination.canInsert)

            Divider()

            Button {
                destination.newFiles.send((trimmedCode, language))
                showApplied(true)
            } label: {
                Label("Create New File", systemImage: "doc.badge.plus")
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: isApplied ? "checkmark" : "square.and.arrow.down")
                    .font(.burin(BurinFontSize.caption))
                Text(isApplied ? "Applied" : "Apply")
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
            }
            .foregroundColor(isApplied ? .green : .gray)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(L10n.Accessibility.applyCode)
    }

    private var trimmedCode: String { code.trimmingCharacters(in: .newlines) }

    private func showApplied(_ wasApplied: Bool) {
        guard wasApplied else { return }
        isApplied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { isApplied = false }
    }
}

// MARK: - Highlighted Code Text

/// Renders code with syntax highlighting using MultiLanguageHighlighter.
/// Falls back to plain monospace text if no highlighter is available.
private struct HighlightedCodeText: View {
    let code: String
    let language: String
    let colorScheme: ColorScheme
    let isStreaming: Bool

    private struct MemoKey: Hashable {
        let code: String
        let language: String
        let isDark: Bool
    }

    private static let memo = RenderMemo<MemoKey, AttributedString>()
    private static let highlighter = MultiLanguageHighlighter()

    var body: some View {
        let key = MemoKey(code: code, language: language, isDark: isDark)
        Text(Self.memo.value(for: key, cost: code.utf8.count, compute: highlightedString))
            .font(.burin(BurinFontSize.body, design: .monospaced))
            .textSelectionOnceWritten(isStreaming: isStreaming)
    }

    private func highlightedString() -> AttributedString {
        ConversationRenderDiagnostics.record(.highlight)
        let tokens = Self.highlighter.highlightCode(code, language: language)

        var result = AttributedString()
        for (text, tokenType) in tokens {
            var segment = AttributedString(text)
            segment.foregroundColor = swiftUIColor(for: tokenType)
            result.append(segment)
        }
        return result
    }

    private var isDark: Bool { colorScheme == .dark }

    private func swiftUIColor(for tokenType: TokenType) -> Color {
        isDark ? tokenDarkColor(tokenType) : tokenLightColor(tokenType)
    }

    private func tokenDarkColor(_ t: TokenType) -> Color {
        switch t {
        case .keyword:     return Color(red: 0.78, green: 0.46, blue: 0.86)
        case .string:      return Color(red: 0.89, green: 0.55, blue: 0.33)
        case .comment:     return Color(red: 0.45, green: 0.55, blue: 0.45)
        case .number, .constant: return Color(red: 0.82, green: 0.77, blue: 0.45)
        case .type:        return Color(red: 0.40, green: 0.72, blue: 0.82)
        case .function:    return Color(red: 0.40, green: 0.60, blue: 0.90)
        case .variable, .text: return Color(red: 0.90, green: 0.90, blue: 0.90)
        case .operator:    return Color(red: 0.75, green: 0.75, blue: 0.75)
        case .punctuation: return Color(red: 0.70, green: 0.70, blue: 0.70)
        }
    }

    private func tokenLightColor(_ t: TokenType) -> Color {
        switch t {
        case .keyword:     return Color(red: 0.55, green: 0.0, blue: 0.55)
        case .string:      return Color(red: 0.77, green: 0.25, blue: 0.0)
        case .comment:     return Color(red: 0.35, green: 0.50, blue: 0.35)
        case .number, .constant: return Color(red: 0.10, green: 0.10, blue: 0.80)
        case .type:        return Color(red: 0.0, green: 0.45, blue: 0.65)
        case .function:    return Color(red: 0.15, green: 0.30, blue: 0.70)
        case .variable, .text: return Color(red: 0.15, green: 0.15, blue: 0.15)
        case .operator:    return Color(red: 0.30, green: 0.30, blue: 0.30)
        case .punctuation: return Color(red: 0.35, green: 0.35, blue: 0.35)
        }
    }
}
