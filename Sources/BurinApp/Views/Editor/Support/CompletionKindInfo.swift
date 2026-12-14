//
//  CompletionKindInfo.swift
//  burin
//
//  Shared presentation metadata for LSP completion kinds.
//

import SwiftUI

enum CompletionKindInfo {
    private static let iconMap: [Int: String] = [
        1: "doc.text", 2: "m.square", 3: "f.cursive", 4: "wrench",
        5: "rectangle", 6: "v.square", 7: "c.square", 8: "i.square",
        9: "shippingbox", 10: "p.square", 11: "u.square", 12: "number",
        13: "e.square", 14: "key", 15: "doc.text", 16: "paintpalette",
        17: "doc", 18: "arrow.right.circle", 19: "folder", 20: "e.square",
        21: "number", 22: "s.square", 23: "bolt", 24: "plus.minus",
        25: "t.square"
    ]

    private static let labelMap: [Int: String] = [
        1: "text", 2: "method", 3: "func", 4: "init", 5: "field",
        6: "var", 7: "class", 8: "interface", 9: "module", 10: "property",
        13: "enum", 14: "keyword", 15: "snippet", 20: "case",
        21: "const", 22: "struct"
    ]

    static func icon(for kind: Int?) -> String {
        guard let kind else { return "questionmark.circle" }
        return iconMap[kind] ?? "circle"
    }

    static func color(for kind: Int?) -> Color {
        guard let kind else { return .gray }
        switch kind {
        case 2, 3, 4: return BurinColors.accent
        case 5, 6, 10: return BurinColors.info
        case 7, 22: return .orange
        case 8: return .cyan
        case 13, 20: return .green
        case 14: return .red
        case 15: return .yellow
        default: return .gray
        }
    }

    static func label(for kind: Int?) -> String {
        guard let kind else { return "" }
        return labelMap[kind] ?? ""
    }
}
