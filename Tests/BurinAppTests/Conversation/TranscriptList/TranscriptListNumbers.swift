import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// Scratch branch only.
@MainActor
final class TranscriptListNumbers: XCTestCase {
    /// Where Tab goes when it also stops at buttons.
    func testTabWithFullKeyboardAccess() {
        let chat = ListChat(count: 120)
        chat.fieldRows = Set((59...64).map { chat.entries[$0].id })
        let pane = ListPane(chat)
        pane.jump(to: pane.id(66))
        pane.wait()
        pane.jump(to: pane.id(61))
        pane.wait()
        pane.focusField(in: pane.id(61))
        var path = [pane.focus()]
        for back in Array(repeating: false, count: 14) + Array(repeating: true, count: 20) {
            pane.tab(back: back)
            pane.settle(2)
            path.append((back ? "<" : ">") + pane.focus())
        }
        FileHandle.standardError.write(Data("TAB access \(NSApp.isFullKeyboardAccessEnabled): \(path.joined(separator: " "))\n".utf8))
        pane.close()
    }
}

extension ListPane {
    /// What has the focus: its class, its row's number, and its top in the view.
    func focus() -> String {
        var view = window.firstResponder as? NSView
        if let editor = view as? NSTextView, let field = editor.delegate as? NSView { view = field }
        guard let view else { return "nothing" }
        let clip = scrollView.contentView
        let top = Int(view.convert(view.bounds, to: clip).minY - clip.bounds.minY)
        let row = focusedRow()?.id ?? rowID(of: view)
        let index = chat.entries.firstIndex { "entry-\($0.id.uuidString)" == row }.map(String.init) ?? "-"
        return "\(String(describing: type(of: view)).prefix(20))@\(index):\(top)"
    }

    private func rowID(of view: NSView) -> String {
        var pending = [view]
        while let next = pending.popLast() {
            if let marker = next as? RowMarker.Marker { return marker.id }
            pending.append(contentsOf: next.subviews)
        }
        return ""
    }
}
