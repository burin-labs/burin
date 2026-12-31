//
//  ConversationRenderDiagnostics.swift
//  burin
//
//  Counts how often each part of the assistant pane evaluates, so tests can
//  assert that streaming and typing touch only the parts that changed.
//

import SwiftUI

@MainActor
enum ConversationRenderDiagnostics {
    enum Site: String, CaseIterable {
        /// The whole assistant pane, including its header and composer.
        case panel
        /// The timeline: merging, grouping, and row construction.
        case transcript
        /// One chat message row.
        case messageRow
        /// One markdown paragraph or table cell converted for display.
        case markdownParse
        /// One code block run through the syntax highlighter.
        case highlight
    }

    private static var counts: [Site: Int] = [:]

    static func record(_ site: Site) {
        counts[site, default: 0] += 1
    }

    static func count(_ site: Site) -> Int {
        counts[site, default: 0]
    }

    static func reset() {
        counts = [:]
    }
}

extension View {
    /// Counts each evaluation of the body that applies it.
    @MainActor
    func countingEvaluations(_ site: ConversationRenderDiagnostics.Site) -> Self {
        ConversationRenderDiagnostics.record(site)
        return self
    }
}
