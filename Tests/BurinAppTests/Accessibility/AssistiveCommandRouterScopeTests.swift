//
//  AssistiveCommandRouterScopeTests.swift
//  BurinAppTests
//
//  F5: open-file URLs handed to the burin://assistive router must be
//  scoped to the currently-opened project root, and dictate URLs must
//  never auto-submit.
//

import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class AssistiveCommandRouterScopeTests: XCTestCase {

    private var tempDir: URL!
    private var previousRoot: String?
    private var previousProvider: (@Sendable () -> String?)?

    override func setUp() async throws {
        try await super.setUp()
        previousRoot = AssistiveCommandRouterProjectRoot.shared.path
        previousProvider = AssistiveCommandRouter.projectRootProvider
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("assistive-router-scope-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AssistiveCommandRouterProjectRoot.shared.set(tempDir.path)
    }

    override func tearDown() async throws {
        AssistiveCommandRouterProjectRoot.shared.set(previousRoot)
        if let prev = previousProvider {
            AssistiveCommandRouter.projectRootProvider = prev
        }
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - F5: open-file scope

    func testOpenFileInsideProjectRootIsRouted() throws {
        let center = NotificationCenter()
        let expectation = expectation(description: "open file notification")
        let projectRootPath = tempDir.path
        let token = center.addObserver(
            forName: .openFileInEditor,
            object: nil,
            queue: nil
        ) { notification in
            let filePath = notification.userInfo?["filePath"] as? String
            XCTAssertNotNil(filePath)
            XCTAssertTrue(
                filePath?.hasPrefix(projectRootPath) == true,
                "Expected path inside project root, got \(filePath ?? "nil")"
            )
            expectation.fulfill()
        }
        let url = try XCTUnwrap(URL(string: "burin://assistive/open-file?path=src/main.swift"))
        let handled = AssistiveCommandRouter.route(url, notificationCenter: center)
        XCTAssertTrue(handled)
        wait(for: [expectation], timeout: 1)
        center.removeObserver(token)
    }

    func testOpenFileOutsideProjectRootIsRefused() throws {
        let center = NotificationCenter()
        let fired = MutexBox<Bool>(initialState: false)
        let token = center.addObserver(
            forName: .openFileInEditor,
            object: nil,
            queue: nil
        ) { _ in
            fired.withLock { $0 = true }
        }
        // /etc/passwd lives outside the project root → must be refused.
        let url = try XCTUnwrap(URL(string: "burin://assistive/open-file?path=/etc/passwd"))
        let handled = AssistiveCommandRouter.route(url, notificationCenter: center)
        // The router still returns true (it recognised the command), but
        // it must NOT post the notification.
        XCTAssertTrue(handled)
        // Spin the runloop briefly so any erroneous post would land.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(fired.withLock { $0 }, "open-file outside project root must not post a notification")
        center.removeObserver(token)
    }

    func testOpenFileEscapingViaDotDotIsRefused() throws {
        let center = NotificationCenter()
        let fired = MutexBox<Bool>(initialState: false)
        let token = center.addObserver(
            forName: .openFileInEditor,
            object: nil,
            queue: nil
        ) { _ in fired.withLock { $0 = true } }
        let url = try XCTUnwrap(URL(string: "burin://assistive/open-file?path=../../etc/passwd"))
        _ = AssistiveCommandRouter.route(url, notificationCenter: center)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(fired.withLock { $0 }, "../../ escape must be refused")
        center.removeObserver(token)
    }

    func testOpenFileWithNoProjectOpenIsRefused() throws {
        AssistiveCommandRouterProjectRoot.shared.set(nil)
        let center = NotificationCenter()
        let fired = MutexBox<Bool>(initialState: false)
        let token = center.addObserver(
            forName: .openFileInEditor,
            object: nil,
            queue: nil
        ) { _ in fired.withLock { $0 = true } }
        let url = try XCTUnwrap(URL(string: "burin://assistive/open-file?path=src/main.swift"))
        _ = AssistiveCommandRouter.route(url, notificationCenter: center)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(fired.withLock { $0 }, "open-file with no project must be refused")
        center.removeObserver(token)
    }

    // MARK: - F5: dictate never auto-submits

    func testDictateNeverHonorsSubmitParam() throws {
        let center = NotificationCenter()
        let expectation = expectation(description: "focus + insert")
        let token = center.addObserver(
            forName: .focusAIChatInput,
            object: nil,
            queue: nil
        ) { notification in
            // Even with submit=true, the userInfo must NOT carry any
            // submit signal — only insertText / appendText.
            let info = notification.userInfo ?? [:]
            XCTAssertEqual(info[AssistiveCommandUserInfoKey.insertText] as? String, "deploy production")
            XCTAssertNil(info["submit"])
            XCTAssertNil(info["autoSubmit"])
            expectation.fulfill()
        }
        let url = try XCTUnwrap(URL(string: "burin://assistive/dictate?text=deploy%20production&submit=true&auto_submit=1"))
        let handled = AssistiveCommandRouter.route(url, notificationCenter: center)
        XCTAssertTrue(handled)
        wait(for: [expectation], timeout: 1)
        center.removeObserver(token)
    }
}
