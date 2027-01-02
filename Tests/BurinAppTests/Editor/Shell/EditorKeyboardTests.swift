import AcceptanceSupport
import AppKit
import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

/// What a person types after choosing a file goes to that file, and what an
/// editor shows beside its text goes when the file or the caret does. The window
/// is never on screen; a list opens beside it, so this needs a login session.
@MainActor
final class EditorKeyboardTests: XCTestCase {
    private var window: MountedEditorWindow!
    private var laterNames: [String] = []
    private var beforeTheAnswer: () -> Void = {}

    override func tearDown() async throws {
        window?.close()
        window = nil
        LSPManager.shared.stopAll()
    }

    // MARK: - The keyboard goes to the file

    func testTypingGoesToAFileChosenInThePaletteOpenOrNot() throws {
        try openWindow()
        for isOpen in [false, true] {
            XCTAssertEqual(editorShowing("other.go") != nil, isOpen)
            NotificationCenter.default.post(name: .commandPalette, object: nil)
            TestWait.until("the palette's field") { self.field()?.currentEditor() != nil }
            let editor = try XCTUnwrap(field()?.currentEditor() as? NSTextView)
            editor.insertText("other", replacementRange: editor.selectedRange())
            TestWait.until("the file in the list") {
                !AccessibilityProbe.elements(L10n.CommandPaletteExt.openFile("other.go"), in: self.window.hosting).isEmpty
            }
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try expectTypingGoesTo("other.go")

            // The palette must not take the keyboard with it when it goes.
            TestWait.until("the palette gone") { self.field() == nil }
            window.settle(0.1)
            XCTAssertTrue(hasKeyboard(editorShowing("other.go")), "already open: \(isOpen)")
        }
    }

    func testTypingGoesToTheTabThatWasChosen() throws {
        try openWindow(showing: ["main.go", "other.go"])
        NotificationCenter.default.post(name: .nextTab, object: nil)
        try expectTypingGoesTo("main.go")
        NotificationCenter.default.post(name: .previousTab, object: nil)
        try expectTypingGoesTo("other.go")

        // A tab switches when pressed, not when let go.
        try send([.leftMouseDown], toTab: "main.go")
        XCTAssertEqual(window.services.selection.path, window.path("main.go"))
        try send([.leftMouseUp], toTab: "main.go")
        try expectTypingGoesTo("main.go")

        NotificationCenter.default.post(name: .closeTab, object: nil)
        try expectTypingGoesTo("other.go")
    }

    func testATabStillSwitchesAfterItWasDraggedAndDroppedNowhere() throws {
        try openWindow(showing: ["main.go", "other.go"])
        // The system's own drag takes over, and no release reaches the tab.
        try send([.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseDragged], toTab: "main.go")
        XCTAssertEqual(window.services.selection.path, window.path("main.go"))
        window.settle(0.5)
        window.services.selection.path = window.path("other.go")
        TestWait.until("the other file") { self.editorShowing("other.go") != nil }

        try click("main.go")
        XCTAssertEqual(window.services.selection.path, window.path("main.go"), "the tab ignored the click")
    }

    func testAFileChosenInTheSidebarTakesTypingAndADoubleClickKeepsItsTab() throws {
        try openWindow()
        try chooseInSidebar("other.go")
        try chooseInSidebar("third.go")
        TestWait.until("the preview tab replaced") { self.frameOfTab("other.go") == nil }

        for _ in 1...2 { try click("third.go") }
        try chooseInSidebar("other.go")
        TestWait.until("the tab replaced after two separate clicks") { self.frameOfTab("third.go") == nil }
        try chooseInSidebar("third.go")
        // A slow double click. System Settings decides how slow one may be, and
        // the event says whether this is one.
        try send([.leftMouseDown, .leftMouseUp], toTab: "third.go", clicks: 2, apart: 0.5)
        try chooseInSidebar("other.go")
        XCTAssertNotNil(frameOfTab("third.go"), "the double click did not keep the tab")
        try expectTypingGoesTo("other.go")
    }

