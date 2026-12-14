//
//  MentionAutocomplete+Subviews.swift
//  burin
//

import SwiftUI
import AppKit

// MARK: - Popup View

struct MentionPopupView: View {
    @ObservedObject var manager: MentionAutocompleteManager
    let onSelect: (Int) -> Void

    var body: some View {
        if manager.isVisible && !manager.results.isEmpty {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(manager.results.enumerated()), id: \.element.id) { index, result in
                                                                Button(action: { onSelect(index) }, label: {
                                    resultRow(result: result, isSelected: index == manager.selectedIndex)
                                })
                                .buttonStyle(.plain)
                                .plainButtonHover()
                                .id(result.id)

                                if index < manager.results.count - 1 {
                                    Divider()
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                    .onChange(of: manager.selectedIndex) {
                        if let id = manager.results[safe: manager.selectedIndex]?.id {
                            withAnimation(.easeOut(duration: 0.1)) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                    }
                }

                Divider()

                // Hint row
                HStack(spacing: 4) {
                    Text("Tab ↹").font(.burin(BurinFontSize.micro)).bold()
                    Text("to complete").font(.burin(BurinFontSize.micro))
                    Text("↑↓").font(.burin(BurinFontSize.micro)).bold()
                    Text("to navigate").font(.burin(BurinFontSize.micro))
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
            }
            .background(.ultraThinMaterial)
            .continuousCornerRadius(BurinCornerRadius.md)
            .shadow(color: .black.opacity(0.15), radius: 4, y: -2)
            .padding(.horizontal, 8)
        }
    }

    @ViewBuilder
    private func resultRow(result: MentionResult, isSelected: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: result.kind.icon)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(result.kind.accentColor)
                .frame(width: 14)

            highlightedText(
                result.displayName,
                matchedIndices: filenameMatchedIndices(result: result),
                font: .burin(BurinFontSize.body, design: .monospaced),
                baseColor: .primary
            )

            Spacer()

            Text(result.detail)
                .font(.burin(BurinFontSize.caption, design: .monospaced))
                .foregroundColor(.gray)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(isSelected ? BurinColors.accentOverlay : Color.clear)
        .contentShape(Rectangle())
    }

    /// Extract matched indices relative to the filename portion only.
    private func filenameMatchedIndices(result: MentionResult) -> [Int] {
        guard !result.matchedIndices.isEmpty else { return [] }
        let filenameLen = result.displayName.count
        if let root = WorkspaceSelection.shared.projectRoot,
           result.id.hasPrefix(root) {
            let relStart = result.id.index(result.id.startIndex,
                                            offsetBy: root.count + 1,
                                            limitedBy: result.id.endIndex) ?? result.id.endIndex
            let rel = String(result.id[relStart...])
            let offset = rel.count - filenameLen
            return result.matchedIndices
                .filter { $0 >= offset }
                .map { $0 - offset }
        }

        return result.matchedIndices
    }

    /// Builds a Text view with matched characters highlighted.
    private func highlightedText(
        _ text: String,
        matchedIndices: [Int],
        font: Font,
        baseColor: Color
    ) -> Text {
        let chars = Array(text)
        let matchSet = Set(matchedIndices)
        return chars.enumerated().reduce(Text("")) { acc, pair in
            let (i, ch) = pair
            if matchSet.contains(i) {
                return acc + Text(String(ch))
                    .font(font)
                    .foregroundColor(.orange)
                    .bold()
            } else {
                return acc + Text(String(ch))
                    .font(font)
                    .foregroundColor(baseColor)
            }
        }
    }
}

// MARK: - Chips View

struct MentionChipsView: View {
    @ObservedObject var manager: MentionAutocompleteManager

    var body: some View {
        if !manager.attachedMentions.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(manager.attachedMentions) { mention in
                        HStack(spacing: 3) {
                            Image(systemName: mention.kind.icon)
                                .font(.burin(BurinFontSize.micro))
                            Text(mention.displayName)
                                .font(.burin(BurinFontSize.caption, design: .monospaced))
                                                        Button(action: { manager.removeAttachment(mention) }, label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 7))
                            })
                            .buttonStyle(.plain)
                            .plainButtonHover()
                            .accessibilityLabel("Remove attachment")
                            .accessibilityHint("Remove this attached mention from the prompt")
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(mention.kind.accentColor.opacity(0.1))
                        .continuousCornerRadius(BurinCornerRadius.sm)
                    }
                }
            }
            .padding(.horizontal, 10)
        }
    }

}

// MARK: - Array safe subscript

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
