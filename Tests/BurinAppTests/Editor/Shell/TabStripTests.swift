import AcceptanceSupport
import XCTest
@testable import BurinApp

@MainActor
final class TabStripTests: XCTestCase {
    private var window: MountedEditorWindow!
    private let ask = LeaveProjectQuestion.ask
    private var asked: [[String]] = []
    private var answer = LeaveProjectQuestion.Answer.cancel

    override func tearDown() async throws {
        LeaveProjectQuestion.ask = ask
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

    func testCloseAllAsksOnceAndCancelClosesNoTab() throws {
        try openProject()
        let documents = window.services.documents
        openTabs()
        try choose(L10n.TabBarExt.closeAll, ofTab: "second.txt")
        window.settle(1)
        XCTAssertEqual(asked, [["first.txt", "second.txt"]])
        XCTAssertEqual(Set(documents.all.keys), Set(names.map { window.path($0) }), "a tab closed although the person cancelled")
        XCTAssertEqual(window.services.selection.path, window.path("second.txt"))

        answer = .discard
        try choose(L10n.TabBarExt.closeAll, ofTab: "second.txt")
        XCTAssertTrue(window.wait { documents.all.isEmpty })
        XCTAssertEqual(names.map { text($0) }, ["saved", "saved", "saved"])

        openTabs()
        answer = .save
        try choose(L10n.TabBarExt.closeAll, ofTab: "second.txt")
        XCTAssertTrue(window.wait { documents.all.isEmpty })
        XCTAssertEqual(names.map { text($0) }, ["saved", "edited", "edited"])
        XCTAssertEqual(asked.count, 3)
    }

    /// The files are written once the main thread is free, which the test holds
    /// until then.
    func testWhatHappensToATabWhileTheOthersAreSavedCounts() throws {
        try openProject()
        let documents = window.services.documents
        openTabs()
        answer = .save
        try choose(L10n.TabBarExt.closeAll, ofTab: "second.txt")
        XCTAssertEqual(text("first.txt"), "saved", "the save was not held")
        documents.all[window.path("same.txt")]?.change(to: "typed meanwhile", basedOn: "saved")
        XCTAssertTrue(window.wait { self.text("second.txt") == "edited" })
        window.settle(1)
        XCTAssertEqual(documents.all.count, 3, "a tab closed with text nobody was asked about")
        XCTAssertEqual(documents.all[window.path("same.txt")]?.content, "typed meanwhile")

        try choose(L10n.TabBarExt.closeAll, ofTab: "second.txt")
        try choose(L10n.TabBar.pinTab, ofTab: "second.txt")
        XCTAssertTrue(window.wait { documents.all.count == 1 })
        XCTAssertEqual(asked, [["first.txt", "second.txt"], ["same.txt"]])
        XCTAssertEqual(text("same.txt"), "typed meanwhile")
        XCTAssertNotNil(documents.all[window.path("second.txt")], "the pinned tab closed")
    }

    func testATabIsSelectedAsTheButtonGoesDown() throws {
        try openProject()
        openTabs()
        window.takePresses()
        for name in ["first.txt", "same.txt"] {
            let tab = try frame(name)
            try press(CGPoint(x: tab.midX, y: tab.midY)) {
                XCTAssertEqual(self.window.services.selection.path, self.window.path(name), "before the button is let go")
            }
        }
        // The pin stands where the close button would.
        try choose(L10n.TabBar.pinTab, ofTab: "first.txt")
        window.settle(0.5)
        let pinned = try frame("first.txt")
        try press(CGPoint(x: pinned.maxX - 12, y: pinned.midY)) {
            XCTAssertEqual(self.window.services.selection.path, self.window.path("first.txt"))
        }
    }

    func testTheCloseButtonClosesAndDoesNotSelect() throws {
        try openProject()
        openTabs()
        window.takePresses()
        window.open("same.txt")
        let tab = try frame("same.txt")
        try press(CGPoint(x: tab.maxX - 12, y: tab.midY)) {
            XCTAssertNotNil(self.window.services.documents.all[self.window.path("same.txt")], "closed before the button is let go")
        }
        XCTAssertTrue(window.wait { self.window.services.documents.all[self.window.path("same.txt")] == nil })
        window.settle(0.5)
        XCTAssertNotEqual(window.services.selection.path, window.path("same.txt"), "the press opened the closed tab again")
    }

    func testVoiceOverReadsPressesAndClosesATab() throws {
        try openProject()
        openTabs()
        for name in names {
            let tabs = try tabElements(name)
            XCTAssertEqual(tabs.count, 1, name)
            XCTAssertEqual(tabs.first?.accessibilityRole(), .button, name)
            XCTAssertEqual(tabs.first?.isAccessibilitySelected(), name == "second.txt", name)
            XCTAssertEqual(tabs.first?.accessibilityCustomActions()?.map(\.name), [L10n.TabBar.closeTab], name)
        }
        XCTAssertEqual(try tabElements("same.txt").first?.accessibilityPerformPress(), true)
        XCTAssertTrue(window.wait { self.window.services.selection.path == self.window.path("same.txt") })
        let close = try XCTUnwrap(tabElements("same.txt").first?.accessibilityCustomActions()?.first)
        if let handler = close.handler { _ = handler() } else { _ = close.target?.perform(close.selector, with: close) }
        XCTAssertTrue(window.wait { self.window.services.documents.all[self.window.path("same.txt")] == nil })
    }

    func testADragNeedsAFewPointsAndNeverStartsOnTheCloseButton() throws {
        final class Area: TabPressArea.PressView {
            var drags = 0
            override func startDrag(_ press: NSEvent) { drags += 1 }
        }
        var presses = 0, doubleClicks = 0, middleClicks = 0
        let view = Area(area: TabPressArea(
            path: "/a", hasCloseButton: true,
            onPress: { presses += 1 }, onDoubleClick: { doubleClicks += 1 }, onMiddleClick: { middleClicks += 1 }
        ))
        view.frame = CGRect(x: 0, y: 0, width: 100, height: 26)
        func event(_ type: NSEvent.EventType, _ x: CGFloat, clicks: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 13), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
            ))
        }
        view.mouseDown(with: try event(.leftMouseDown, 30))
        XCTAssertEqual(presses, 1)
        view.mouseDragged(with: try event(.leftMouseDragged, 32))
        XCTAssertEqual(view.drags, 0, "a shaky click")
        view.mouseDragged(with: try event(.leftMouseDragged, 36))
        view.mouseDragged(with: try event(.leftMouseDragged, 60))
        XCTAssertEqual(view.drags, 1)

        view.mouseDown(with: try event(.leftMouseDown, 30, clicks: 2))
        XCTAssertEqual([presses, doubleClicks, middleClicks], [2, 1, 0])
        XCTAssertNotNil(view.hitTest(CGPoint(x: 30, y: 13)))
        XCTAssertNil(view.hitTest(CGPoint(x: 88, y: 13)), "the close button takes its own presses")
    }

    private let names = ["same.txt", "first.txt", "second.txt"]

    private func openProject() throws {
        AccessibilityProbe.enable()
        window = try MountedEditorWindow(files: Dictionary(uniqueKeysWithValues: names.map { ($0, "saved") }))
        TestWait.until("the project") { self.window.services.conversation.projectRoot == self.window.directory.path }
        LeaveProjectQuestion.ask = { [unowned self] files, _ in
            asked.append(files)
            return answer
        }
    }

    /// The first one stays as it is on disk.
    private func openTabs() {
        for name in names {
            window.open(name)
            if name != names[0] { window.services.documents.all[window.path(name)]?.change(to: "edited", basedOn: "saved") }
        }
    }

    private func text(_ name: String) -> String? { try? String(contentsOfFile: window.path(name), encoding: .utf8) }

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

    /// The whole tab is one element, with its close button.
    private func lastTab(_ name: String) throws -> CGRect { try frame(name) }

    private func press(_ point: CGPoint, button: NSEvent.EventType = .leftMouseDown, whileDown check: () -> Void = {}) throws {
        let host = try XCTUnwrap(window.hosting.window)
        for type in [button, .leftMouseUp] {
            host.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: host.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
            window.settle(0.3)
            if type == button { check() }
        }
    }

    private func tabElements(_ name: String) throws -> [NSAccessibilityProtocol] {
        let host = try XCTUnwrap(window.hosting.window)
        window.hosting.layoutSubtreeIfNeeded()
        return AccessibilityProbe.elements(name, in: window.hosting).filter {
            host.convertFromScreen($0.accessibilityFrame()).minY > window.hosting.frame.maxY - 45
        }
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
