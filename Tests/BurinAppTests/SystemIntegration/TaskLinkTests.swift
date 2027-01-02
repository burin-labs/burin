import AppKit
import XCTest
@testable import BurinApp

/// A link never sends anything, and never replaces what is typed in the message
/// box. A task the person starts, as in Shortcuts, is sent.
@MainActor
final class TaskLinkTests: XCTestCase {
    private var window: MountedEditorWindow!

    override func tearDown() async throws {
        window?.services.conversation.cancelCurrentOperation()
        window?.close()
        window = nil
        HandoffLaunchStore.shared.resetForTesting()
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

    /// A new kind of link does not compile without a row here.
    func testNoLinkSendsAnythingOrReplacesWhatIsTyped() throws {
        try openProject()
        var typed = "Mine"
        window.services.fillMessageBox(typed)
        assertBoxShows(typed)

        for kind in BurinLink.allCases {
            for (link, text) in try links(of: kind) {
                try follow(link)
                window.settle(0.2)
                if let text { typed += "\n" + text }
                assertBoxShows(typed, after: link)
                XCTAssertFalse(wasSent, "\(link) sent something")
            }
        }
        window.settle(1)
        XCTAssertFalse(wasSent, "a link sent something later")
    }

    /// Links of a kind, each with the text it adds to the message box.
    private func links(of kind: BurinLink) throws -> [(String, String?)] {
        let project = window.directory.path
        return switch kind {
        case .open: [("burin://open?path=\(project)", nil)]
        case .file, .openFile: [("burin://\(kind.rawValue)?path=\(project)/notes.txt&project=\(project)", nil)]
        case .task, .run, .agent: [("burin://\(kind.rawValue)?prompt=\(kind.rawValue)", kind.rawValue)]
        case .conversation: [("burin://conversation/\(UUID().uuidString)", nil)]
        // The project is open already. `testAHandoffFromTheTerminal...` opens it.
        case .handoff: try [terminalLink(to: project)].map { ($0, try handoffText($0)) }
        case .assistive, .accessibility, .command:
            AssistiveCommand.allCases.map { command in
                let link = "burin://\(kind.rawValue)/\(command.rawValue)"
                return switch command {
                case .dictate: (link + "?text=Said&append=false&submit=true", "Said")
                case .runLastBuild: (link, EditorServices.buildRequest)
                case .openFile: (link + "?path=notes.txt", nil)
                case .focusChat, .openCommandPalette, .openActionPalette, .openHome, .openSettings,
                     .nextTab, .previousTab, .startPlan: (link, nil)
                }
            }
        case .session, .attach: [("burin://\(kind.rawValue)/session/one?server=http://127.0.0.1:1&note=made-up", nil)]
        case .mcp: [("burin://mcp/oauth?state=unknown&code=one", nil)]
        }
    }

    /// An old link to the local agent server.
    func testALinkToTheRemovedServerSaysSoAndShowsNothingOfTheLink() throws {
        let before = Set(NotificationManager.shared.notifications.map(\.id))
        for link in ["burin://session/one?server=http://127.0.0.1:1&note=made-up", "burin://attach/session/one?note=made-up"] {
            BurinCodeApp.handleIncomingURL(try XCTUnwrap(URL(string: link)))
        }
        let added = NotificationManager.shared.notifications.filter { !before.contains($0.id) }
        XCTAssertFalse(added.isEmpty, "the link did nothing without a word")
        XCTAssertFalse("\(added)".contains("made-up"), "part of the link is shown")
        XCTAssertFalse("\(added)".contains("127.0.0.1"), "the address is shown")
    }

    func testAHandoffFromTheTerminalIsReadBeforeItIsSent() throws {
        let services = EditorServices()
        services.fillMessageBox("Mine")
        window = try MountedEditorWindow(files: ["notes.txt": "notes"], services: services) { folder in
            try self.follow(self.terminalLink(to: folder.path))
        }
        let summary = "Finish the parser.\n\n- keep \"quotes\", tabs\tand accents: é\n"
            + String(repeating: "word ", count: 800) + "\nThe last line."
        XCTAssertTrue(window.wait(60) { boxTexts.contains { $0.contains(summary) } }, "the handoff never showed whole")
        let text = try XCTUnwrap(boxTexts.first { $0.contains(summary) })
        XCTAssertTrue(text.hasPrefix("Mine\n"), "it replaced what was typed")
        XCTAssertTrue(text.contains("- continue the current TUI session context"), "what it asks to allow is not shown")
        window.settle(1)
        XCTAssertFalse(wasSent, "a link sent its text")
        let conversation = services.conversation
        XCTAssertTrue(conversation.transcriptStore.entries.isEmpty, "the chat holds text nobody sent")
        XCTAssertTrue(conversation.messageHistory.isEmpty, "the model would get text nobody sent")
    }

    func testAHandoffDuringAReplyLeavesTheReplyAlone() throws {
        try openProject()
        let conversation = window.services.conversation
        // As a message does. The saved chats may still be on their way.
        conversation.ensureSavedConversation()
        let chat = try XCTUnwrap(conversation.savedChatID)
        conversation.runtimeState.isProcessing = true
        defer { conversation.runtimeState.isProcessing = false }

        let link = try terminalLink(to: window.directory.path)
        try follow(link)
        assertBoxShows(try handoffText(link))
        window.settle(1)
        XCTAssertTrue(conversation.isProcessing, "the reply was stopped")
        XCTAssertEqual(conversation.savedChatID, chat, "the pane shows another chat than the reply's")
        XCTAssertEqual(
            conversation.chatHistory.conversations.map { "\($0.id) \($0.title)" }.filter { !$0.hasPrefix(chat.uuidString) }, [],
            "chats besides the reply's, \(chat)"
        )
        XCTAssertFalse(conversation.entries.contains { $0.kind == .userMessage }, "a link sent its text")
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
        BurinCodeApp.handleIncomingURL(try XCTUnwrap(URL(string: link)))
    }

    /// A link made by the terminal's own code, whose test checks the file.
    private func terminalLink(to folder: String) throws -> String {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/handoff-link-from-terminal.txt")
        let link = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let (start, code) = (link.prefix { $0 != "=" } + "=", link.drop { $0 != "=" }.dropFirst())
        var base64 = code.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        let envelope = try XCTUnwrap(Data(base64Encoded: base64).flatMap { String(bytes: $0, encoding: .utf8) })
        let moved = Data(envelope.replacingOccurrences(of: "/PROJECT", with: folder).utf8).base64EncodedString()
        return start + moved.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func handoffText(_ link: String) throws -> String {
        try XCTUnwrap(HandoffEnvelope.decode(fromDeepLink: XCTUnwrap(URL(string: link)))).message
    }

    private var wasSent: Bool {
        let conversation = window.services.conversation
        return conversation.admittingTurn || conversation.isProcessing
            || conversation.entries.contains { $0.kind == .userMessage }
    }

    private var hasBox: Bool { window.services.commandViews[.focusAIChatInput] != nil }

    /// Waits until the text field of the message box itself holds just `text`.
    private func assertBoxShows(_ text: String, after link: String = "", line: UInt = #line) {
        XCTAssertTrue(window.wait { boxTexts.contains(text) }, "the message box never showed it \(link)", line: line)
    }

    private var boxTexts: [String] {
        func texts(in view: NSView) -> [String] {
            let own = (view as? NSTextField)?.stringValue ?? (view as? NSTextView)?.string
            return [own].compactMap { $0 } + view.subviews.flatMap(texts)
        }
        return texts(in: window.hosting)
    }
}
