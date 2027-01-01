//
//  EditorStateProvider.swift
//  burin
//
//  Singleton that collects live editor state for typed host capabilities.
//

import Foundation

@MainActor
final class EditorStateProvider: ObservableObject {
    static let shared = EditorStateProvider()

    /// Currently open file path
    var activeFilePath: String?

    /// All open tab paths (ordered)
    var openTabPaths: [String] = []

    /// Recently-activated file paths, most recent first. Used by the command
    /// palette to surface "bounce back" targets when the query is empty.
    private(set) var recentlyOpenedFiles: [String] = []
    private let recentlyOpenedLimit = 20

    /// Record that `path` just became the active file. Moves it to the front
    /// of `recentlyOpenedFiles` (deduped) and trims to the limit.
    func recordRecentlyOpened(_ path: String) {
        recentlyOpenedFiles.removeAll { $0 == path }
        recentlyOpenedFiles.insert(path, at: 0)
        if recentlyOpenedFiles.count > recentlyOpenedLimit {
            recentlyOpenedFiles.removeLast(recentlyOpenedFiles.count - recentlyOpenedLimit)
        }
    }

    /// Current cursor line
    var cursorLine: Int = 1

    /// Currently selected text in the editor (empty if no selection)
    var selectedText: String = ""

    /// All active editor selections for the current buffer. Agent-facing APIs
    /// still consume the primary selection so multi-caret edits never surprise
    /// code actions or prompt context assembly.
    var selections: [EditorSelection] = [EditorSelection(location: 0)]

    var primarySelection: EditorSelection {
        selections.first ?? EditorSelection(location: 0)
    }

    /// Project root path, set from ContentView when a project is opened
    var projectRoot: String = ""

    private init() {}
}
