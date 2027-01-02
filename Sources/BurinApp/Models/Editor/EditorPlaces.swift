//
//  EditorPlaces.swift
//  burin
//
//  Where a file's editors were in it, so that a tab comes back as it was left.
//

import Foundation

/// The selections, scroll position and folds of one editor.
struct EditorPlace {
    struct Fold {
        var range: FoldRange
        /// The characters it hides.
        var hidden: NSRange
    }

    /// The text all positions here count in.
    var text: String
    var selections: [NSRange]
    /// The first character of the top row on screen and how far that row is
    /// scrolled past the edge. Nil at the very top of the file.
    var top: (character: Int, offset: CGFloat)?
    var folds: [Fold]

    /// The same place once the file's text has become `newText`.
    func moved(to newText: String) -> EditorPlace {
        guard !text.isSameText(as: newText) else { return self }
        let changes = TextMerge.replacements(from: text, to: newText)
        let old = text as NSString, new = newText as NSString
        func moved(_ range: NSRange) -> NSRange { changes.reversed().reduce(range) { $0.moved(by: $1) } }
        return EditorPlace(
            text: newText,
            selections: selections.map(moved),
            top: top.map { (moved(NSRange(location: $0.character, length: 0)).location, $0.offset) },
            folds: folds.compactMap { $0.moved(by: changes, from: old, to: new) }
        )
    }
}

private extension EditorPlace.Fold {
    /// Nil if a change crosses the edge of what it hides, or if another line now
    /// stands above that: it can begin a different block.
    func moved(by changes: [TextReplacement], from old: NSString, to new: NSString) -> Self? {
        var start = (line: range.startLine, character: hidden.location)
        var size = (lines: range.endLine - range.startLine, characters: hidden.length)
        for change in changes {
            let lines = change.text.utf8.count { $0 == 0x0A } - old.substring(with: change.range).utf8.count { $0 == 0x0A }
            let characters = change.text.utf16.count - change.range.length
            if change.range.location >= hidden.location, NSMaxRange(change.range) <= NSMaxRange(hidden) {
                size = (size.lines + lines, size.characters + characters)
            } else if NSMaxRange(change.range) <= hidden.location {
                start = (start.line + lines, start.character + characters)
            } else if change.range.location < NSMaxRange(hidden) {
                return nil
            }
        }
        func lineAbove(_ character: Int, in text: NSString) -> String {
            text.substring(with: text.lineRange(for: NSRange(location: character - 1, length: 0)))
        }
        guard size.characters > 0, start.character > 0,
              lineAbove(start.character, in: new) == lineAbove(hidden.location, in: old) else { return nil }
        return Self(
            range: FoldRange(startLine: start.line, endLine: start.line + size.lines, kind: range.kind),
            hidden: NSRange(location: start.character, length: size.characters)
        )
    }
}

/// One file's places, one for each pane that has shown it.
@MainActor
final class EditorPlaces {
    private struct Editor { weak var view: NativeEditorTextView? }

    private var editors: [PaneID: Editor] = [:]
    private var left: [PaneID: EditorPlace] = [:]
    private var lastLeft: PaneID?

    /// Where a new editor begins: where the pane was, else where the pane it was
    /// split from is, else where the file was last left.
    func place(in pane: EditorPane, for text: String) -> EditorPlace? {
        for id in [pane.id, pane.splitFrom, lastLeft].compactMap({ $0 }) {
            // A split makes the new views before the old ones go.
            if let place = editors[id]?.view?.place { return place.moved(to: text) }
            guard let place = left[id]?.moved(to: text) else { continue }
            left[id] = place
            return place
        }
        return nil
    }

    func didOpen(_ view: NativeEditorTextView, in pane: EditorPane) {
        editors[pane.id] = Editor(view: view)
    }

    func willClose(_ view: NativeEditorTextView, in pane: EditorPane) {
        // By then the pane can have a newer editor.
        guard editors[pane.id]?.view === view, let place = view.place else { return }
        editors[pane.id] = nil
        // So that all of them share one copy of the text.
        for (id, other) in left where id != pane.id { left[id] = other.moved(to: place.text) }
        left[pane.id] = place
        lastLeft = pane.id
    }
}

/// A pane, as its editors need to know it.
struct EditorPane: Hashable {
    let id: PaneID
    var splitFrom: PaneID?
}
