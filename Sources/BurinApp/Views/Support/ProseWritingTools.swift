//
//  ProseWritingTools.swift
//  burin
//
//  Opt-in adoption of system Writing Tools (rewrite / proofread / summarize) on
//  prose text surfaces — commit messages, steering notes, free-form capture
//  fields (#1465). Gated on macOS 15.2 where Writing Tools shipped; a no-op
//  below that.
//
//  Code surfaces deliberately do NOT adopt this: `NativeCodeEditorView` sets
//  `writingToolsBehavior = .none`. Rewriting source is a non-goal.
//

import SwiftUI

extension View {
    /// Mark this view as a prose surface and enable system Writing Tools on it.
    @ViewBuilder
    func proseWritingTools() -> some View {
        if #available(macOS 15.2, *) {
            self.writingToolsBehavior(.complete)
        } else {
            self
        }
    }
}