    func testTypingGoesToAChosenSymbolAndToWhereTheCaretWas() throws {
        try openWindow()
        TestWait.until("the outline") { !self.elements("Jump to symbol beta").isEmpty }
        _ = elements("Jump to symbol beta").first?.accessibilityPerformPress()
        try expectTypingGoesTo("main.go", at: ("func alpha() {}\n\n\n" as NSString).length)

        // A definition in a file that isn't open.
        editorShowing("main.go")?.editorCoordinator?.editorActionHandler?(.openFile(path: window.path("other.go"), line: 3))
        TestWait.until("the definition's line") { self.editorShowing("other.go")?.selectedRange().location == 15 }
        try expectTypingGoesTo("other.go", at: 15)

        NotificationCenter.default.post(name: .nextTab, object: nil)
        TestWait.until("the first file") { self.editorShowing("main.go") != nil }
        for (place, isLeftFromTheChat) in [(9, false), (4, true)] {
            try leaveMainFile {
                $0.setSelectedRange(NSRange(location: place, length: 0))
                if isLeftFromTheChat { _ = self.emptyField() }
            }
            NotificationCenter.default.post(name: .nextTab, object: nil)
            try expectTypingGoesTo("main.go", at: place)
        }
    }

    func testAShortFileFillsThePaneAndANewOneTakesAClickAnywhere() throws {
        try openWindow()
        let short = try XCTUnwrap(editorShowing("main.go"))
        let shortPane = try XCTUnwrap(short.enclosingScrollView)
        for height in [500, 900] as [CGFloat] {
            let old = shortPane.contentView.bounds.height
            window.hosting.frame.size.height = height
            TestWait.until("the new height") {
                self.window.hosting.layoutSubtreeIfNeeded()
                return shortPane.contentView.bounds.height != old
            }
            window.settle(0.1)
            let visible = shortPane.contentView.bounds.height
            XCTAssertEqual(shortPane.documentView?.frame.height ?? 0, visible, accuracy: 0.5, "in a window \(height) high")
            XCTAssertEqual(short.frame.height, visible, accuracy: 0.5, "in a window \(height) high")
        }

        _ = elements(L10n.TabBar.createNewFile).first?.accessibilityPerformPress()
        TestWait.until("the new file") { self.window.services.selection.path != self.window.path("main.go") }
        let name = URL(fileURLWithPath: try XCTUnwrap(window.services.selection.path)).lastPathComponent
        TestWait.until("its editor") { self.editorShowing(name) != nil }
        try expectTypingGoesTo(name)
        let editor = try XCTUnwrap(editorShowing(name))
        let pane = try XCTUnwrap(editor.enclosingScrollView)
        let middle = pane.convert(CGPoint(x: pane.bounds.midX, y: pane.bounds.midY), to: nil)
        let hit = window.hosting.window?.contentView?.superview?.hitTest(middle)
        XCTAssertTrue(hit === editor, "a click in the middle goes to \(String(describing: hit)), the text is \(editor.frame)")
    }

    // MARK: - An inline edit has the keyboard until it ends

    /// The editor kept it, so the first letter replaced the code to be edited.
    func testTypingAfterTheCommandGoesToTheInlineEdit() throws {
        try openWindow()
        window.show()
        let editor = try XCTUnwrap(editorShowing("main.go")), text = editor.string
        let host = try XCTUnwrap(editor.window)
        let selection = (text as NSString).range(of: "func alpha() {}")
        host.makeFirstResponder(editor)
        editor.setSelectedRange(selection)
        for wish in ["make it longer", "a second try"] {
            NotificationCenter.default.post(name: .inlineAIEdit, object: nil)
            XCTAssertFalse(hasKeyboard(editor), "a letter typed now would replace the code")
            TestWait.until("the field with the keyboard", limit: 10, lastSeen: "\(String(describing: host.firstResponder))") {
                window.hosting.layoutSubtreeIfNeeded()
                return fieldBeingEdited != nil
            }
            for letter in wish {
                (host.firstResponder as? NSTextView)?.insertText(String(letter), replacementRange: NSRange(location: NSNotFound, length: 0))
                window.settle(0.02)
            }
            XCTAssertEqual(fieldBeingEdited?.stringValue, wish)
            XCTAssertEqual(editor.string, text, "the file got the letters")

            host.firstResponder?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            TestWait.until("the field gone", limit: 10) { self.field() == nil }
            XCTAssertTrue(hasKeyboard(editor))
            XCTAssertEqual(editor.selectedRange(), selection)
        }
        XCTAssertEqual(window.services.documents[window.path("main.go")]?.content, text)
    }

