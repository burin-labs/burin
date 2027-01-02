import XCTest
@testable import BurinApp

@MainActor
final class AssistiveCommandRouterTests: XCTestCase {
    private var tempDir: URL!
    private var previousProvider: (@MainActor () -> String?)?

    override func setUp() async throws {
        try await super.setUp()
        previousProvider = AssistiveCommandRouter.projectRootProvider
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("assistive-router-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // F5: configure a project root so the open-file router has a scope
        // to resolve relative paths against.
        let root = tempDir.path
        AssistiveCommandRouter.projectRootProvider = { root }
    }

    override func tearDown() async throws {
        if let previousProvider { AssistiveCommandRouter.projectRootProvider = previousProvider }
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    func testDictateURLFocusesChatAndInsertsText() throws {
        let center = NotificationCenter()
        let expectation = expectation(description: "focus notification")
        let token = center.addObserver(
            forName: .focusAIChatInput,
            object: nil,
            queue: nil
        ) { notification in
            XCTAssertEqual(
                notification.userInfo?[AssistiveCommandUserInfoKey.insertText] as? String,
                "Run tests"
            )
            XCTAssertEqual(notification.userInfo?[AssistiveCommandUserInfoKey.appendText] as? Bool, true)
            expectation.fulfill()
        }

        let handled = AssistiveCommandRouter.route(
            try XCTUnwrap(URL(string: "burin://assistive/dictate?text=Run%20tests")),
            notificationCenter: center
        )

        XCTAssertTrue(handled)
        wait(for: [expectation], timeout: 1)
        center.removeObserver(token)
    }

    func testOpenFileURLPostsEditorNavigationPayload() throws {
        // F5: paths must be project-scoped. Build an absolute path
        // INSIDE the test's project root so the router accepts it.
        let target = tempDir.appendingPathComponent("Sources/App.swift").path
        let escaped = target.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? target
        let center = NotificationCenter()
        let expectation = expectation(description: "open file notification")
        let expectedPath = (target as NSString).standardizingPath
        let token = center.addObserver(
            forName: .openFileInEditor,
            object: nil,
            queue: nil
        ) { notification in
            XCTAssertEqual(notification.userInfo?["filePath"] as? String, expectedPath)
            XCTAssertEqual(notification.userInfo?["line"] as? Int, 12)
            XCTAssertEqual(notification.userInfo?[Notification.isFromPerson] as? Bool, true, "typing goes to the file")
            expectation.fulfill()
        }

        let handled = AssistiveCommandRouter.route(
            try XCTUnwrap(URL(string: "burin://assistive/open-file?path=\(escaped)&line=12")),
            notificationCenter: center
        )

        XCTAssertTrue(handled)
        wait(for: [expectation], timeout: 1)
        center.removeObserver(token)
    }

    func testUnknownAssistiveCommandReturnsFalse() throws {
        let handled = AssistiveCommandRouter.route(
            try XCTUnwrap(URL(string: "burin://assistive/nope")),
            notificationCenter: NotificationCenter()
        )

        XCTAssertFalse(handled)
    }
}
