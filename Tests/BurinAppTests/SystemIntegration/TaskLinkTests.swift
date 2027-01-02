import AppKit
import BurinCore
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
        try closePane()
        try follow("burin://task?prompt=One")
        assertBoxShows("One")
        window.settle(1)
        XCTAssertFalse(wasSent, "a link sent its text")
    }

    /// The box is not on screen yet when these come.
    func testCommandLGivesAClosedChatTheKeyboard() throws {
        try openProject()
        try closePane()
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        typeIntoTheBox("Hi")
        assertBoxShows("Hi")
    }

    func testCommandLKeepsWhatIsTyped() throws {
        try openProject()
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        typeIntoTheBox("Hi")
        assertBoxShows("Hi")
        window.hosting.window?.makeFirstResponder(nil)
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        typeIntoTheBox(" there")
        assertBoxShows("Hi there")
    }

    /// A key can come in the same turn in which the box gets the keyboard.
    func testAFastFirstKeyKeepsWhatIsTyped() throws {
        try openProject()
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        typeIntoTheBox("Hi")
        assertBoxShows("Hi")
        let front = try XCTUnwrap(window.hosting.window)
        let box = try XCTUnwrap((front.firstResponder as? NSTextView)?.delegate as? NSTextField)
        front.makeFirstResponder(nil)
        window.services.putCaretAtEndOfMessageBox()
        front.makeFirstResponder(box)
        let field = try XCTUnwrap(box.currentEditor() as? NSTextView)
        XCTAssertEqual(field.selectedRange(), NSRange(location: 0, length: 2), "macOS no longer selects the text")
        // F13 types nothing itself, and reaches the app as any key does.
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{F710}", charactersIgnoringModifiers: "\u{F710}", isARepeat: false, keyCode: 105
        )))
        field.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        assertBoxShows("Hi!")
    }

    func testCommandLKeepsTheSelectionWhileTheBoxHasTheKeyboard() throws {
        try openProject()
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        typeIntoTheBox("Hi there")
        assertBoxShows("Hi there")
        window.settle(1.5)
        let field = try XCTUnwrap(window.hosting.window?.firstResponder as? NSTextView)
        field.setSelectedRange(NSRange(location: 0, length: 2))
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        window.settle(0.5)
        typeIntoTheBox("Hello")
        assertBoxShows("Hello there")
    }

    func testCommandLShowsAChatThatHasNoRoom() throws {
        try openProject()
        window.hosting.window?.setContentSize(MainWindowFramePolicy.minimumContentSize)
        window.settle(0.5)
        NotificationCenter.default.post(name: .toggleFileSidebar, object: window.services)
        XCTAssertTrue(window.wait { !hasBox }, "the files left room for the chat")
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        typeIntoTheBox("Hi")
        assertBoxShows("Hi")
    }

    func testAChatOpenedLaterDoesNotTakeTheKeyboard() throws {
        try openProject()
        try closePane()
        let start = Date.now
        window.services.messageBoxTime = { start }
        window.services.focusMessageBox(start: "/plan ")
        window.services.messageBoxTime = { start.addingTimeInterval(6) }
        NotificationCenter.default.post(name: .toggleSidebar, object: window.services)
        XCTAssertTrue(window.wait { hasBox }, "the pane never opened")
        window.settle(1)
        XCTAssertFalse(boxTexts.contains("/plan "), "an old command reached the box")
    }

    /// Each command waits five seconds of its own for the box.
    func testAnEarlierCommandDoesNotEndTheWaitOfALaterOne() throws {
        try openProject()
        try closePane()
        let start = Date.now
        window.services.messageBoxTime = { start }
        window.services.focusMessageBox()
        window.services.messageBoxTime = { start.addingTimeInterval(3) }
        window.services.focusMessageBox(start: "/plan ")
        window.services.messageBoxTime = { start.addingTimeInterval(6) }
        NotificationCenter.default.post(name: .toggleSidebar, object: window.services)
        assertBoxShows("/plan ")
    }

    func testPlanModeStartsAPlanOnlyInAnEmptyBox() throws {
        try openProject()
        try closePane()
        NotificationCenter.default.post(name: .startPlanMode, object: nil)
        assertBoxShows("/plan ")
        typeIntoTheBox("tests")
        assertBoxShows("/plan tests")

        // What is typed stays, and the keyboard comes back from elsewhere.
        window.hosting.window?.makeFirstResponder(nil)
        try follow("burin://assistive/start-plan")
        typeIntoTheBox(" first")
        window.settle(0.5)
        assertBoxShows("/plan tests first")
        XCTAssertFalse(wasSent, "Plan Mode sent something")
    }

    func testPlanModeWorksInAgentMode() throws {
        let setting = SettingsRegistry.agentModeEnabled.key
        let before = UserDefaults.standard.object(forKey: setting)
        defer { UserDefaults.standard.set(before, forKey: setting) }
        try openProject()
        UserDefaults.standard.set(true, forKey: setting)
        NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
        XCTAssertTrue(window.wait { window.services.commandViews[.saveAllFiles] == nil && hasBox }, "no agent mode")

        NotificationCenter.default.post(name: .startPlanMode, object: nil)
        assertBoxShows("/plan ")
        typeIntoTheBox("tests")
        assertBoxShows("/plan tests")
        window.hosting.window?.makeFirstResponder(nil)
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        typeIntoTheBox(" first")
        assertBoxShows("/plan tests first")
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

    private func closePane() throws {
        NotificationCenter.default.post(name: .toggleSidebar, object: window.services)
        XCTAssertTrue(window.wait { !hasBox }, "the pane never closed")
    }

    /// Waits for the keyboard to be in the message box, then types as a key
    /// does: at the caret, and over whatever is selected.
    private func typeIntoTheBox(_ text: String, line: UInt = #line) {
        var field: NSTextView? {
            let view = window.hosting.window?.firstResponder as? NSTextView
            return view is NativeEditorTextView ? nil : view
        }
        XCTAssertTrue(window.wait(10) { field != nil }, "the message box never got the keyboard", line: line)
        window.settle(0.2)
        field?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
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