    private var fieldBeingEdited: NSTextField? {
        (window.hosting.window?.firstResponder as? NSTextView)?.delegate as? NSTextField
    }

    // MARK: - The keyboard stays

    func testAMessageBeingWrittenKeepsTheKeyboard() throws {
        try openWindow()
        let (root, oldProvider) = (window.path(""), AssistiveCommandRouter.projectRootProvider)
        AssistiveCommandRouter.projectRootProvider = { root }
        defer { AssistiveCommandRouter.projectRootProvider = oldProvider }
        let chat = emptyField()
        func expectChatKeepsIt(while name: String, _ message: String, line: UInt = #line) {
            TestWait.until(name, line: line) { self.editorShowing(name) != nil }
            window.settle(0.3)
            XCTAssertNotNil(chat.currentEditor(), message, line: line)
        }

        // An agent's file never takes it, even from an empty field. The status
        // bar names that file's caret all the same.
        try XCTUnwrap(editorShowing("main.go")).setSelectedRange(NSRange(location: 20, length: 0))
        XCTAssertNotEqual(window.services.caret.position.line, 1)
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": window.path("other.go")])
        expectChatKeepsIt(while: "other.go", "the agent's file took the keyboard")
        XCTAssertEqual(window.services.caret.position, .init(line: 1, column: 1))

        chat.currentEditor()?.insertText("half a message")
        XCTAssertTrue(AssistiveCommandRouter.route(try XCTUnwrap(URL(string: "burin://assistive/open-file?path=third.go"))))
        expectChatKeepsIt(while: "third.go", "the link cut off a message")
        NotificationCenter.default.post(name: .nextTab, object: nil)
        expectChatKeepsIt(while: "main.go", "switching tabs cut off a message")

        // Without a message, a link and a tab do take it.
        chat.stringValue = ""
        XCTAssertTrue(AssistiveCommandRouter.route(try XCTUnwrap(URL(string: "burin://assistive/open-file?path=other.go"))))
        try expectTypingGoesTo("other.go")
        window.hosting.window?.makeFirstResponder(chat)
        XCTAssertNotNil(chat.currentEditor())
        NotificationCenter.default.post(name: .nextTab, object: nil)
        try expectTypingGoesTo("third.go")
    }

    // MARK: - What floats beside the text

    func testWhatFloatsBesideTheTextGoesWithItsPlaceAndItsFile() throws {
        try openWindow(showing: ["other.go", "main.go"])
        try autoreleasepool {
            let coordinator = try showCompletions()
            XCTAssertEqual(completionLists.count, 1)
            editorShowing("main.go")?.setSelectedRange(NSRange(location: 0, length: 0))
            XCTAssertFalse(coordinator.autocompletePopup.isVisible, "the caret is elsewhere")

            _ = try showCompletions()
            XCTAssertNotNil(emptyField().currentEditor())
            XCTAssertFalse(coordinator.autocompletePopup.isVisible, "the keyboard is elsewhere")
        }

        try leaveMainFile { _ in
            _ = try self.showCompletions()
            XCTAssertEqual(self.completionLists.count, 1)
        }
        XCTAssertEqual(completionLists.count, 0, "the old file's list is over the new one")
        TestWait.until("the new file's caret in the status bar", lastSeen: "\(window.services.caret.position)") {
            self.window.services.caret.position == .init(line: 1, column: 1)
        }

        // The pointer opens the documentation box, wherever the keyboard is.
        NotificationCenter.default.post(name: .nextTab, object: nil)
        TestWait.until("the first file") { self.editorShowing("main.go") != nil }
        try leaveMainFile { _ in
            _ = self.emptyField()
            HoverTooltipWindow.show(markdown: "Says what alpha does.", at: .zero, in: try XCTUnwrap(self.window.hosting.window))
            XCTAssertNotNil(HoverTooltipWindow.current)
        }
        XCTAssertNil(HoverTooltipWindow.current, "the old file's box is over the new one")
        HoverTooltipWindow.dismiss()
    }

