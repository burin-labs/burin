import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class KeybindingsManagerTests: XCTestCase {
    private var tempDirectory: URL!
    private var fileStore: KeybindingFileStore!

    override func setUp() async throws {
        try await super.setUp()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeybindingsManagerTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDirectory = base
        fileStore = KeybindingFileStore(filePath: base.appendingPathComponent("keybindings.json").path)
    }

    override func tearDown() async throws {
        if let directory = tempDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectory = nil
        fileStore = nil
        try await super.tearDown()
    }

    private func makeManager() -> KeybindingsManager {
        KeybindingsManager(fileStore: fileStore)
    }

    /// F9, as in VS Code and Cursor. Cmd+B is the menu's AI sidebar toggle and
    /// Cmd+\ is Split Editor Right; a menu key equivalent beats keyDown, so
    /// either would leave this action advertised but unreachable (#6246).
    func testDefaultToggleBreakpoint() {
        let manager = makeManager()
        let binding = manager.binding(for: .toggleBreakpoint)
        XCTAssertNotNil(binding)
        XCTAssertEqual(binding?.key, "f9")
        XCTAssertEqual(binding?.modifierFlags, [])
    }

    /// Cmd+L opens the chat and Cmd+K edits in place, matching Cursor and
    /// Windsurf. The mapping these replaced was inverted rather than merely
    /// different: Cmd+K means "edit in place" in Cursor and meant "open the
    /// chat" here, so the chord reached the wrong AI surface.
    func testDefaultAssistantBindings() {
        let manager = makeManager()

        XCTAssertEqual(manager.binding(for: .focusAIChat)?.key, "l")
        XCTAssertEqual(manager.binding(for: .focusAIChat)?.modifierFlags, [.command])
        XCTAssertEqual(manager.binding(for: .inlineAIEdit)?.key, "k")
        XCTAssertEqual(manager.binding(for: .inlineAIEdit)?.modifierFlags, [.command])
        XCTAssertEqual(manager.binding(for: .sendSelectionToAI)?.key, "l")
        XCTAssertEqual(manager.binding(for: .sendSelectionToAI)?.modifierFlags, [.command, .control])
        // Displaced by the chat taking Cmd+L.
        XCTAssertEqual(manager.binding(for: .selectLine)?.key, "i")
        XCTAssertEqual(manager.binding(for: .selectLine)?.modifierFlags, [.command, .shift])
    }

    /// Shift+Option+Down, as in VS Code's "Copy Line Down". Cmd+Control+D is
    /// the macOS system Look Up shortcut, live in every Cocoa text view
    /// including this editor, so it is not ours to bind.
    func testDefaultDuplicateLine() {
        let manager = makeManager()
        let binding = manager.binding(for: .duplicateLine)
        XCTAssertNotNil(binding)
        XCTAssertEqual(binding?.key, "down")
        XCTAssertEqual(binding?.modifierFlags, [.shift, .option])
    }

    func testDefaultMultiCursorBindings() {
        let manager = makeManager()

        XCTAssertEqual(manager.binding(for: .selectNextOccurrence)?.key, "d")
        XCTAssertEqual(manager.binding(for: .selectAllOccurrences)?.key, "l")
        XCTAssertEqual(manager.binding(for: .addCursorAbove)?.modifierFlags, [.command, .option])
        XCTAssertEqual(manager.binding(for: .addCursorBelow)?.modifierFlags, [.command, .option])
        XCTAssertEqual(manager.binding(for: .columnSelectAbove)?.modifierFlags, [.command, .option, .shift])
        XCTAssertEqual(manager.binding(for: .columnSelectBelow)?.modifierFlags, [.command, .option, .shift])
    }

    func testUpdateBindingRemovesConflict() {
        let manager = makeManager()
        // Command Palette is Cmd+P by default
        let existing = manager.binding(for: .commandPalette)
        XCTAssertNotNil(existing)

        // Rebind goto definition to the same key combo
        manager.updateBinding(action: .gotoDefinition, key: "p",
                            modifiers: .command)

        // Command palette binding should be removed (conflict)
        let removed = manager.binding(for: .commandPalette)
        XCTAssertNil(removed)

        let newBinding = manager.binding(for: .gotoDefinition)
        XCTAssertEqual(newBinding?.key, "p")
    }

    func testResetToDefaults() {
        let manager = makeManager()
        manager.updateBinding(action: .gotoDefinition, key: "z", modifiers: .command)
        XCTAssertEqual(manager.binding(for: .gotoDefinition)?.key, "z")

        manager.resetToDefaults()
        XCTAssertEqual(manager.binding(for: .gotoDefinition)?.key, "f12")
        XCTAssertFalse(fileStore.exists())
    }

    func testSingleHandProfileAppliesFunctionKeyShortcuts() {
        let manager = makeManager()

        manager.applySingleHandProfile()

        XCTAssertEqual(manager.binding(for: .commandPalette)?.key, "f6")
        XCTAssertEqual(manager.binding(for: .focusAIChat)?.key, "f7")
        XCTAssertEqual(manager.binding(for: .projectSearch)?.key, "f8")
        XCTAssertEqual(manager.binding(for: .nextTab)?.key, "f9")
        XCTAssertEqual(manager.binding(for: .previousTab)?.key, "f10")
        XCTAssertEqual(manager.binding(for: .save)?.key, "f11")
    }

    func testDisplayString() {
        let binding = Keybinding(key: "p", modifiers: NSEvent.ModifierFlags.command.rawValue, action: .commandPalette)
        XCTAssertTrue(binding.displayString.contains("\u{2318}"))
        XCTAssertTrue(binding.displayString.contains("P"))
    }

    func testDisplayStringMultipleModifiers() {
        let binding = Keybinding(key: "f",
                                modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue,
                                action: .projectSearch)
        let display = binding.displayString
        XCTAssertTrue(display.contains("\u{21E7}"))  // Shift
        XCTAssertTrue(display.contains("\u{2318}"))  // Command
        XCTAssertTrue(display.contains("F"))
    }

    func testDisplayStringUsesSymbolsForKeysWithoutALetter() throws {
        func display(_ key: String) throws -> String {
            let keystroke = try XCTUnwrap(CommandKey(key: key, flags: .command))
            return Keybinding(keystroke: keystroke, action: .commandPalette).displayString
        }
        XCTAssertEqual(try display("up"), "⌘↑")
        XCTAssertEqual(try display("enter"), "⌘↩")
        XCTAssertEqual(try display("plus"), "⌘+")
        XCTAssertEqual(try display("f8"), "⌘F8")
    }

    func testInvalidSavedBindingsFallbackToDefaults() throws {
        try Data("not-json".utf8).write(to: URL(fileURLWithPath: fileStore.filePath))
        let manager = makeManager()
        XCTAssertEqual(manager.binding(for: .gotoDefinition)?.key, "f12")
        XCTAssertFalse(manager.bindings.isEmpty)
    }

    func testVSCodeAliasResolvesOnPaste() throws {
        let payload = """
        [
          { "key": "ctrl+shift+p", "command": "workbench.action.showCommands" }
        ]
        """
        try payload.write(toFile: fileStore.filePath, atomically: true, encoding: .utf8)
        let manager = makeManager()
        let binding = manager.binding(for: .commandPalette)
        XCTAssertEqual(binding?.key, "p")
        XCTAssertEqual(binding?.modifierFlags, [.control, .shift])
    }

    func testRemovalEntryDropsDefault() throws {
        let payload = """
        [
          { "key": "cmd+p", "command": "-burin.openCommandPalette" }
        ]
        """
        try payload.write(toFile: fileStore.filePath, atomically: true, encoding: .utf8)
        let manager = makeManager()
        XCTAssertNil(manager.binding(for: .commandPalette))
    }

    func testLaterAdditionDisplacesExistingKeystroke() throws {
        let payload = """
        [
          { "key": "cmd+s", "command": "burin.gotoDefinition" }
        ]
        """
        try payload.write(toFile: fileStore.filePath, atomically: true, encoding: .utf8)
        let manager = makeManager()
        XCTAssertEqual(manager.binding(for: .gotoDefinition)?.key, "s")
        XCTAssertNil(manager.binding(for: .save))
        XCTAssertEqual(manager.matchAction(for: event("s", flags: .command)), .gotoDefinition)
    }

    private func event(_ characters: String, code: UInt16 = 0, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code
        )!
    }

    func testRemapReplacesDispatchAndSurvivesRestart() {
        let manager = makeManager()
        let original = event("", code: 122) // F1 is unassigned; F12 invokes definition.
        let oldKey = event("", code: 111)
        XCTAssertNil(manager.matchAction(for: original))
        XCTAssertEqual(manager.matchAction(for: oldKey), .gotoDefinition)
        manager.updateBinding(action: .gotoDefinition, key: "f1", modifiers: [])
        for current in [manager, makeManager()] {
            XCTAssertEqual(current.matchAction(for: original), .gotoDefinition)
            XCTAssertNil(current.matchAction(for: oldKey))
            XCTAssertEqual(current.bindings.filter { $0.action == .gotoDefinition }.count, 1)
        }
    }

    func testUnknownCommandCannotEraseWorkingShortcut() throws {
        for command in ["tui.cancel", "burin.clearCaches", "burin.newFile", "workbench.action.files.newUntitledFile"] {
            try fileStore.save([KeybindingEntry(key: "cmd+s", command: command)])
            let manager = makeManager()
            XCTAssertEqual(manager.matchAction(for: event("s", flags: .command)), .save)
            XCTAssertEqual(manager.userEntries.first?.command, command)
        }
    }

    func testAliasRemovalSuppressesCanonicalDefault() throws {
        try fileStore.save([KeybindingEntry(key: "cmd+s", command: "-workbench.action.files.save")])
        XCTAssertNil(makeManager().matchAction(for: event("s", flags: .command)))
    }

    func testRecordingAndDispatchShareNamedKeyTranslation() throws {
        let manager = makeManager()
        let codes: [UInt16] = [126, 125, 123, 124, 36, 76, 51, 117, 53, 48, 49, 115, 119, 116, 121, 122, 111]
        for code in codes {
            let recorded = event("\u{F700}", code: code, flags: [.control, .option])
            let key = try XCTUnwrap(CommandKey(event: recorded))
            manager.updateBinding(action: .gotoDefinition, key: key.key, modifiers: key.modifierFlags)
            XCTAssertEqual(manager.matchAction(for: recorded), .gotoDefinition, "key code \(code)")
            XCTAssertEqual(makeManager().matchAction(for: recorded), .gotoDefinition, "reloaded key code \(code)")
        }
        let f24 = event(String(UnicodeScalar(NSF24FunctionKey)!), code: 0, flags: .control)
        XCTAssertEqual(CommandKey(event: f24)?.key, "f24")
        manager.updateBinding(action: .gotoDefinition, key: "f24", modifiers: .control)
        XCTAssertEqual(manager.matchAction(for: f24), .gotoDefinition)
    }

    func testConditionalEntryIsVisibleButDoesNotFireUnconditionally() throws {
        try fileStore.save([KeybindingEntry(key: "f1", command: "burin.saveFile", when: "editorFocus")])
        let manager = makeManager()
        XCTAssertNil(manager.matchAction(for: event("", code: 122)))
        XCTAssertEqual(manager.inactiveEntries.map(\.reason), [.unsupportedCondition])
        XCTAssertEqual(manager.matchAction(for: event("s", flags: .command)), .save)
    }

    func testFailedReloadAndEditRetainWorkingStateAndAllowRepair() throws {
        let manager = makeManager()
        manager.updateBinding(action: .gotoDefinition, key: "f1", modifiers: [])
        try Data("broken".utf8).write(to: URL(fileURLWithPath: fileStore.filePath))
        manager.reloadFromDisk()
        XCTAssertNotNil(manager.errorMessage)
        XCTAssertEqual(manager.matchAction(for: event("", code: 122)), .gotoDefinition)
        manager.updateBinding(action: .gotoDefinition, key: "f3", modifiers: [])
        XCTAssertNotNil(manager.errorMessage)
        XCTAssertEqual(manager.binding(for: .gotoDefinition)?.key, "f1")
        XCTAssertTrue(manager.prepareFileForEditing())
        try fileStore.save([])
        manager.reloadFromDisk()
        XCTAssertNil(manager.errorMessage)
        XCTAssertEqual(manager.matchAction(for: event("", code: 111)), .gotoDefinition)
    }

    func testResetKeepsTerminalEntriesAndProfileRemovesOldTriggers() throws {
        let terminal = KeybindingEntry(key: "ctrl+x ctrl+e", command: "tui.prompt.launchEditor")
        try fileStore.save([terminal])
        let manager = makeManager()
        manager.applySingleHandProfile()
        XCTAssertNil(manager.matchAction(for: event("s", flags: .command)))
        XCTAssertEqual(manager.matchAction(for: event("", code: 103)), .save)
        manager.resetToDefaults()
        XCTAssertEqual(try fileStore.load(), [terminal])
        XCTAssertEqual(manager.matchAction(for: event("s", flags: .command)), .save)
    }

    func testRemappedApplicationActionsReachTheirNativeNotificationHandlers() throws {
        let routes: [(KeybindingAction, Notification.Name)] = [
            (.save, .saveFile), (.settings, .openSettings), (.openFolder, .openFolder),
            (.commandPalette, .commandPalette), (.projectSearch, .openProjectSearch),
            (.toggleTerminal, .toggleTerminal), (.closeTab, .closeTab),
            (.nextTab, .nextTab), (.previousTab, .previousTab), (.restartLSP, .restartCurrentLSP),
            (.focusAIChat, .focusAIChat), (.sendSelectionToAI, .sendSelectionToAI),
            (.inlineAIEdit, .inlineAIEdit), (.runLastBuild, .runLastBuildCommand)
        ]
        let manager = makeManager()
        let coordinator = NativeCodeEditorView.Coordinator(text: .constant(""), gutterData: GutterData())
        let textView = NSTextView()
        coordinator.keybindingsManager = manager
        let key = event("", code: 122, flags: [.control, .option])
        XCTAssertFalse(coordinator.handleKeyDown(key, in: textView))
        for (action, notification) in routes {
            manager.updateBinding(action: action, key: "f1", modifiers: [.control, .option])
            coordinator.keybindingsManager = makeManager()
            let received = expectation(forNotification: notification, object: nil)
            XCTAssertTrue(coordinator.handleKeyDown(key, in: textView), action.rawValue)
            wait(for: [received], timeout: 1)
        }
    }

    func testShiftedPlusUsesTheSameIdentityWhenRecordedImportedAndDispatched() throws {
        let key = event("+", code: 24, flags: [.command, .shift])
        XCTAssertEqual(CommandKey(event: key)?.formatted(), "shift+cmd+plus")
        let shortcut = "cmd+shift+plus"
        try fileStore.save([KeybindingEntry(key: shortcut, command: "burin.saveFile")])
        XCTAssertEqual(makeManager().matchAction(for: key), .save)
    }

    func testDefaultsLeaveSystemKeysAlone() {
        // Apple's list: next window, hide the Dock, hide, minimize, quit.
        let system: Set<String> = ["cmd+`", "alt+cmd+d", "cmd+h", "cmd+m", "cmd+q"]
        let taken = KeybindingsManager.defaults.map { $0.keystroke.formatted() }.filter(system.contains)
        XCTAssertEqual(taken, [])
        XCTAssertEqual(KeybindingsManager.defaultBinding(for: .toggleTerminal)?.keystroke.formatted(), "ctrl+`")
    }
}
