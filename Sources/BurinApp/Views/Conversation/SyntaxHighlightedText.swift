//
//  SyntaxHighlightedText.swift
//  burin
//

import SwiftUI

/// Renders code content with syntax highlighting using the MultiLanguageHighlighter.
/// Includes line numbers in a gutter.
struct SyntaxHighlightedText: View {
    let content: String
    let language: String
    @ObservedObject private var themeManager = ThemeManager.shared

    private struct MemoKey: Hashable {
        let content: String
        let language: String
        let palette: [Color]
    }

    private static let memo = RenderMemo<MemoKey, AttributedString>()
    private static let highlighter = MultiLanguageHighlighter()

    private var highlighted: AttributedString {
        let colors = themeManager.colors
        let key = MemoKey(content: content, language: language, palette: [
            colors.syntaxKeyword, colors.syntaxType, colors.syntaxFunction, colors.syntaxNumber,
            colors.syntaxString, colors.syntaxComment, colors.editorForeground
        ])
        return Self.memo.value(for: key, cost: content.utf8.count) {
            ConversationRenderDiagnostics.record(.highlight)
            return AttributedString(Self.highlighter.getAttributedString(
                for: content,
                language: language,
                colors: colors,
                fontSize: 11.0
            ))
        }
    }

    var body: some View {
        let lines = content.components(separatedBy: "\n")
        let lineNumWidth = String(lines.count).count

        HStack(alignment: .top, spacing: 0) {
            // Line number gutter
            VStack(alignment: .trailing, spacing: 0) {
                ForEach(1...max(1, lines.count), id: \.self) { num in
                    Text("\(num)")
                        .font(AgentTypography.font(BurinFontSize.caption))
                        .foregroundColor(.gray.opacity(0.35))
                        .frame(width: CGFloat(lineNumWidth * 8 + 12), alignment: .trailing)
                        .frame(height: 15)
                }
            }
            .padding(.trailing, 6)

            // Syntax highlighted content
            Text(highlighted)
                .font(AgentTypography.font(BurinFontSize.label))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }
}
