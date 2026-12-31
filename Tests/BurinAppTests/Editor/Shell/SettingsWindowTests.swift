import AppKit
import XCTest
@testable import BurinApp

/// Prepares the Settings window without ordering it on screen.
@MainActor
final class SettingsWindowTests: XCTestCase {
    private let settings = SettingsWindow.shared
    private let project = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
    private let first = ConversationManager()
    private let second = ConversationManager()

    override func setUp() async throws {
        // Parallel test processes share saved sizes, so each needs its own name.
        SettingsWindow.frameName = "burin.settings.test.\(ProcessInfo.processInfo.processIdentifier)"
        project.isReleasedWhenClosed = false
        settings.window?.close()
        settings.follow(first, in: project)
    }

    override func tearDown() async throws {
        settings.window?.close()
        NSWindow.removeFrame(usingName: SettingsWindow.frameName)
    }

    func testOneResizableWindowOpensAtTheRequestedPage() throws {
        let window = try XCTUnwrap(settings.prepare(nil))
        XCTAssertEqual(window.title, "Settings")
        XCTAssertTrue(window.styleMask.isSuperset(of: [.titled, .closable, .resizable]))
        XCTAssertFalse(window.isProjectWindow)
        XCTAssertEqual(settings.destination, .defaultSettings)

        XCTAssertIdentical(settings.prepare(.apiKeys), window)
        XCTAssertEqual(settings.destination, .apiKeys)
        // Command-comma again brings it forward without losing the page.
        let content = window.contentViewController
        XCTAssertIdentical(settings.prepare(nil), window)
        XCTAssertIdentical(window.contentViewController, content)
        XCTAssertEqual(settings.destination, .apiKeys)
    }

    func testItOpensAtItsFullSizeAndThenRemembersTheSizeYouChose() throws {
        let window = try XCTUnwrap(settings.prepare(nil))
        XCTAssertEqual(window.contentView?.frame.size, SettingsWindow.openingSize)

        window.setContentSize(CGSize(width: 1000, height: 700))
        window.close()
        XCTAssertEqual(settings.prepare(nil)?.contentView?.frame.size, CGSize(width: 1000, height: 700))
    }

    func testItFollowsTheProjectWindowInFront() throws {
        let window = try XCTUnwrap(settings.prepare(nil))
        let content = window.contentViewController
        settings.follow(first, in: project)
        XCTAssertIdentical(window.contentViewController, content)
        settings.follow(second, in: project)
        XCTAssertNotIdentical(window.contentViewController, content)
        XCTAssertIdentical(settings.conversation, second)
    }

    func testClosingTellsProjectWindowsAndForgetsThePage() throws {
        _ = try XCTUnwrap(settings.prepare(.privacy))
        let closed = expectation(forNotification: .settingsDidClose, object: nil)
        settings.window?.close()
        wait(for: [closed], timeout: 1)
        XCTAssertNil(settings.window)
        _ = settings.prepare(nil)
        XCTAssertEqual(settings.destination, .defaultSettings)
    }

    func testTheNotificationDoesNotShowSettingsWithoutAProjectWindow() {
        NotificationCenter.default.post(name: .openSettings, object: SettingsDestination.apiKeys)
        XCTAssertNil(settings.window)
    }
}
