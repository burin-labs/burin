//
//  EditorGutterSupport.swift
//  burin
//
//  Shared gutter/editor support types used by both the native editor and any
//  remaining legacy editor sources still compiled during the transition.
//

import SwiftUI

struct GutterLineInfo: Identifiable, Equatable {
    let id: Int
    let yOffset: CGFloat
    let height: CGFloat
    let isCurrent: Bool
}

enum DiffLineHighlight: Equatable {
    case added
    case deleted
}

final class GutterData: ObservableObject {
    @Published var lines: [GutterLineInfo] = []
    var diagnosticMarks: [Int: DiagnosticGutterMark] = [:]
    var gitLineStatus: [Int: GitLineStatus] = [:]
    var foldableLines: Set<Int> = []
    var foldedLines: Set<Int> = []
    var testLines: [Int: TestItem] = [:]
    var diffHighlightLines: [Int: DiffLineHighlight] = [:]
}
