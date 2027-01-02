import AppKit
import BurinCore
import XCTest
@testable import BurinApp

/// A window in agent mode keeps the same work safe as one in the editor.
@MainActor
final class AgentModeWindowTests: XCTestCase {
    private var window: MountedEditorWindow!

    override func setUp() async throws {
        AccessibilityProbe.enable(for: self)
        UserDefaults.standard.set(true, forKey: SettingsRegistry.agentModeEnabled.key)
    }

    override func tearDown() async throws {
        window?.close()
        UnsavedChangesManager.shared.updateCrashCopies()
        window = nil
        UserDefaults.standard.set(false, forKey: SettingsRegistry.agentModeEnabled.key)
    }

    func testItOffersWhatACrashLeftAndRestoresItInTheEditor() throws {
        try openAfterACrash()
        try restore()
        XCTAssertFalse(SettingsRegistry.bool(for: SettingsRegistry.agentModeEnabled), "agent mode has no tabs to show it in")
    }

    func testTheEditorRestoresItToo() throws {
        UserDefaults.standard.set(false, forKey: SettingsRegistry.agentModeEnabled.key)
        try openAfterACrash()
        try restore()
    }

    /// Restoring changes the layout, and with it every view of the chat.
    func testRestoringLeavesAReplyBeingWrittenAlone() throws {
        try openAfterACrash()
        let conversation = window.services.conversation
        conversation.entries = [ChatEntry(kind: .userMessage, text: "question"), ChatEntry(kind: .assistantText, text: "half an")]
        conversation.runtimeState.isProcessing = true
        defer { conversation.runtimeState.isProcessing = false }
        let turn = conversation.executionGeneration

        try restore()
        window.settle(1)
        XCTAssertTrue(conversation.isProcessing, "the reply was stopped")
        XCTAssertEqual(conversation.executionGeneration, turn, "the rest of the reply would be dropped")
        XCTAssertEqual(conversation.entries.map(\.text), ["question", "half an"])
    }

    func testItShowsNewProject() throws {
        try open()
        NotificationCenter.default.post(name: .newProject, object: nil)
        XCTAssertTrue(window.wait { window.sheet != nil }, "New Project did nothing")
    }

    func testItFollowsATrustAnswer() throws {
        try open()
        defer { WorkspaceTrustStore.shared.forget(projectRoot: window.directory.path) }
        XCTAssertEqual(window.fileSystem.workspaceTrustLevel, .untrusted)
        NotificationCenter.default.post(name: .workspaceTrustGranted, object: window.directory.path)
        XCTAssertEqual(window.fileSystem.workspaceTrustLevel, .trusted)
    }

    func testItSavesTheConversationWhenBurinQuits() throws {
        try open()
        let conversation = window.services.conversation
        // As a first message does; a blank chat is not saved.
        conversation.ensureSavedConversation()
        let chat = try XCTUnwrap(conversation.savedChatID)
        conversation.entries = [ChatEntry(kind: .userMessage, text: "typed last")]
        func saved() -> [String] { conversation.chatHistory.restoreEntries(for: chat).map(\.text) }
        XCTAssertEqual(saved(), [])
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApplication.shared)
        XCTAssertEqual(saved(), ["typed last"])
    }

    private func openAfterACrash() throws {
        let earlierRun = CrashCopies(folder: URL(fileURLWithPath: BurinPlatformPaths.burinFile("recovery/unsaved")))
        addTeardownBlock { @MainActor in
            earlierRun.update([])
            earlierRun.finish()
        }
        try open { directory in
            let edited = DocumentModel(filePath: directory.appendingPathComponent("notes.txt").path)
            edited.projects = [directory.path]
            edited.change(to: "typed before the crash", basedOn: edited.content)
            earlierRun.update([edited])
            earlierRun.finish()
            edited.discardEdits()
        }
    }

    private func restore() throws {
        window.wait { window.sheet != nil }
        let sheet = try XCTUnwrap(window.sheet, "the unsaved text was never offered")
        let content = try XCTUnwrap(sheet.contentView)
        var button: NSAccessibilityProtocol?
        window.wait {
            content.layoutSubtreeIfNeeded()
            button = AccessibilityProbe.elements("Restore Selected", in: content)
                .first { $0.accessibilityRole() == .button && $0.isAccessibilityEnabled() }
            return button != nil
        }
        let texts = AccessibilityProbe.texts(in: content, inside: .infinite)
        XCTAssertEqual(button?.accessibilityPerformPress(), true, "no button to press; the sheet shows \(texts)")
        window.wait { window.services.selection.path == window.path("notes.txt") }
        XCTAssertEqual(window.services.documents[window.path("notes.txt")]?.content, "typed before the crash")
    }

    private func open(prepare: (URL) throws -> Void = { _ in }) throws {
        window = try MountedEditorWindow(files: ["notes.txt": "saved"], prepare: prepare)
        window.show()
        window.bringToFront()
        XCTAssertTrue(window.wait {
            window.services.conversation.projectRoot == window.directory.path
                && window.services.conversation.openingWorkspace == nil
        }, "the project never opened")
    }
}
