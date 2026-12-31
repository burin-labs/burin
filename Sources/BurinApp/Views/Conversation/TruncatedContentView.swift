//
//  TruncatedContentView.swift
//  burin
//
//  Smart truncation for long chat messages. Shows first 20 + last 20 lines
//  with an expandable "Show N more lines" pill for messages over 500 lines.
//  Never truncates mid-line.
//

import SwiftUI

struct TruncatedContentView: View {
    let text: String
    let isStreaming: Bool

    @State private var isExpanded = false

    private let headLineCount = 20
    private let tailLineCount = 20
    private let lineThreshold = 500

    var body: some View {
        let lines = text.components(separatedBy: "\n")

        if isStreaming || lines.count <= lineThreshold || isExpanded {
            fullContent
        } else {
            truncatedContent(lines: lines)
        }
    }

    private var fullContent: some View {
        let blocks = ChatContentBlockParser.parse(text + (isStreaming ? "\u{2588}" : ""))
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                ContentBlockRendererView(block: block, isStreaming: isStreaming && index == blocks.count - 1)
            }
        }
    }

    private func truncatedContent(lines: [String]) -> some View {
        // Find safe split points that don't break code fences
        let headEnd = safeSplitPoint(lines: lines, targetLine: headLineCount, direction: .forward)
        let tailStart = safeSplitPoint(lines: lines, targetLine: lines.count - tailLineCount, direction: .backward)
        let omittedCount = tailStart - headEnd

        let headText = lines[0..<headEnd].joined(separator: "\n")
        let tailText = lines[tailStart..<lines.count].joined(separator: "\n")

        let headBlocks = ChatContentBlockParser.parse(headText)
        let tailBlocks = ChatContentBlockParser.parse(tailText)

        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(headBlocks.enumerated()), id: \.offset) { _, block in
                ContentBlockRendererView(block: block, isStreaming: false)
            }

            Button(action: { withAnimation(BurinMotion.standard) { isExpanded = true } }, label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.down")
                        .font(.burin(BurinFontSize.micro))
                    Text("Show \(omittedCount) more lines")
                        .font(.burin(BurinFontSize.label, weight: .medium))
                }
                .foregroundColor(.gray.opacity(0.7))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(BurinColors.hoverFill)
                .continuousCornerRadius(BurinCornerRadius.sm)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel("Show omitted lines")
            .accessibilityHint("Expand the full message content")

            ForEach(Array(tailBlocks.enumerated()), id: \.offset) { _, block in
                ContentBlockRendererView(block: block, isStreaming: false)
            }
        }
    }

    // MARK: - Code fence boundary safety

    private enum SplitDirection { case forward, backward }

    /// Adjust a split point to avoid breaking inside a code fence.
    /// Counts ``` occurrences — if odd at the target line, we're inside a fence.
    private func safeSplitPoint(lines: [String], targetLine: Int, direction: SplitDirection) -> Int {
        let target = min(max(targetLine, 0), lines.count)
        var fenceCount = 0
        for i in 0..<target where lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            fenceCount += 1
        }
        // Even = outside fence, odd = inside fence
        if fenceCount % 2 == 0 { return target }

        // Inside a fence — extend to close it
        switch direction {
        case .forward:
            for i in target..<lines.count where lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                return i + 1
            }
        case .backward:
            for i in stride(from: target - 1, through: 0, by: -1)
                where lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                return i
            }
        }
        return target
    }
}
