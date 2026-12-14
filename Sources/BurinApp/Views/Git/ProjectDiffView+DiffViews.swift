//
//  ProjectDiffView+DiffViews.swift
//  burin
//

import SwiftUI

// MARK: - ProjectDiffView Diff Display Views

extension ProjectDiffView {

    // MARK: - Unified diff

    func unifiedDiffView(hunks: [DiffHunk]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(hunks) { hunk in
                    // Hunk header
                    HStack {
                        Text("@@ -\(hunk.oldStart) +\(hunk.newStart) @@")
                            .font(.burin(BurinFontSize.label, design: .monospaced))
                            .foregroundColor(BurinColors.accent)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .background(BurinColors.accent.opacity(0.05))

                    ForEach(hunk.lines) { line in
                        unifiedDiffLine(line)
                    }
                }
            }
        }
    }

    func unifiedDiffLine(_ line: DiffLine) -> some View {
        HStack(spacing: 0) {
            // Old line number
            Text(line.oldLineNumber.map { String($0) } ?? "")
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .foregroundColor(colors.editorLineNumber)
                .frame(width: 40, alignment: .trailing)

            // New line number
            Text(line.newLineNumber.map { String($0) } ?? "")
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .foregroundColor(colors.editorLineNumber)
                .frame(width: 40, alignment: .trailing)

            // Change indicator
            Text(line.type == .addition ? "+" : line.type == .deletion ? "-" : " ")
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .foregroundColor(lineColor(for: line.type))
                .frame(width: 16)

            // Content
            Text(line.text)
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .foregroundColor(colors.editorForeground)
                .lineLimit(1)
                .padding(.leading, 4)

            Spacer()
        }
        .frame(height: 18)
        .background(lineBackground(for: line.type))
    }

    // MARK: - Side-by-side diff

    func sideBySideDiffView(lines: [SideBySideLine]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(lines) { line in
                    HStack(spacing: 0) {
                        // Left side
                        HStack(spacing: 0) {
                            Text(line.leftLineNumber.map { String($0) } ?? "")
                                .font(.burin(BurinFontSize.label, design: .monospaced))
                                .foregroundColor(colors.editorLineNumber)
                                .frame(width: 40, alignment: .trailing)

                            Text(line.leftText ?? "")
                                .font(.burin(BurinFontSize.body, design: .monospaced))
                                .foregroundColor(colors.editorForeground)
                                .lineLimit(1)
                                .padding(.leading, 4)

                            Spacer()
                        }
                        .background(sbsBackground(for: line.leftType))

                        Divider().frame(width: 1)

                        // Right side
                        HStack(spacing: 0) {
                            Text(line.rightLineNumber.map { String($0) } ?? "")
                                .font(.burin(BurinFontSize.label, design: .monospaced))
                                .foregroundColor(colors.editorLineNumber)
                                .frame(width: 40, alignment: .trailing)

                            Text(line.rightText ?? "")
                                .font(.burin(BurinFontSize.body, design: .monospaced))
                                .foregroundColor(colors.editorForeground)
                                .lineLimit(1)
                                .padding(.leading, 4)

                            Spacer()
                        }
                        .background(sbsBackground(for: line.rightType))
                    }
                    .frame(height: 18)
                }
            }
        }
    }

    // MARK: - Color helpers

    func lineColor(for type: DiffLineType) -> Color {
        switch type {
        case .addition: return .green
        case .deletion: return .red
        case .context: return colors.editorLineNumber
        }
    }

    func lineBackground(for type: DiffLineType) -> Color {
        switch type {
        case .addition: return BurinColors.diffAdded
        case .deletion: return BurinColors.diffRemoved
        case .context: return Color.clear
        }
    }

    func sbsBackground(for type: SideBySideLineType) -> Color {
        switch type {
        case .added: return BurinColors.diffAdded
        case .deleted: return BurinColors.diffRemoved
        case .modified: return Color.orange.opacity(0.08)
        case .unchanged, .empty: return Color.clear
        }
    }
}

private struct HoverElevatedControlModifier: ViewModifier {
    @State private var isHovered = false
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Color.primary.opacity(isHovered ? 0.08 : 0.0001))
            )
            .shadow(color: .black.opacity(isHovered ? 0.18 : 0), radius: isHovered ? 8 : 0, y: isHovered ? 3 : 0)
            .animation(.easeOut(duration: 0.16), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

extension View {
    func hoverElevatedControl(cornerRadius: CGFloat = 8) -> some View {
        modifier(HoverElevatedControlModifier(cornerRadius: cornerRadius))
    }
}
