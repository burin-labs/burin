//
//  GitDiffView.swift
//  burin
//
//  Side-by-side git diff viewer showing changes compared to the last commit.
//

import SwiftUI

// MARK: - Side-by-Side Diff Line Model

struct SideBySideLine: Identifiable {
    let id = UUID()
    let leftLineNumber: Int?
    let leftText: String?
    let leftType: SideBySideLineType
    let rightLineNumber: Int?
    let rightText: String?
    let rightType: SideBySideLineType
}

enum SideBySideLineType {
    case unchanged
    case added
    case deleted
    case modified
    case empty // placeholder on opposite side
}
