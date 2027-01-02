import AcceptanceSupport
import AppKit
import SwiftUI
import XCTest
@testable import BurinApp
@testable import BurinCore

/// Scrolling a long settings page takes section headers off screen, and headers carry
/// each section's cleanup. What a person has typed or started must outlive the scroll,
/// and end only when they leave the page.
@MainActor
final class SettingsScrollLifetimeTests: XCTestCase {
    private var window: NSWindow!

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        try await super.tearDown()
    }

    func testTypedPersonalDetailsSurviveScrollingAndEndWithThePage() throws {
        mount(.agent)
        try press("Add details")
        TestWait.until("the field for a given name") { textField("Given name") != nil }
        let field = try XCTUnwrap(textField("Given name"))
        XCTAssertTrue(window.makeFirstResponder(field))
        field.currentEditor()?.insertText("Ada")
        TestWait.until("the typed name") { textField("Given name")?.stringValue == "Ada" }

        try scrollHeaderOutAndBack("Protected personal details")
        XCTAssertEqual(textField("Given name")?.stringValue, "Ada")

        try press("General")
        TestWait.until("the details page gone") { element("Protected personal details") == nil }
        try press("Agent")
        TestWait.until("the details page again") { element("Add details") != nil }
        XCTAssertNil(textField("Given name"), "A draft of personal details must not outlive its page.")
    }

    func testShortcutRecordingSurvivesScrollingAndEndsWithThePage() throws {
        let manager = KeybindingsManager.shared
        defer { manager.resetToDefaults() }
        mount(.keyboard)
        try press("Remap")
        TestWait.until("a shortcut recording") { element("Cancel") != nil }

        try scrollHeaderOutAndBack("Keyboard shortcuts")
        XCTAssertNotNil(element("Cancel"), "Scrolling stopped a shortcut recording.")
        let before = manager.bindings
        try sendShortcut()
        TestWait.until("the recorded shortcut after a scroll") { manager.bindings != before && element("Cancel") == nil }

        try press("Remap")
        TestWait.until("a second recording") { element("Cancel") != nil }
        try press("Agent")
        TestWait.until("the shortcuts page gone") { element("Keyboard shortcuts") == nil }
        let after = manager.bindings
        try sendShortcut()
        TestWait.steady("the shortcuts") { manager.bindings }
        XCTAssertEqual(manager.bindings, after, "A recording must not outlive its page.")
    }

    // MARK: - Driving the page

    private func mount(_ category: SettingCategory) {
        AccessibilityProbe.enable(for: self)
        let page = SettingDescriptor(
            key: "", category: category, title: "", valueType: .bool, defaultValue: .bool(false))
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 480),
                          styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(
            themeManager: .shared, secrets: .shared, modelRegistry: .shared,
            conversation: ConversationManager(workspaceSideEffectsEnabled: false), destination: .setting(page)))
    }

    private func scrollHeaderOutAndBack(_ title: String) throws {
        TestWait.until(title) { element(title) != nil }
        let scroll = try XCTUnwrap(views(NSScrollView.self).max {
            ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0)
        })
        let document = try XCTUnwrap(scroll.documentView)
        let end = document.frame.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(end, scroll.contentView.bounds.height, "The page is too short to scroll a header away.")
        var wasVisible = false
        var wasHidden = false
        for y in Array(stride(from: 0, to: end, by: 200)) + [end, 0] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            TestWait.steady("where \(title) is") { element(title, last: true)?.accessibilityFrame() }
            let frame = try XCTUnwrap(element(title, last: true)).accessibilityFrame()
            let viewport = window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
            if viewport.intersects(frame) { wasVisible = true } else { wasHidden = true }
        }
        XCTAssertTrue(wasVisible && wasHidden, "\(title) never crossed the edge of the page.")
    }

    private func sendShortcut() throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .control, .option], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "j", charactersIgnoringModifiers: "j",
            isARepeat: false, keyCode: 38)))
    }

    private func press(_ label: String) throws {
        TestWait.until("a control named \(label)") { element(label) != nil }
        XCTAssertTrue(try XCTUnwrap(element(label)).accessibilityPerformPress(), label)
    }

    private func element(_ label: String, last: Bool = false) -> NSAccessibilityProtocol? {
        let found = window.contentView.map { AccessibilityProbe.elements(label, in: $0) } ?? []
        return last ? found.last : found.first
    }

    private func textField(_ placeholder: String) -> NSTextField? {
        views(NSTextField.self).first { ($0.placeholderAttributedString?.string ?? $0.placeholderString) == placeholder }
    }

    private func views<V: NSView>(_ type: V.Type) -> [V] {
        func all(_ view: NSView) -> [V] { ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return window.contentView.map(all) ?? []
    }
}
