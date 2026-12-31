import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// What a keystroke hands from the text view to the document.
@MainActor
final class EditorTextBoundaryTests: XCTestCase {
    /// Everything downstream of a keystroke (line count, unsaved state,
    /// conflict markers, language server) walks this string. Left as the text
    /// view's bridged object, those walks cost 13 ms at 1,500 lines.
    func testTypedTextReachesTheDocumentAsANativeString() {
        var received = ""
        let binding = Binding(get: { received }, set: { received = $0 })
        let coordinator = NativeCodeEditorView.Coordinator(text: binding, gutterData: GutterData())
        let textView = NativeEditorTextView(usingTextLayoutManager: false)
        textView.isRichText = false
        textView.string = "let a = \"e\u{301} 👩‍👩‍👧\"\r\nlet b = 2\r\n"
        textView.editorCoordinator = coordinator
        textView.delegate = coordinator
        coordinator.textView = textView

        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.insertText("é", replacementRange: NSRange(location: NSNotFound, length: 0))

        XCTAssertNotNil(received.utf8.withContiguousStorageIfAvailable { $0.count })
        XCTAssertEqual(Array(received.utf16), Array("élet a = \"e\u{301} 👩‍👩‍👧\"\r\nlet b = 2\r\n".utf16))
    }
}
