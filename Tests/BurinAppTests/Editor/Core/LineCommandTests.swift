import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// Moving and copying lines, above all at the end of a file.
@MainActor
final class LineCommandTests: XCTestCase {
    /// `|` is the caret, or both ends of the selection.
    func testLinesKeepTheirBreaks() {
        let coordinator = NativeCodeEditorView.Coordinator(text: .constant(""), gutterData: GutterData())
        typealias Command = (NSTextView) -> Void
        let up: Command = { coordinator.moveLines(direction: .up, in: $0) }
        let down: Command = { coordinator.moveLines(direction: .down, in: $0) }
        let duplicate: Command = { coordinator.duplicateLine(in: $0) }
        for (name, command, text, expected) in [
            ("down", down, "o|ne\ntwo\nthree\n", "two\no|ne\nthree\n"),
            ("down below the last", down, "o|ne\ntwo\n", "two\no|ne\n"),
            ("down below the last, no break at the end", down, "o|ne\ntwo", "two\no|ne"),
            ("down from the last", down, "one\nt|wo\n", "one\nt|wo\n"),
            ("up from the last", up, "one\nt|wo\n", "t|wo\none\n"),
            ("up from the last, no break at the end", up, "one\ntwo|", "two|\none"),
            ("up from the first", up, "o|ne\ntwo\n", "o|ne\ntwo\n"),
            ("two lines down", down, "o|ne\ntw|o\nthree\n", "three\no|ne\ntw|o\n"),
            ("whole lines down, no break at the end", down, "|one\n|two", "two\n|one|"),
            ("Windows line breaks", down, "o|ne\r\ntwo", "two\r\no|ne"),
            ("copy", duplicate, "o|ne\ntwo\n", "one\no|ne\ntwo\n"),
            ("copy the last", duplicate, "one\nt|wo\n", "one\ntwo\nt|wo\n"),
            ("copy the last from inside, no break at the end", duplicate, "one\nt|wo", "one\ntwo\nt|wo"),
            ("copy the last, no break at the end", duplicate, "one\ntwo|", "one\ntwo\ntwo|")
        ] as [(String, Command, String, String)] {
            let ends = text.utf16.enumerated().filter { $0.element == 0x7C }.map(\.offset)
            let textView = NSTextView()
            textView.string = text.replacingOccurrences(of: "|", with: "")
            textView.setSelectedRange(NSRange(location: ends[0], length: ends.count == 2 ? ends[1] - ends[0] - 1 : 0))
            command(textView)
            let selection = textView.selectedRange(), shown = NSMutableString(string: textView.string)
            if selection.length > 0 { shown.insert("|", at: NSMaxRange(selection)) }
            shown.insert("|", at: selection.location)
            XCTAssertEqual((shown as String).debugDescription, expected.debugDescription, name)
        }
    }
}
