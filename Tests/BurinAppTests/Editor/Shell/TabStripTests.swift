import AcceptanceSupport
import XCTest
@testable import BurinApp

@MainActor
final class TabStripTests: XCTestCase {
    private var window: MountedEditorWindow!

    override func tearDown() async throws {
        window?.close()
        window = nil
    }

    /// The smallest window, with the file sidebar hidden.
    func testASmallWindowShowsTheSelectedTabWhole() throws {
        AccessibilityProbe.enable(for: self)
        window = try MountedEditorWindow(files: ["README.md": "Read me\n", "cart.ts": "let cart = 1\n"])
        TestWait.until("the project") { self.window.services.conversation.projectRoot == self.window.directory.path }
        NotificationCenter.default.post(name: .toggleFileSidebar, object: nil)
        window.open("README.md")
        window.open("cart.ts")
        window.settle(1)
        let (tab, menu) = (try lastTab("cart.ts"), try runMenuWidth())

        window.hosting.frame.size = CGSize(width: 860, height: 600)
        window.settle(1)
        let (shown, strip) = (try lastTab("cart.ts"), try strip())
        XCTAssertEqual(shown.width, tab.width, accuracy: 1)
        XCTAssertTrue(strip.contains(shown), "\(strip) cuts \(shown)")
        XCTAssertLessThan(try runMenuWidth(), menu - 40)

        window.hosting.frame.size = CGSize(width: 1280, height: 800)
        window.settle(1)
        XCTAssertEqual(try runMenuWidth(), menu, accuracy: 1)
    }

    /// The text is measured for the first time when there is already no room.
    func testTheRunMenuSettlesInAWindowThatStartsSmall() throws {
        AccessibilityProbe.enable(for: self)
        window = try MountedEditorWindow(files: ["README.md": "Read me\n", "cart.ts": "let cart = 1\n"])
        window.hosting.frame.size = CGSize(width: 860, height: 600)
        TestWait.until("the project") { self.window.services.conversation.projectRoot == self.window.directory.path }
        NotificationCenter.default.post(name: .toggleFileSidebar, object: nil)
        window.open("README.md")
        window.open("cart.ts")
        window.settle(1)
        let menu = try runMenuWidth()
        for _ in 0..<20 {
            window.settle(0.05)
            XCTAssertEqual(try runMenuWidth(), menu, accuracy: 1, "the run menu keeps changing")
        }
        let (strip, shown) = (try strip(), try lastTab("cart.ts"))
        XCTAssertTrue(strip.contains(shown), "\(strip) cuts \(shown)")
    }

    /// The menu names no element; it is between these two buttons.
    private func runMenuWidth() throws -> CGFloat {
        try frame(L10n.Accessibility.quickOpen).minX - frame(L10n.RunConfigurations.runSelected).maxX
    }

    /// From the name of the last tab to its close button.
    private func lastTab(_ name: String) throws -> CGRect {
        try frame(name).union(try frame(L10n.TabBar.closeTab))
    }

    /// Of the last element in the header with this label or text, in the window.
    private func frame(_ label: String) throws -> CGRect {
        func search(_ node: Any) -> [CGRect] {
            guard let node = node as? NSObject, node.responds(to: #selector(NSView.accessibilityChildren)) else { return [] }
            let element = unsafeBitCast(node, to: NSAccessibilityProtocol.self)
            let isNamed = element.accessibilityLabel() == label || element.accessibilityValue() as? String == label
            return (isNamed ? [element.accessibilityFrame()] : []) + (element.accessibilityChildren() ?? []).flatMap(search)
        }
        window.hosting.layoutSubtreeIfNeeded()
        let host = try XCTUnwrap(window.hosting.window)
        let frames = search(window.hosting).map { host.convertFromScreen($0) }
        return try XCTUnwrap(frames.last { $0.minY > window.hosting.frame.maxY - 45 && $0.width > 0 }, "\(label): \(frames)")
    }

    /// Where the header shows tabs.
    private func strip() throws -> CGRect {
        func search(_ view: NSView) -> [CGRect] {
            (view is NSScrollView ? [view.convert(view.bounds, to: nil)] : []) + view.subviews.flatMap(search)
        }
        return try XCTUnwrap(search(window.hosting).first { $0.minY > window.hosting.frame.maxY - 45 }, "no strip")
    }
}
