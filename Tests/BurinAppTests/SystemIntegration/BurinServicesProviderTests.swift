import AppKit
import XCTest
@testable import BurinApp

@MainActor
final class BurinServicesProviderTests: XCTestCase {
    private var previousProvider: (@MainActor () -> String?)?

    override func setUp() async throws {
        try await super.setUp()
        previousProvider = AssistiveCommandRouter.projectRootProvider
        AssistiveCommandRouter.projectRootProvider = { nil }
        SystemIntegrationActionHandler.shared.unregister()
        _ = SystemIntegrationActionQueue.shared.drain()
    }

    override func tearDown() async throws {
        if let previousProvider { AssistiveCommandRouter.projectRootProvider = previousProvider }
        previousProvider = nil
        SystemIntegrationActionHandler.shared.unregister()
        _ = SystemIntegrationActionQueue.shared.drain()
        try await super.tearDown()
    }

    func testOpenInBurinDispatchesSelectedFolder() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let pasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        pasteboard.clearContents()
        pasteboard.writeObjects([folder as NSURL])

        let handled = try await performServiceCall { provider, error in
            provider.openInBurin(pasteboard, userData: nil, error: error)
        }

        XCTAssertEqual(handled, [.openProject(path: folder.path)])
    }

    func testOpenInBurinDispatchesSelectedFileWithinBurinProject() async throws {
        let project = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sourceDirectory = project.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent(".burin", isDirectory: true),
            withIntermediateDirectories: true
        )
        let file = sourceDirectory.appendingPathComponent("main.swift")
        try "print(\"hi\")\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: project) }

        let pasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        pasteboard.clearContents()
        pasteboard.writeObjects([file as NSURL])

        let handled = try await performServiceCall { provider, error in
            provider.openInBurin(pasteboard, userData: nil, error: error)
        }

        XCTAssertEqual(handled, [.openFile(path: file.path, projectPath: project.path)])
    }

    func testRunBurinTaskOnSelectionDispatchesSelectedText() async throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        pasteboard.clearContents()
        pasteboard.setString("  Explain this code  ", forType: .string)

        let handled = try await performServiceCall { provider, error in
            provider.runBurinTaskOnSelection(pasteboard, userData: nil, error: error)
        }

        XCTAssertEqual(handled, [.runAgentTask(prompt: "Explain this code", projectPath: nil)])
    }

    /// Another app is in front when its Services menu is used.
    func testATaskFromAnotherAppGoesToTheProjectThatWasInFront() throws {
        AssistiveCommandRouter.projectRootProvider = try XCTUnwrap(previousProvider)
        var windows: [MountedEditorWindow] = []
        defer { for window in windows.reversed() { window.close() } }
        // One after the other: a window opens the project of the one made last.
        for _ in 1...2 {
            let window = try MountedEditorWindow()
            windows.append(window)
            XCTAssertTrue(window.wait(60) { window.services.conversation.projectRoot == window.directory.path }, "the project never opened")
        }
        windows[0].bringToFront()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApplication.shared)

        var handled: [SystemIntegrationAction] = []
        SystemIntegrationActionHandler.shared.register { handled.append($0) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        pasteboard.clearContents()
        pasteboard.setString("Explain this code", forType: .string)
        var error: NSString?
        BurinServicesProvider().runBurinTaskOnSelection(pasteboard, userData: nil, error: &error)
        XCTAssertTrue(windows[0].wait(10) { !handled.isEmpty }, "the task never arrived")
        XCTAssertEqual(handled, [.runAgentTask(prompt: "Explain this code", projectPath: windows[0].directory.path)])
    }

    private func performServiceCall(
        _ call: (BurinServicesProvider, AutoreleasingUnsafeMutablePointer<NSString?>) -> Void
    ) async throws -> [SystemIntegrationAction] {
        let provider = BurinServicesProvider()
        var handled: [SystemIntegrationAction] = []
        SystemIntegrationActionHandler.shared.register { action in
            handled.append(action)
        }

        var error: NSString?
        call(provider, &error)
        await Task.yield()

        XCTAssertNil(error)
        return handled
    }
}
