//
//  ChatMarkdownView.swift
//  burin
//
//  Renders assistant chat messages using the modular content block system.
//  Parses message text into ChatContentBlocks (text, code, mermaid, table)
//  and renders each with the appropriate view from ChatContentRenderer.
//
//  The legacy ChatSegment/ChatMarkdownParser types and inline CodeBlockView/
//  MermaidView have been replaced by the protocol-based ChatContentBlock
//  system in ChatContentRenderer.swift, CodeBlockView.swift, and
//  MermaidRendererView.swift.
//

import SwiftUI

// MARK: - Chat Markdown View

struct ChatMarkdownView: View {
    let text: String
    let isStreaming: Bool

    var body: some View {
        TruncatedContentView(text: text, isStreaming: isStreaming)
    }
}