    func testALateAnswerOpensNoList() throws {
        try openWindow(showing: ["other.go", "main.go"])
        let server = window.directory.appendingPathComponent("bin/gopls").path
        let editor = try XCTUnwrap(editorShowing("main.go"))
        let coordinator = try XCTUnwrap(editor.editorCoordinator)
        func askWhileTheServerHolds() throws {
            try? FileManager.default.removeItem(atPath: server + ".asked")
            XCTAssertTrue(FileManager.default.createFile(atPath: server + ".holding", contents: nil))
            typeTheStartOfAName(in: editor)
            TestWait.until("the question at the server") { FileManager.default.fileExists(atPath: server + ".asked") }
        }

        // Accepting an entry would replace only the part of the word before the caret.
        try askWhileTheServerHolds()
        editor.setSelectedRange(NSRange(location: editor.selectedRange().location - 2, length: 0))
        try FileManager.default.removeItem(atPath: server + ".holding")
        // The server answers in order, so the list's answer is here before this one.
        Task { laterNames = await LSPManager.shared.completions(path: window.path("main.go"), line: 0, character: 0).map(\.label) }
        TestWait.until("a later answer") { !self.laterNames.isEmpty }
        window.settle(0.2)
        XCTAssertFalse(coordinator.autocompletePopup.isVisible, "the list opened for another place in the word")

        try askWhileTheServerHolds()
        NotificationCenter.default.post(name: .nextTab, object: nil)
        TestWait.until("the other file") { self.editorShowing("other.go") != nil }
        try FileManager.default.removeItem(atPath: server + ".holding")
        TestWait.until("a later answer") { !self.elements("Jump to symbol gamma").isEmpty }
        window.settle(0.2)
        XCTAssertFalse(coordinator.autocompletePopup.isVisible, "the old file's list opened over the new one")
    }

    func testALateSuggestionIsNotShownAwayFromTheCaret() throws {
        let key = "enableGhostText"
        let old = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(old, forKey: key) }
        try openWindow()
        let editor = try XCTUnwrap(editorShowing("main.go"))
        let coordinator = try XCTUnwrap(editor.editorCoordinator)
        let telemetry = GhostTextTelemetry()
        let route = CompletionModelSettings.route()
        coordinator.ghostTextService = GhostTextService(
            telemetry: telemetry,
            recorder: InlineCompletionReplayRecorder(sessionID: "late", eventStore: InlineCompletionEventStore()),
            provider: SuggestionProvider(modelID: route.modelID, providerName: route.providerName) { [weak self] in self?.beforeTheAnswer() }
        )
        func typeAndWaitForTheAnswer(_ text: String) {
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            let answers = telemetry.snapshot.shownCount
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            // Counts only a real answer, not one that missed the time limit.
            TestWait.until("the answer", lastSeen: "\(telemetry.snapshot)") { telemetry.snapshot.shownCount > answers }
            // It goes to the editor through the main queue, ahead of this.
            var hasArrived = false
            DispatchQueue.main.async { hasArrived = true }
            TestWait.until("the answer at the editor") { hasArrived }
        }
        editor.window?.makeFirstResponder(editor)

