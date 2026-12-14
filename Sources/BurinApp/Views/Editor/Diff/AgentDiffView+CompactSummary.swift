//
//  AgentDiffView+CompactSummary.swift
//  burin
//

import SwiftUI

// MARK: - AgentChangeSummaryView Actions & Fallback

extension AgentChangeSummaryView {

    // MARK: - Fallback

    var fallbackSummaryView: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.doc.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent)
                Text("Change Summary")
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(BurinColors.accent)
                Text(entry.toolInput ?? "")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Spacer()
            }
            if let result = entry.toolResult {
                Text(result)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(nil)
            }
        }
        .padding(8)
        .background(BurinColors.hoverFill)
        .continuousCornerRadius(BurinCornerRadius.md)
        .padding(.horizontal, 4)
    }

    func fileIcon(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "ts", "tsx", "js", "jsx": return "chevron.left.forwardslash.chevron.right"
        case "py": return "number"
        case "json": return "curlybraces"
        case "md": return "doc.richtext"
        default: return "doc.text"
        }
    }
}
