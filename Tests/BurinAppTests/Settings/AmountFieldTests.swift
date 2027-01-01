import AcceptanceSupport
import AppKit
import SwiftUI
import XCTest
@testable import BurinApp
@testable import BurinCore

/// Tells when the row has taken in a key press.
private final class Keys: ObservableObject {
    @Published var pressed = 0
    /// The last key press SwiftUI has updated the row for.
    var drawn = 0
}

private struct Typed<Row: View>: View {
    @ObservedObject var keys: Keys
    let row: Row

    var body: some View { row.onChange(of: keys.pressed) { keys.drawn = keys.pressed } }
}

/// Types into the real rows, in a window that is never on screen.
@MainActor
final class AmountFieldTests: XCTestCase {
    private var window: NSWindow!
    private let file = URL(fileURLWithPath: AgentSettings.configPath())
    private var before: Data?

    override func setUp() async throws {
        before = try? Data(contentsOf: file)
        AccessibilityProbe.enable(for: self)
    }

    override func tearDown() async throws {
        window?.contentViewController = nil
        window = nil
        if let before { try before.write(to: file) } else { try? FileManager.default.removeItem(at: file) }
    }

    /// The system's number field saved 125 for 1.25 in a German region, because it
    /// read the amount after every letter.
    func testBothDecimalMarksWorkInEveryRegionAndThousandsAreNotGuessed() throws {
        for (region, mark) in [("de_DE", ","), ("en_US", ".")] {
            let amounts: [(String, Double?)] = [
                ("1.25", 1.25), ("1,25", 1.25), ("7.5", 7.5), ("120", 120), ("0.125", 0.125),
                ("1,250", nil), ("1.250", nil), ("1.250,00", nil), ("1,250.00", nil), ("", nil), ("0", nil), ("-1", nil)
            ]
            for (text, amount) in amounts {
                let field = try type(
                    text, into: SpendingLimitSettingsRow(), region: region, byLetter: ["1.25", "1,25"].contains(text))
                XCTAssertEqual(saved, 3, "\(text) was saved before it was finished")
                window.makeFirstResponder(nil)
                let shown = "\(amount ?? 3)".replacingOccurrences(of: ".0", with: "").replacingOccurrences(of: ".", with: mark)
                TestWait.until("\(shown) for \(text) in \(region)", limit: 10, lastSeen: "\(field.stringValue), saved \(saved ?? 0)") {
                    field.stringValue == shown && saved == amount ?? 3
                }
            }
        }
    }

    func testEveryWayOutOfTheFieldSavesTheAmount() throws {
        let ways: [(String, (NSWindow) -> Void)] = [
            ("Return", { ($0.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.insertNewline(_:))) }),
            ("closing Settings", { $0.close() }),
            ("another window", { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: $0) }),
            ("another page", { $0.contentViewController = NSHostingController(rootView: Text("Other")) })
        ]
        for (name, leave) in ways {
            try type("7.5", into: SpendingLimitSettingsRow(), region: "en_US")
            leave(window)
            TestWait.until("the amount saved by \(name)") { saved == 7.5 }
        }
    }

    func testSwitchingTheLimitOffKeepsTheTypedAmountForLater() throws {
        try type("7.5", into: SpendingLimitSettingsRow(), region: "en_US")
        let content = try XCTUnwrap(window.contentView)
        TestWait.until("the switch") { !AccessibilityProbe.elements(SettingsL10n.Agent.limitSpending, in: content).isEmpty }
        XCTAssertEqual(AccessibilityProbe.elements(SettingsL10n.Agent.limitSpending, in: content).first?.accessibilityPerformPress(), true)
        TestWait.until("the limit off and the amount saved") { !AgentSettings.load().spendingLimits.enabled && saved == 7.5 }
    }

    /// The cap for inline suggestions has the same field, and zero turns it off.
    func testZeroIsAnAmountForTheSuggestionCap() throws {
        let before = InlineCompletionPolicy.costCapPer1kUSD()
        defer { InlineCompletionPolicy.setCostCapPer1kUSD(before) }
        for (text, cap) in [("1.25", 1.25), ("0", 0), ("1,250", 3), ("", 3)] {
            InlineCompletionPolicy.setCostCapPer1kUSD(3)
            try type(text, into: InlineCompletionCostCapRow(), region: "de_DE")
            XCTAssertEqual(InlineCompletionPolicy.costCapPer1kUSD(), 3, "\(text) was saved before it was finished")
            window.close()
            TestWait.until("\(cap) for \(text)", limit: 10) { InlineCompletionPolicy.costCapPer1kUSD() == cap }
        }
    }

    private var saved: Double? { AgentSettings.load().spendingLimits.maxCostUsd }

    /// Starts from a limit of 3 and replaces it, at once or letter by letter.
    @discardableResult
    private func type(
        _ text: String, into row: some View, region: String, byLetter: Bool = false
    ) throws -> NSTextField {
        try AgentSettings.saveMaxCostUsd(3)
        let keys = Keys()
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 120),
                          styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: Typed(keys: keys, row: row).environment(\.locale, Locale(identifier: region)))
        TestWait.until("the amount's field") { amountField() != nil }
        let field = try XCTUnwrap(amountField())
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        func press(_ key: () -> Void) {
            key()
            keys.pressed += 1
            TestWait.until("the row updated") { keys.drawn == keys.pressed }
        }
        press { editor.deleteBackward(nil) }
        for part in byLetter ? text.map(String.init) : [text] {
            press { editor.insertText(part, replacementRange: editor.selectedRange()) }
        }
        // Another window that closes meanwhile saves nothing.
        press { NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: NSWindow()) }
        XCTAssertEqual(editor.string, text, "the field changed what was typed")
        return field
    }

    private func amountField() -> NSTextField? {
        func search(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(search).first
        }
        return window.contentView.flatMap(search)
    }
}
