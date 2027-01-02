import AcceptanceSupport
import XCTest
@testable import BurinApp

@MainActor
final class TabStripTests: XCTestCase {
    private var window: MountedEditorWindow!
    private let ask = LeaveProjectQuestion.ask

    override func tearDown() async throws {
        LeaveProjectQuestion.ask = ask
        window?.close()
        window = nil
    }

    /// The smallest window, with the file sidebar hidden.
    func testASmallWindowShowsTheSelectedTabWhole() throws {
        AccessibilityProbe.enable()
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
        AccessibilityProbe.enable()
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

    func testCloseAllAsksOnceAndCancelClosesNoTab() throws {
        AccessibilityProbe.enable()
        let names = ["first.txt", "second.txt", "same.txt"]
        window = try MountedEditorWindow(files: Dictionary(uniqueKeysWithValues: names.map { ($0, "saved") }))
        TestWait.until("the project") { self.window.services.conversation.projectRoot == self.window.directory.path }
        let documents = window.services.documents
        var asked: [[String]] = []
        var answer = LeaveProjectQuestion.Answer.cancel
        LeaveProjectQuestion.ask = { files, _ in
            asked.append(files)
            return answer
        }
        func open() {
            for name in ["same.txt", "first.txt", "second.txt"] {
                window.open(name)
                if name != "same.txt" { documents.all[window.path(name)]?.change(to: "edited", basedOn: "saved") }
            }
        }
        func text(_ name: String) -> String? { try? String(contentsOfFile: window.path(name), encoding: .utf8) }

        open()
        try choose(L10n.TabBarExt.closeAll, ofTab: "second.txt")
        window.settle(1)
        XCTAssertEqual(asked, [["first.txt", "second.txt"]])
        XCTAssertEqual(Set(documents.all.keys), Set(names.map { window.path($0) }), "a tab closed although the person cancelled")
        XCTAssertEqual(window.services.selection.path, window.path("second.txt"))

        answer = .discard
        try choose(L10n.TabBarExt.closeAll, ofTab: "second.txt")
        XCTAssertTrue(window.wait { documents.all.isEmpty })
        XCTAssertEqual(names.map { text($0) }, ["saved", "saved", "saved"])

        open()
        answer = .save
        try choose(L10n.TabBarExt.closeAll, ofTab: "second.txt")
        XCTAssertTrue(window.wait { documents.all.isEmpty })
        XCTAssertEqual(names.map { text($0) }, ["edited", "edited", "saved"])
        XCTAssertEqual(asked.count, 3)
    }

    /// As a right click on the tab does.
    private func choose(_ command: String, ofTab name: String) throws {
        let tab = try frame(name)
        let point = CGPoint(x: tab.midX, y: tab.midY)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: XCTUnwrap(window.hosting.window).windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        var view = window.hosting.hitTest(point)
        var menu = view?.menu(for: event)
        while menu == nil, let parent = view?.superview {
            view = parent
            menu = parent.menu(for: event)
        }
        let shown = try XCTUnwrap(menu, "no menu at \(point)")
        shown.update()
        let index = shown.indexOfItem(withTitle: command)
        guard index >= 0 else { return XCTFail("the menu shows \(shown.items.map(\.title))") }
        shown.performActionForItem(at: index)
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
