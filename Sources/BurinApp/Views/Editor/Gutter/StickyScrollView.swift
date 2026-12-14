//
//  StickyScrollView.swift
//  burin
//
//  Renders pinned scope headers (class, function, struct, etc.) at the top
//  of the editor as the user scrolls past them. Clicking a header scrolls
//  to that line.
//

import SwiftUI

struct StickyScrollView: View {
    let headers: [StickyScrollHeader]
    let colors: ThemeColors
    let filePath: String

    var body: some View {
        if !headers.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(headers) { header in
                    stickyLine(header)
                }
                // Bottom border
                Rectangle()
                    .fill(colors.editorLineNumber.opacity(0.3))
                    .frame(height: 1)
            }
            .background(colors.editorBackground.opacity(0.95))
        }
    }

    private func stickyLine(_ header: StickyScrollHeader) -> some View {
        HStack(spacing: 0) {
            Text(header.text)
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .foregroundColor(colorForKind(header.kind))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            NotificationCenter.default.post(
                name: .editorScrollToLine,
                object: nil,
                userInfo: ["line": header.line, "filePath": filePath]
            )
        }
        .help("Go to line \(header.line)")
        .accessibilityLabel("Go to line \(header.line)")
    }

    private func colorForKind(_ kind: String) -> Color {
        switch kind {
        case "class", "struct", "interface", "trait", "enum", "type", "impl", "object":
            return colors.syntaxType
        case "function", "method":
            return colors.syntaxFunction
        default:
            return colors.editorForeground
        }
    }
}
