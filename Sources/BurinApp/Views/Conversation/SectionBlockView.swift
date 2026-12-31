//
//  SectionBlockView.swift
//  burin
//
//  Renders a collapsible ## section in chat messages using DisclosureGroup.
//  Sections are expanded by default.
//

import SwiftUI

struct SectionBlockView: View {
    let section: SectionBlock
    let isStreaming: Bool
    @State private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(section.children.enumerated()), id: \.offset) { index, child in
                    ContentBlockRendererView(block: child, isStreaming: isStreaming && index == section.children.count - 1)
                }
            }
            .padding(.leading, 4)
        } label: {
            Text(section.title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold, design: .monospaced))
                .foregroundColor(.primary)
        }
    }
}