        typeAndWaitForTheAnswer("\n(")
        XCTAssertEqual(coordinator.ghostText, "suggested", "the caret is at \(editor.selectedRange())")
        beforeTheAnswer = { editor.setSelectedRange(NSRange(location: 0, length: 0)) }
        typeAndWaitForTheAnswer("(")
        XCTAssertEqual(editor.selectedRange().location, 0)
        XCTAssertNil(coordinator.ghostText, "the suggestion is where the caret was")
        XCTAssertNil(coordinator.ghostTextOverlay)
    }

    // MARK: -

    private func openWindow(showing names: [String] = ["main.go"]) throws {
        AccessibilityProbe.enable(for: self)
        window = try MountedEditorWindow(files: [
            "main.go": "func alpha() {}\n\n\nfunc beta() {}\n", "other.go": "package other\n\n\nfunc gamma() {}\n",
            "third.go": "package third\n"
        ]) { directory in
            let bin = directory.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../Fixtures/lsp-outline-server.py").standardizedFileURL
            try FileManager.default.copyItem(at: fixture, to: bin.appendingPathComponent("gopls"))
            WorkspaceTrustStore().setTrustLevel(.trusted, forProjectRoot: directory.path)
        }
        TestWait.until("the project") { self.window.services.conversation.projectRoot == self.window.directory.path }
        for name in names {
            NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": window.path(name)])
            TestWait.until(name) { self.editorShowing(name) != nil }
        }
        window.settle(0.5)
    }

    /// Keeps nothing of the editor: in the app, SwiftUI alone holds its parts.
    private func leaveMainFile(after prepare: (NativeEditorTextView) throws -> Void) throws {
        try autoreleasepool { try prepare(try XCTUnwrap(editorShowing("main.go"))) }
        NotificationCenter.default.post(name: .nextTab, object: nil)
        TestWait.until("the other file") { self.editorShowing("other.go") != nil && self.editorShowing("main.go") == nil }
    }

    private var completionLists: [NSWindow] {
        NSApp.windows.filter { $0.isVisible && $0.contentView is NSHostingView<AutocompleteListView> }
    }

    private func elements(_ label: String) -> [NSAccessibilityProtocol] {
        window.hosting.layoutSubtreeIfNeeded()
        return AccessibilityProbe.elements(label, in: window.hosting)
    }

    private func chooseInSidebar(_ name: String) throws {
        let label = L10n.Accessibility.file(name)
        TestWait.until("the file in the sidebar") { !self.elements(label).isEmpty }
        _ = elements(label).first?.accessibilityPerformPress()
        TestWait.until(name) { self.editorShowing(name) != nil }
    }

    private func click(_ tab: String) throws { try send([.leftMouseDown, .leftMouseUp], toTab: tab) }

    /// Each drag event is 30 points further down, off the tab bar. The window
    /// routes the press to its control even when the app is in the background.
    private func send(_ types: [NSEvent.EventType], toTab name: String, clicks: Int = 1, apart pause: TimeInterval = 0) throws {
        window.takePresses()
        let host = try XCTUnwrap(window.hosting.window)
        TestWait.until("the tab") { self.frameOfTab(name) != nil }
        let tab = try XCTUnwrap(frameOfTab(name))
        var place = host.convertPoint(fromScreen: CGPoint(x: tab.midX, y: tab.midY))
        for (click, type) in (1...clicks).flatMap({ click in types.map { (click, $0) } }) {
            if type == .leftMouseDragged { place.y -= 30 }
            if click > 1, type == .leftMouseDown { window.settle(pause) }
            host.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: host.windowNumber, context: nil, eventNumber: 0, clickCount: click, pressure: 1
            )))
            // AppKit tracks the drag inside the next run loop turn. Give it
            // the release it would otherwise wait for from a real mouse.
            if type == .leftMouseDragged {
                NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: .leftMouseUp, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: host.windowNumber, context: nil, eventNumber: 0, clickCount: click, pressure: 0
                )), atStart: true)
            }
            window.settle(0.1)
        }
        window.settle(0.1)
    }

    /// The breadcrumbs and the sidebar show the name too, below the tab bar.
    private func frameOfTab(_ name: String) -> CGRect? {
        func search(_ node: Any) -> [CGRect] {
            guard let node = node as? NSObject, node.responds(to: #selector(NSView.accessibilityChildren)) else { return [] }
            let element = unsafeBitCast(node, to: NSAccessibilityProtocol.self)
            let isNamed = element.accessibilityLabel() == name || element.accessibilityValue() as? String == name
            return (isNamed ? [element.accessibilityFrame()] : []) + (element.accessibilityChildren() ?? []).flatMap(search)
        }
        window.hosting.layoutSubtreeIfNeeded()
        guard let host = window.hosting.window else { return nil }
        let top = host.convertToScreen(window.hosting.convert(window.hosting.bounds, to: nil)).maxY
        return search(window.hosting).first { $0.width > 0 && top - $0.midY < WorkbenchHeader.height }
    }

    private func views<View: NSView>(_ type: View.Type) -> [View] {
        func search(_ view: NSView) -> [View] { [view as? View].compactMap { $0 } + view.subviews.flatMap(search) }
        window.hosting.layoutSubtreeIfNeeded()
        return search(window.hosting)
    }

    private func field() -> CommandPaletteNSTextField? { views(CommandPaletteNSTextField.self).first }

    private func editorShowing(_ name: String) -> NativeEditorTextView? {
        views(NativeEditorTextView.self).first { $0.editorCoordinator?.filePath == window.path(name) }
    }

    private func hasKeyboard(_ editor: NativeEditorTextView?) -> Bool {
        guard let editor else { return false }
        return editor.window?.firstResponder === editor
    }

    private func expectTypingGoesTo(_ name: String, at place: Int = 0, line: UInt = #line) throws {
        TestWait.until("the keyboard in \(name)", limit: 10, line: line, lastSeen: "\(String(describing: window.hosting.window?.firstResponder))") {
            self.hasKeyboard(self.editorShowing(name))
        }
        let editor = try XCTUnwrap(editorShowing(name), line: line)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: place, length: 0), line: line)
        (editor.window?.firstResponder as? NSTextView)?.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        let document = try XCTUnwrap(window.services.documents[window.path(name)], line: line)
        XCTAssertEqual((document.content as NSString).substring(with: NSRange(location: place, length: 1)), "x", line: line)
        document.discardEdits()
        TestWait.until("the text as it was", line: line) { editor.string == document.content }
        editor.setSelectedRange(NSRange(location: place, length: 0))
    }

    /// Stands in for the chat: a field of the same window, with the keyboard.
    private func emptyField() -> NSTextField {
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 200, height: 24))
        window.hosting.addSubview(field)
        window.hosting.window?.makeFirstResponder(field)
        return field
    }

    private func typeTheStartOfAName(in editor: NativeEditorTextView, line: UInt = #line) {
        TestWait.until("the language server", line: line) { !self.elements("Jump to symbol beta").isEmpty }
        editor.window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText("\nalph", replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func showCompletions(line: UInt = #line) throws -> NativeCodeEditorView.Coordinator {
        let editor = try XCTUnwrap(editorShowing("main.go"))
        let coordinator = try XCTUnwrap(editor.editorCoordinator)
        typeTheStartOfAName(in: editor, line: line)
        TestWait.until("the completion list", line: line) { coordinator.autocompletePopup.isVisible }
        return coordinator
    }
}

private struct SuggestionProvider: GhostTextProvider {
    let modelID: String
    let providerName: String
    let beforeTheAnswer: @MainActor () -> Void

    func complete(prefix: String, suffix: String, language: String, path: String) async -> GhostTextCompletion? {
        // Not awaited: on a busy main thread the editor's time limit would pass
        // first. The answer needs that thread too, and comes after this.
        DispatchQueue.main.async { beforeTheAnswer() }
        return GhostTextCompletion(suggestion: "suggested", provider: providerName, model: modelID, usage: .noInference)
    }
}
