//
//  ChatContentRenderer.swift
//  burin
//
//  Protocol-based rich content rendering system for chat messages.
//  Parses message text into typed content blocks and dispatches to
//  the appropriate renderer. Designed for extensibility — adding a new
//  renderer (LaTeX, PlantUML, D2, etc.) requires only a new ChatBlockType
//  case and a corresponding SwiftUI view.
//

import SwiftUI

// MARK: - Content Block Renderer View

/// Renders a single ChatContentBlock using the appropriate view.
struct ContentBlockRendererView: View {
    let block: any ChatContentBlock
    /// True only for the block still being written.
    let isStreaming: Bool

    var body: some View {
        switch block.blockType {
        case .text:
            MarkdownTextBlockView(text: block.rawContent, isStreaming: isStreaming)

        case .codeBlock(let language):
            CodeBlockView(language: language ?? "", code: block.rawContent, isStreaming: isStreaming)

        case .mermaidDiagram:
            MermaidRendererView(diagram: block.rawContent)

        case .image(let data):
            if let nsImage = NSImage(data: data) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 400, maxHeight: 300)
                    .continuousCornerRadius(BurinCornerRadius.md)
            }

        case .table:
            if let tableBlock = block as? TableBlock {
                TableBlockView(headers: tableBlock.headers, rows: tableBlock.rows)
            }

        case .section:
            if let sectionBlock = block as? SectionBlock {
                SectionBlockView(section: sectionBlock, isStreaming: isStreaming)
            }
        }
    }
}

enum ChatMarkdown {
    /// One paragraph or table cell, keeping single line breaks. Nil when it
    /// cannot be parsed.
    @MainActor
    static func parse(_ text: String) -> AttributedString? {
        ConversationRenderDiagnostics.record(.markdownParse)
        return try? AttributedString(
            markdown: text.replacingOccurrences(of: "\n", with: "  \n"),
            options: .init(
                interpretedSyntax: .full,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        )
    }
}

struct MarkdownTextBlockView: View {
    let text: String
    var isStreaming = false

    private var paragraphs: [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        return normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Each paragraph is parsed on its own, so while a reply grows only its
    /// last paragraph is new and the rest come from here.
    private static let memo = RenderMemo<String, AttributedString>()

    private static func rendered(_ paragraph: String) -> AttributedString {
        memo.value(for: paragraph, cost: paragraph.utf8.count) {
            ChatMarkdown.parse(paragraph).map(flattenedBlocks) ?? AttributedString(paragraph)
        }
    }

    /// `Text` draws inline styles but ignores block structure, so list items and
    /// headings parsed from one paragraph would run together with their markers
    /// dropped. Each block starts on its own line, and list items get their marker.
    static func flattenedBlocks(_ parsed: AttributedString) -> AttributedString {
        var result = AttributedString()
        var previous: PresentationIntent?
        for run in parsed.runs {
            let intent = run.presentationIntent
            if intent != previous {
                if previous != nil { result.append(AttributedString("\n")) }
                if let intent { result.append(AttributedString(listMarker(for: intent))) }
                previous = intent
            }
            var piece = AttributedString(parsed[run.range])
            if intent?.components.contains(where: { if case .header = $0.kind { true } else { false } }) == true {
                piece.inlinePresentationIntent = .stronglyEmphasized
            }
            result.append(piece)
        }
        return result
    }

    private static func listMarker(for intent: PresentationIntent) -> String {
        // Components run innermost first: the item, then its list, then outer lists.
        let lists = intent.components.filter {
            switch $0.kind {
            case .orderedList, .unorderedList: true
            default: false
            }
        }
        guard case let .listItem(ordinal)? = intent.components.first(where: {
            if case .listItem = $0.kind { true } else { false }
        })?.kind, let list = lists.first else { return "" }
        let indent = String(repeating: "    ", count: lists.count - 1)
        if case .orderedList = list.kind { return "\(indent)\(ordinal). " }
        return "\(indent)• "
    }

    /// One `Text` for the whole block, so a drag selects across paragraphs
    /// the way it does in any other Mac text view.
    private var joinedText: AttributedString {
        var joined = AttributedString()
        for (index, paragraph) in paragraphs.enumerated() {
            if index > 0 { joined.append(AttributedString("\n\n")) }
            joined.append(Self.rendered(paragraph))
        }
        return joined
    }

    var body: some View {
        Text(joinedText)
        .font(AgentTypography.font(11, minimum: 10))
        .lineSpacing(2)
        .textSelectionOnceWritten(isStreaming: isStreaming)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    /// Selectable text is laid out a second time for the selection. That is
    /// wasted on a block that changes many times a second, so the block still
    /// being written becomes selectable as soon as the next one starts.
    @ViewBuilder
    func textSelectionOnceWritten(isStreaming: Bool) -> some View {
        if isStreaming {
            textSelection(.disabled)
        } else {
            textSelection(.enabled)
        }
    }
}

// MARK: - Table Block View

struct TableBlockView: View {
    let headers: [String]
    let rows: [[String]]

    private static let memo = RenderMemo<String, AttributedString?>()

    private func inlineMarkdown(_ text: String, weight: Font.Weight = .regular) -> some View {
        let rendered = Self.memo.value(for: text, cost: text.utf8.count) { ChatMarkdown.parse(text) }

        return Group {
            if let rendered {
                Text(rendered)
            } else {
                Text(verbatim: text)
            }
        }
        .font(AgentTypography.font(11, weight: weight, minimum: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 0) {
                ForEach(headers.indices, id: \.self) { i in
                    inlineMarkdown(headers[i], weight: .semibold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    if i < headers.count - 1 {
                        Divider()
                    }
                }
            }
            .background(BurinColors.surfaceSubtle)

            Divider()

            // Data rows
            ForEach(rows.indices, id: \.self) { rowIdx in
                HStack(spacing: 0) {
                    let row = rows[rowIdx]
                    ForEach(0..<max(headers.count, row.count), id: \.self) { colIdx in
                        inlineMarkdown(colIdx < row.count ? row[colIdx] : "")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                        if colIdx < max(headers.count, row.count) - 1 {
                            Divider()
                        }
                    }
                }
                if rowIdx < rows.count - 1 {
                    Divider()
                }
            }
        }
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(BurinColors.surfaceSubtle, lineWidth: 0.5)
        )
    }
}
