import AcceptanceSupport
import AppKit
import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

/// Builds the menus and reads the AppKit items back, so a key a person sees is
/// checked against the command it runs.
@MainActor
final class MenuCommandTests: XCTestCase {
    private struct Item: Equatable {
        let title: String
        let key: String
        let modifiers: NSEvent.ModifierFlags
        let isEnabled: Bool
    }

    func testFindGoAndDebugMenusShowTheKeysThatWork() throws {
        let edit = try items(EditMenuItems())
        XCTAssertEqual(key("Find Next", in: edit), "g command")
        XCTAssertEqual(key("Find Previous", in: edit), "g command shift")
        XCTAssertEqual(key("Toggle Comment", in: edit), "/ command")
        XCTAssertEqual(key("Rename Symbol...", in: edit), "F2")
        XCTAssertEqual(key("Fold", in: edit), "] command option")

        let go = try items(GoMenuItems())
        XCTAssertEqual(key("Go to Line...", in: go), "g control")
        XCTAssertEqual(key("Go to Definition", in: go), "F12")

        let debug = try items(DebugMenuItems())
        XCTAssertEqual(key("Continue", in: debug), "F5")
        XCTAssertEqual(key("Step Over", in: debug), "F6")
        XCTAssertEqual(key("Step Into", in: debug), "F7")
        XCTAssertEqual(key("Step Out", in: debug), "F8")
        XCTAssertEqual(key("Stop", in: debug), "F5 shift")
        XCTAssertEqual(key("Toggle Breakpoint", in: debug), "F9")

        let file = try items(FileMenuItems())
        XCTAssertEqual(file.first?.title, L10n.Menu.newWindow)
        XCTAssertEqual(key("New File", in: file), "n command")

        let bound = try allItems().filter { !$0.key.isEmpty }.map { "\($0.key)\($0.modifiers.rawValue)" }
        XCTAssertGreaterThan(bound.count, 50)
        XCTAssertEqual(Set(bound).count, bound.count, "two items share a key")
    }

    /// A command that no view takes would stay dim for good.
    func testItemsAreDimOnlyWhileTheirCommandCanDoNothing() throws {
        let window = try MountedEditorWindow(files: ["a.swift": "let a = 1\n"])
        defer { window.close() }
        try waitUntil(.gitCommit, isEnabled: true)
        try waitUntil(.saveFile, isEnabled: false)
        try waitUntil(.findInFile, isEnabled: false)

        window.open("a.swift")
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
        // These wait for a recent project or the debugger.
        let waiting: Set = [
            L10n.Menu.noRecentProjects, L10n.Debug.restart,
            "Continue", "Pause", "Step Over", "Step Into", "Step Out", "Stop"
        ]
        func dim() -> [String] {
            ((try? allItems()) ?? []).filter { !$0.isEnabled && !waiting.contains($0.title) }.map(\.title)
        }
        TestWait.until("every other item usable", lastSeen: "dim: \(dim())") { dim().isEmpty }
        let missing = PaletteAction.allActions.filter { !MenuCommand.isTaken($0.notification) }.map(\.id)
        XCTAssertEqual(missing, ["quickSteer"], "the palette leaves these out; only agent mode can steer")

        // Each half of a split editor can be searched, and one is enough.
        let split = window.services.selection.splitState
        NotificationCenter.default.post(name: .splitEditorRight, object: nil)
        TestWait.until("both halves") { window.textViews.count == 2 }
        split.closePane(split.focusedPane)
        TestWait.until("one half") { window.textViews.count == 1 }
        window.settle(0.2)
        try waitUntil(.findInFile, isEnabled: true)

        NotificationCenter.default.post(name: .closeTab, object: nil)
        try waitUntil(.saveFile, isEnabled: false)
        try waitUntil(.findInFile, isEnabled: false)
        try waitUntil(.gitCommit, isEnabled: true)
    }

