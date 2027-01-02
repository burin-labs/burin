import AcceptanceSupport
import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class MainWindowChromeTests: XCTestCase {
    func testTitleNamesTheProjectThenTheFile() {
        XCTAssertEqual(MainWindowTitle.text(projectName: nil, filePath: nil), "Burin Code")
        XCTAssertEqual(MainWindowTitle.text(projectName: "shop", filePath: nil), "shop")
        XCTAssertEqual(MainWindowTitle.text(projectName: "shop", filePath: "/tmp/shop/main.ts"), "shop \u{2014} main.ts")
    }

    func testChromeFollowsTheOpenFileThemeAndUnsavedEdits() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let documents = OpenDocuments()
        defer { documents.closeAll() }
        let document = try documents.open(file.path)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: chrome(file.path, .red, documents: documents))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.representedURL?.path, file.path)
        XCTAssertEqual(window.backgroundColor, NSColor(Color.red))
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertFalse(window.isDocumentEdited)

        document.change(to: "changed", basedOn: document.content)
        wait { window.isDocumentEdited }
        XCTAssertTrue(window.isDocumentEdited)

        hosting.rootView = chrome("/missing/draft.txt", .blue, headersFillTitleBar: false)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertNil(window.representedURL)
        XCTAssertEqual(window.backgroundColor, NSColor(Color.blue))
        XCTAssertEqual(window.titleVisibility, .visible)
        XCTAssertFalse(window.isDocumentEdited)
    }

    func testWindowButtonsLineUpWithTheHeaderAndLeaveItInFullScreen() throws {
        let space = WindowButtonSpace()
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 600, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: chrome(nil, .red, space: space))
        window.layoutIfNeeded()

        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        func fromTop() -> CGFloat { window.frame.height - close.convert(close.bounds, to: nil).midY }
        wait { abs(fromTop() - WorkbenchHeader.height / 2) <= 1 }
        XCTAssertEqual(fromTop(), WorkbenchHeader.height / 2, accuracy: 1)
        XCTAssertLessThan(zoom.convert(zoom.bounds, to: nil).maxX, space.leading)

        // AppKit drops every event in the process between "will" and "did", so post both.
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
        XCTAssertEqual(space.leading, 0)
        XCTAssertEqual(window.toolbar?.isVisible, false)
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        XCTAssertEqual(space.leading, WindowButtonSpace.width)
        XCTAssertEqual(window.toolbar?.isVisible, true)
    }

    /// SwiftUI sets these itself, at moments of its own.
    func testTheTitleBarStaysAsItIsWhenSomethingElseSetsIt() {
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 600, height: 400),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: chrome(nil, .red))
        window.layoutIfNeeded()
        func change(toolbar isVisible: Bool) {
            window.title = "Burin Code"
            window.titleVisibility = .visible
            window.titlebarAppearsTransparent = false
            window.toolbar?.isVisible = isVisible
            XCTAssertEqual(window.title, "Project")
            XCTAssertEqual(window.titleVisibility, .hidden)
            XCTAssertTrue(window.titlebarAppearsTransparent)
        }
        change(toolbar: false)
        XCTAssertEqual(window.toolbar?.isVisible, true)

        // AppKit drops every event in the process between "will" and "did", so post both.
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
        change(toolbar: true)
        XCTAssertEqual(window.toolbar?.isVisible, false, "an empty toolbar covers the headers in full screen")
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        XCTAssertEqual(window.toolbar?.isVisible, true)
    }

    /// The window is never shown, so SwiftUI ignores presses here; this checks
    /// which view gets one and what the empty space does with it.
    func testOnlyTheEmptyPartOfAHeaderMovesTheWindow() throws {
        let window = RecordingWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 600, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {} label: { Color.green.frame(width: 60, height: 30) }.buttonStyle(.plain)
                Spacer()
                DraggableDivider(size: .constant(100), direction: .vertical, minSize: 50, maxSize: 200)
                Color.clear.frame(width: 100)
            }
            .workbenchHeader()
            // A second header row is not the title bar.
            Color.clear.workbenchHeader()
            Spacer()
        }
        .environment(\.windowButtonSpace, WindowButtonSpace.width)
        .background(chrome(nil, .red))
        .ignoresSafeArea())
        window.layoutIfNeeded()
        settle(0.3)

        for (control, x) in [("button", WindowButtonSpace.width + 30), ("pane divider", 499.5)] {
            let hit = window.contentView?.superview?.hitTest(CGPoint(x: x, y: window.frame.height - 20))
            XCTAssertNotNil(hit)
            XCTAssertFalse(hit is WindowDragArea.DragView, control)
        }
        try press(window, x: 400, fromTop: 60)
        XCTAssertEqual(window.calls, [], "the second row")
        try press(window, x: 400, fromTop: 20)
        XCTAssertEqual(window.calls, ["drag"])
        try press(window, x: 400, fromTop: 20, count: 2)
        let action = switch TitleBarDoubleClick.current() {
        case .zoom: ["zoom"]
        case .minimize: ["minimize"]
        case .nothing: [String]()
        }
        XCTAssertEqual(window.calls, ["drag"] + action)
    }

    func testTheLineUnderAHeaderDoesNotCoverIt() throws {
        let window = NSWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: 300, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: VStack(spacing: 0) {
            Color(nsColor: .red).frame(height: WorkbenchHeader.height)
            PanelBoundaryDivider()
            Color(nsColor: .red)
        }
        .background(chrome(nil, .red))
        .ignoresSafeArea())
        window.contentView = hosting
        window.layoutIfNeeded()
        settle(0.3)
        let image = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        let scale = CGFloat(image.pixelsHigh) / hosting.bounds.height
        func color(_ y: CGFloat) -> NSColor? { image.colorAt(x: image.pixelsWide / 2, y: Int(y * scale)) }
        let below = try XCTUnwrap(color(150))
        XCTAssertGreaterThan(below.redComponent, 0.8)
        XCTAssertEqual(color(20), below)
        XCTAssertNotEqual(color(WorkbenchHeader.height), below)
    }

    func testTitleBarDoubleClickFollowsSystemSettings() throws {
        let name = "TitleBarDoubleClick-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(name))
        defer { TestUserDefaults.deleteSuite(named: name) }
        for (setting, expected) in [("Maximize", TitleBarDoubleClick.zoom), ("Minimize", .minimize), ("None", .nothing)] {
            defaults.set(setting, forKey: "AppleActionOnDoubleClick")
            XCTAssertEqual(TitleBarDoubleClick.current(defaults), expected)
        }
    }

    private func chrome(
        _ path: String?, _ color: Color, documents: OpenDocuments = OpenDocuments(),
        headersFillTitleBar: Bool = true, space: WindowButtonSpace = WindowButtonSpace()
    ) -> MainWindowChrome {
        MainWindowChrome(
            title: "Project", representedPath: path, backgroundColor: color, headersFillTitleBar: headersFillTitleBar,
            documents: documents, buttonSpace: space, conversation: conversation
        )
    }

    private let conversation = ConversationManager()

    /// Runs the main loop until the change arrives. After five seconds it gives
    /// up, and the caller's assertion fails.
    private func wait(until arrived: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !arrived(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func settle(_ seconds: TimeInterval) {
        // One call returns early when the loop has nothing to wait on.
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func press(_ window: NSWindow, x: CGFloat, fromTop: CGFloat, count: Int = 1) throws {
        let point = CGPoint(x: x, y: window.frame.height - fromTop)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: count, pressure: 1
        ))
        try XCTUnwrap(window.contentView?.superview?.hitTest(point)).mouseDown(with: event)
    }

    func testDebugBarFollowsTheSessionUnlessPinnedOrHidden() {
        var bar = DebugBarVisibility(staysVisible: false)
        XCTAssertFalse(bar.isVisible(isDebugging: false))
        XCTAssertTrue(bar.isVisible(isDebugging: true))

        // Hiding it mid-session lasts for that session only.
        bar.toggle(isDebugging: true)
        XCTAssertFalse(bar.isVisible(isDebugging: true))
        XCTAssertFalse(bar.staysVisible)
        bar.sessionChanged()
        XCTAssertTrue(bar.isVisible(isDebugging: true))

        bar.toggle(isDebugging: false)
        XCTAssertTrue(bar.isVisible(isDebugging: false))
    }

    func testLanguageDotReportsTheFilesServerAndAStoppedHelper() {
        XCTAssertEqual(LanguageServerState.resolve(languageId: "python", servers: [:]), .none)
        XCTAssertEqual(LanguageServerState.resolve(languageId: "python", servers: ["swift": true]), .none)
        XCTAssertEqual(
            LanguageServerState.resolve(languageId: "javascript", servers: ["typescript": true]),
            .running("TypeScript")
        )
        XCTAssertEqual(
            LanguageServerState.resolve(languageId: "python", servers: ["python": false]),
            .stopped("Python")
        )
        XCTAssertEqual(
            LanguageServerState.resolve(
                languageId: "python",
                servers: ["python": true, LanguageServerState.ruleEngineID: false]
            ),
            .stopped("Code rules")
        )
    }
}

private final class RecordingWindow: NSWindow {
    var calls: [String] = []
    override func performDrag(with event: NSEvent) { calls.append("drag") }
    override func performZoom(_ sender: Any?) { calls.append("zoom") }
    override func performMiniaturize(_ sender: Any?) { calls.append("minimize") }
}
