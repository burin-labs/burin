import AppKit
import XCTest
@testable import BurinApp

/// A task link only writes in the message box. A task the person starts, as in
/// Shortcuts, is sent.
@MainActor
final class TaskLinkTests: XCTestCase {
    private var window: MountedEditorWindow!

    override func tearDown() async throws {
        window?.services.conversation.cancelCurrentOperation()
        window?.close()
        window = nil
        try await super.tearDown()
    }

    func testATaskLinkFillsTheMessageBoxAndSendsNothing() throws {
        try openProject()
        try follow("burin://assistive/dictate?text=Mine")
        assertBoxShows("Mine")
        window.services.conversation.setAssistantAccess(.readOnly)

        try follow("burin://task?prompt=One")
        try follow("burin://run?text=Two&project=\(window.directory.path)")
        try follow("burin://agent?q=Three")
        assertBoxShows("Mine\nOne\nTwo\nThree")
        window.settle(1)
        XCTAssertFalse(wasSent, "a link sent its text")
        XCTAssertEqual(window.services.conversation.assistantAccess, .readOnly, "a link changed what the assistant may do")
    }

    func testATaskLinkOpensAClosedAssistantPane() throws {
        try openProject()
        NotificationCenter.default.post(name: .toggleSidebar, object: window.services)
        XCTAssertTrue(window.wait { !hasBox }, "the pane never closed")

        try follow("burin://task?prompt=One")
        assertBoxShows("One")
        window.settle(1)
        XCTAssertFalse(wasSent, "a link sent its text")
    }

    func testATaskFromShortcutsIsSent() throws {
        try openProject()
        Task {
            let task = RunBurinAgentTaskIntent()
            task.prompt = "Explain this"
            task.projectPath = nil
            do { _ = try await task.perform() } catch { XCTFail("the task was refused: \(error)") }
        }
        XCTAssertTrue(window.wait { wasSent }, "the task was not sent")
    }

    private func openProject() throws {
        window = try MountedEditorWindow(files: ["notes.txt": "notes"])
        let conversation = window.services.conversation
        XCTAssertTrue(window.wait(60) {
            conversation.projectRoot == window.directory.path && conversation.openingWorkspace == nil && hasBox
        }, "the project never finished opening")
        window.bringToFront()
    }

    private func follow(_ link: String) throws {
        let url = try XCTUnwrap(URL(string: link))
        if AssistiveCommandRouter.route(url) { return }
        SystemIntegrationActionDispatcher.dispatch(
            try XCTUnwrap(SystemIntegrationURLRouter.action(for: url)), activateApp: false
        )
    }

    private var wasSent: Bool {
        let conversation = window.services.conversation
        return conversation.admittingTurn || conversation.isProcessing
            || conversation.entries.contains { $0.kind == .userMessage }
    }

    private var hasBox: Bool { window.services.commandViews[.focusAIChatInput] != nil }

    /// Waits until the text field of the message box itself holds just `text`.
    private func assertBoxShows(_ text: String, line: UInt = #line) {
        func texts(in view: NSView) -> [String] {
            let own = (view as? NSTextField)?.stringValue ?? (view as? NSTextView)?.string
            return [own].compactMap { $0 } + view.subviews.flatMap(texts)
        }
        XCTAssertTrue(window.wait { texts(in: window.hosting).contains(text) }, "the message box never showed it", line: line)
    }
}
