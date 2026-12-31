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

    func testChromeFollowsTheOpenFileAndTheme() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: MainWindowChrome(representedPath: file.path, backgroundColor: .red))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.representedURL?.path, file.path)
        XCTAssertEqual(window.backgroundColor, NSColor(Color.red))

        hosting.rootView = MainWindowChrome(representedPath: "/missing/draft.txt", backgroundColor: .blue)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertNil(window.representedURL)
        XCTAssertEqual(window.backgroundColor, NSColor(Color.blue))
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