    func testRunConfigurationsNeedAProject() throws {
        let window = try MountedEditorWindow(opensProject: false)
        defer { window.close() }
        let windows = ProjectWindows.shared
        TestWait.until("the menu reflects this window") {
            windows.frontServices === window.services
                && windows.commands == Set(window.services.commandViews.keys)
                && MenuCommand.isTaken(.toggleSidebar)
        }
        XCTAssertFalse(MenuCommand.isTaken(.runSelectedConfiguration))
        XCTAssertFalse(MenuCommand.isTaken(.editRunConfigurations), "it would open an empty sheet")

        window.fileSystem.openFolder(at: window.directory.path)
        TestWait.until("both usable with a project") {
            MenuCommand.isTaken(.runSelectedConfiguration) && MenuCommand.isTaken(.editRunConfigurations)
        }
    }

    func testCommandsOfTheEditorAreDimInAgentMode() throws {
        let setting = SettingsRegistry.agentModeEnabled.key
        let before = UserDefaults.standard.object(forKey: setting)
        defer { UserDefaults.standard.set(before, forKey: setting) }
        let window = try MountedEditorWindow(files: ["a.swift": "let a = 1\n"])
        defer { window.close() }
        window.settle(1)
        window.open("a.swift")
        try waitUntil(.saveFile, isEnabled: true)

        UserDefaults.standard.set(true, forKey: setting)
        NotificationCenter.default.post(name: .toggleAgentMode, object: nil)
        try waitUntil(.saveFile, isEnabled: false)
        try waitUntil(.gitCommit, isEnabled: false)
        try waitUntil(.openFolder, isEnabled: true)
        // It also closes Settings and other windows.
        try waitUntil(.closeTab, isEnabled: true)
    }

    func testStepItemsWaitForAPausedSession() throws {
        let debugger = DebugManager.shared
        let wasDebugging = debugger.isDebugging
        defer { debugger.isDebugging = wasDebugging }
        debugger.isDebugging = false
        XCTAssertEqual(try enabled(["Step Over", "Pause", "Stop"]), [])
        debugger.isDebugging = true
        XCTAssertEqual(try enabled(["Step Over", "Pause", "Stop"]), ["Pause", "Stop"])
    }

    func testARemappedCommandShowsItsNewKeyInTheMenu() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = KeybindingsManager(fileStore: KeybindingFileStore(filePath: directory.appendingPathComponent("keybindings.json").path))
        let rename = CommandMenuItem(name: .renameSymbol, defaultKey: CommandKey(key: "f2"), keybindings: manager)
        XCTAssertEqual(try items(rename).first.map(describe), "F2")
        manager.updateBinding(action: .renameSymbol, key: "r", modifiers: [.command, .control])
        XCTAssertEqual(try items(rename).first.map(describe), "r command control")

