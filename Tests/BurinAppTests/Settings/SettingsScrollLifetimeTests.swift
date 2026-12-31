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
        let field = try XCTUnwrap(textField("Given name"))
        XCTAssertTrue(window.makeFirstResponder(field))
        field.currentEditor()?.insertText("Ada")
        settle()
        XCTAssertEqual(textField("Given name")?.stringValue, "Ada")

        try scrollHeaderOutAndBack("Protected personal details")
        XCTAssertEqual(textField("Given name")?.stringValue, "Ada")

        try press("General")
        try press("Agent")
        XCTAssertNil(textField("Given name"), "A draft of personal details must not outlive its page.")
    }

    func testShortcutRecordingSurvivesScrollingAndEndsWithThePage() throws {
        let manager = KeybindingsManager.shared
        defer { manager.resetToDefaults() }
        mount(.keyboard)
        try press("Remap")
        XCTAssertNotNil(element("Cancel"))

        try scrollHeaderOutAndBack("Keyboard shortcuts")
        XCTAssertNotNil(element("Cancel"), "Scrolling stopped a shortcut recording.")
        let before = manager.bindings
        try sendShortcut()
        XCTAssertNotEqual(manager.bindings, before, "The recording no longer listens after a scroll.")
        XCTAssertNil(element("Cancel"))

        try press("Remap")
        try press("Agent")
        let after = manager.bindings
        try sendShortcut()
        XCTAssertEqual(manager.bindings, after, "A recording must not outlive its page.")
    }

    // MARK: - Driving the page

    private func mount(_ category: SettingCategory) {
        // SwiftUI builds its accessibility tree only once an assistive client asks for it.
        _ = NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
        let page = SettingDescriptor(
            key: "", category: category, title: "", valueType: .bool, defaultValue: .bool(false))
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 480),
                          styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(
            themeManager: .shared, secrets: .shared, modelRegistry: .shared,
            conversation: ConversationManager(workspaceSideEffectsEnabled: false), destination: .setting(page)))
        settle()
    }

    private func scrollHeaderOutAndBack(_ title: String) throws {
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
            settle()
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
        settle()
    }

    private func press(_ label: String) throws {
        let target = try XCTUnwrap(element(label), "No control named \(label)")
        XCTAssertTrue(target.accessibilityPerformPress(), label)
        settle()
    }

    private func element(_ label: String, last: Bool = false) -> NSAccessibilityProtocol? {
        func search(_ node: Any) -> [NSAccessibilityProtocol] {
            guard let node = node as? NSObject, node.responds(to: #selector(NSView.accessibilityChildren)) else { return [] }
            let children = node.perform(#selector(NSView.accessibilityChildren))?.takeUnretainedValue() as? [Any] ?? []
            let name = node.responds(to: #selector(NSView.accessibilityLabel))
                ? node.perform(#selector(NSView.accessibilityLabel))?.takeUnretainedValue() as? String : nil
            let own = name == label ? [unsafeBitCast(node, to: NSAccessibilityProtocol.self)] : []
            return own + children.flatMap(search)
        }
        let found = window.contentView.map(search) ?? []
        return last ? found.last : found.first
    }

    private func textField(_ placeholder: String) -> NSTextField? {
        views(NSTextField.self).first { ($0.placeholderAttributedString?.string ?? $0.placeholderString) == placeholder }
    }

    private func views<V: NSView>(_ type: V.Type) -> [V] {
        func all(_ view: NSView) -> [V] { ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return window.contentView.map(all) ?? []
    }

    private func settle() {
        for _ in 0..<8 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }
}
