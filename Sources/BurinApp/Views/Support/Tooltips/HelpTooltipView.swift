//
//  HelpTooltipView.swift
//  burin
//
//  Reusable tooltip component with expandable detail popover.
//

import SwiftUI

struct HelpTooltipView: View {
    let shortText: String
    let longText: String?
    let whenToUse: String?
    let docsURL: String?

    @State private var isExpanded = false

    var body: some View {
        Button {
            isExpanded.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(BurinColors.info.opacity(0.7))
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(shortText)
        .accessibilityLabel(shortText)
        .popover(isPresented: $isExpanded, arrowEdge: .trailing) {
            popoverContent
        }
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(shortText)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(BurinColors.accent)

            if let longText {
                Text(longText)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let whenToUse {
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "lightbulb")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.yellow)
                    Text(whenToUse)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
            }

            if let docsURL, let url = URL(string: docsURL) {
                Link(destination: url) {
                    HStack(spacing: 4) {
                        Image(systemName: "book")
                            .font(.burin(BurinFontSize.label))
                        Text("Documentation")
                            .font(.burin(BurinFontSize.label))
                    }
                    .foregroundColor(BurinColors.accent)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: 260)
    }
}