        // The one-handed preset gives F6 away, so Step Over stops showing it.
        manager.applySingleHandProfile()
        let step = CommandMenuItem(name: .debugStepOver, defaultKey: CommandKey(key: "f6"), keybindings: manager)
        XCTAssertEqual(try items(step).first?.key, "")
    }

    func testEveryCommandRunsSomewhere() {
        let textView = NSTextView()
        textView.string = "let a = 1\nlet b = 2\n"
        let coordinator = NativeCodeEditorView.Coordinator(text: .constant(textView.string), gutterData: GutterData())
        coordinator.filePath = "/tmp/a.swift"
        for action in KeybindingAction.allCases {
            XCTAssertTrue(coordinator.perform(action, in: textView), "\(action.rawValue) does nothing")
        }
    }

    func testAnEditorItemEditsTheFocusedEditor() {
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        textView.string = "let a = 1"
        let coordinator = NativeCodeEditorView.Coordinator(text: .constant(textView.string), gutterData: GutterData())
        coordinator.filePath = "/tmp/a.swift"
        textView.delegate = coordinator
        window.contentView = textView
        window.makeFirstResponder(textView)
        MenuCommand.perform(.toggleLineComment, keyWindow: window)
        XCTAssertTrue(textView.string.hasPrefix("//"), textView.string)
    }

    func testCommandWClosesSettingsInsteadOfATab() {
        let window = ClosingWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let untouched = expectation(forNotification: .closeTab, object: nil)
        untouched.isInverted = true
        MenuCommand.perform(.closeTab, keyWindow: window)
        wait(for: [untouched], timeout: 0.1)
        XCTAssertTrue(window.didClose)

        // The project window keeps it for its tabs.
        window.didClose = false
        window.toolbar = NSToolbar(identifier: MainWindowChrome.toolbarIdentifier)
        let closesTab = expectation(forNotification: .closeTab, object: nil)
        MenuCommand.perform(.closeTab, keyWindow: window)
        wait(for: [closesTab], timeout: 1)
        XCTAssertFalse(window.didClose)
    }

    /// The app's checkbox would bring a second checkmark, in place of the
    /// entry's own icon.
    func testAChosenToggleKeepsItsIconBesideTheSystemMark() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        let burinMenu = menu(toggleStyle: .burinCheckbox), systemMenu = menu(toggleStyle: .automatic)
        let burin = burinMenu.items, system = systemMenu.items
        XCTAssertEqual(burin.map(\.state), [.on, .off])
        XCTAssertFalse(system.contains { $0.image == nil }, "macOS gives no icons here: \(system.map(\.image))")
        XCTAssertEqual(
            burin.map { $0.image?.tiffRepresentation }, system.map { $0.image?.tiffRepresentation },
            "\(burin.map(\.image)) instead of \(system.map(\.image))"
        )
    }

    @available(macOS 14.4, *)
    private func menu(toggleStyle: some ToggleStyle) -> NSMenu {
        let menu = NSHostingMenu(rootView: ForEach([true, false], id: \.self) { isOn in
            Toggle(isOn: .constant(isOn)) { Label("Follow", systemImage: "scope") }
        }.toggleStyle(toggleStyle))
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return menu
    }

    // MARK: - Reading menus

    private func allItems() throws -> [Item] {
        try items(FileMenuItems()) + items(EditMenuItems()) + items(GoMenuItems()) + items(ViewMenuItems())
            + items(SourceControlMenuItems()) + items(AIMenuItems()) + items(RunMenuItems()) + items(DebugMenuItems())
    }

    private func waitUntil(_ command: Notification.Name, isEnabled: Bool) throws {
        let title = try XCTUnwrap(CommandLabel.menuLabel(command))
        XCTAssertTrue(try allItems().contains { $0.title == title }, "no item \(title)")
        TestWait.until("\(title) \(isEnabled ? "usable" : "dim")") {
            (try? allItems())?.first { $0.title == title }?.isEnabled == isEnabled
        }
    }

    private func items(_ content: some View) throws -> [Item] {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        return flatten(NSHostingMenu(rootView: content))
    }

    private func flatten(_ menu: NSMenu) -> [Item] {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return menu.items.flatMap { item -> [Item] in
            if let submenu = item.submenu { return flatten(submenu) }
            return item.isSeparatorItem ? [] : [Item(
                title: item.title, key: item.keyEquivalent,
                modifiers: item.keyEquivalentModifierMask, isEnabled: item.isEnabled
            )]
        }
    }

    private func enabled(_ titles: [String]) throws -> [String] {
        let all = try items(DebugMenuItems())
        return titles.filter { title in all.contains { $0.title == title && $0.isEnabled } }
    }

    private func key(_ title: String, in items: [Item]) -> String? {
        items.first { $0.title == title }.map(describe)
    }

    private func describe(_ item: Item) -> String {
        var parts: [String] = []
        if let scalar = item.key.unicodeScalars.first,
           (UInt32(NSF1FunctionKey)...UInt32(NSF12FunctionKey)).contains(scalar.value) {
            parts.append("F\(scalar.value - UInt32(NSF1FunctionKey) + 1)")
        } else {
            parts.append(item.key)
        }
        let names: [(NSEvent.ModifierFlags, String)] = [
            (.command, "command"), (.option, "option"), (.control, "control"), (.shift, "shift")
        ]
        return (parts + names.filter { item.modifiers.contains($0.0) }.map(\.1)).joined(separator: " ")
    }
}

private final class ClosingWindow: NSWindow {
    var didClose = false
    override func performClose(_ sender: Any?) { didClose = true }
}
