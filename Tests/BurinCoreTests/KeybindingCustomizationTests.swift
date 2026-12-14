import XCTest
@testable import BurinCore

final class KeybindingCustomizationTests: XCTestCase {
    private var directory: URL!
    private var store: KeybindingFileStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("KeybindingCustomization-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = KeybindingFileStore(filePath: directory.appendingPathComponent("keybindings.json").path)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func assignment(_ command: String, _ key: String) -> EffectiveBinding {
        EffectiveBinding(key: CommandKey.parse(key)!, commandId: command, source: .default)
    }

    private func customization() -> KeybindingCustomization {
        KeybindingCustomization(
            store: store,
            defaults: [assignment("save", "cmd+s"), assignment("search", "cmd+f")],
            resolveCommand: { ["save": "save", "alias.save": "save", "search": "search"][$0] }
        )
    }

    func testMissingAndEmptyDocumentsUseDefaultsAndResetIsIdempotent() throws {
        var model = customization()
        try model.reload()
        XCTAssertEqual(model.bindings.map { $0.key.formatted() }, ["cmd+s", "cmd+f"])
        try Data().write(to: URL(fileURLWithPath: store.filePath))
        try model.reload()
        XCTAssertEqual(model.bindings, customization().bindings)
        try model.apply(.reset)
        try model.apply(.reset)
        XCTAssertFalse(store.exists())
    }

    func testOnlyApplicableCommandsCanDisplaceAssignments() throws {
        try store.save([
            KeybindingEntry(key: "cmd+s", command: "tui.cancel"),
            KeybindingEntry(key: "cmd+s", command: "search", when: "editorFocus"),
            KeybindingEntry(key: "cmd++s", command: "search"),
            KeybindingEntry(key: "cmd+f", command: "alias.save")
        ])
        var model = customization()
        try model.reload()
        XCTAssertEqual(model.bindings.map(\.commandId), ["save", "save"])
        XCTAssertEqual(model.bindings.map(\.key), [CommandKey.parse("cmd+s")!, CommandKey.parse("cmd+f")!])
        XCTAssertEqual(model.inactiveEntries.map(\.reason), [.unsupportedCondition, .invalidKey])
        XCTAssertEqual(model.entries.count, 4)
        try model.apply(.remap([assignment("save", "f6")]))
        var restarted = customization()
        try restarted.reload()
        XCTAssertEqual(restarted.entries.first { $0.when != nil }?.when, "editorFocus")
    }

    func testRemovalsUseCanonicalIdentityAndOnlyAffectDefaults() throws {
        try store.save([
            KeybindingEntry(key: "cmd+s", command: "-alias.save"),
            KeybindingEntry(key: "f5", command: "save"),
            KeybindingEntry(key: "", command: "-save")
        ])
        var model = customization()
        try model.reload()
        XCTAssertEqual(model.bindings.map { $0.key.formatted() }, ["cmd+f", "f5"])
    }

    func testRemapReadsLatestDocumentAndResetPreservesForeignFields() throws {
        var model = customization()
        try model.reload()
        let externalEdit = """
        [{"key":"ctrl+x ctrl+e","command":"tui.prompt.launchEditor","args":{"mode":"new","id":9007199254740993}},
         {"key":"f5","command":"alias.save"}]
        """
        try Data(externalEdit.utf8).write(to: URL(fileURLWithPath: store.filePath))
        try model.apply(.remap([assignment("save", "f6")]))
        XCTAssertEqual(model.bindings.filter { $0.commandId == "save" }.map { $0.key.formatted() }, ["f6"])
        var restarted = customization()
        try restarted.reload()
        XCTAssertEqual(restarted.bindings, model.bindings)
        try model.apply(.reset)
        XCTAssertEqual(model.bindings, customization().bindings)
        let saved = try JSONDecoder().decode([HarnACPValue].self, from: Data(contentsOf: URL(fileURLWithPath: store.filePath)))
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].objectValue?["args"], .object(["mode": .string("new"), "id": .int(9_007_199_254_740_993)]))
    }

    func testCorruptExternalEditCannotReplaceActiveStateOrBeOverwritten() throws {
        var model = customization()
        try model.apply(.remap([assignment("save", "f6")]))
        let working = model.bindings
        let corrupt = Data("broken".utf8)
        try corrupt.write(to: URL(fileURLWithPath: store.filePath))
        XCTAssertThrowsError(try model.reload())
        XCTAssertThrowsError(try model.apply(.reset))
        XCTAssertThrowsError(try model.apply(.remap([assignment("save", "f7")])))
        XCTAssertNoThrow(try model.apply(.ensureFile))
        XCTAssertEqual(model.bindings, working)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: store.filePath)), corrupt)
    }

    func testFailedWriteDoesNotPublishRemap() throws {
        let blockedParent = directory.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockedParent)
        var model = KeybindingCustomization(
            store: KeybindingFileStore(filePath: blockedParent.appendingPathComponent("keys.json").path),
            defaults: [assignment("save", "cmd+s")], resolveCommand: { $0 == "save" ? $0 : nil }
        )
        XCTAssertThrowsError(try model.apply(.remap([assignment("save", "f6")])))
        XCTAssertEqual(model.bindings.map { $0.key.formatted() }, ["cmd+s"])
        XCTAssertTrue(model.entries.isEmpty)
    }
}
