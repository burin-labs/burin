import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class RuleEngineSettingsStoreTests: XCTestCase {

    func testLinesTrimsAndDropsEmptyRows() {
        XCTAssertEqual(
            RuleEngineSettingsStore.lines(from: " rules \n\n\tpacks/core \n"),
            ["rules", "packs/core"]
        )
    }

    func testSavePreservesOtherWorkspaceSettings() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rule-engine-settings-\(UUID().uuidString)", isDirectory: true)
        let settingsURL = root
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
        try FileManager.default.createDirectory(
            at: settingsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let existing = """
        {
          "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "echo done"}]}]
          }
        }
        """
        try existing.write(to: settingsURL, atomically: true, encoding: .utf8)

        let store = RuleEngineSettingsStore()
        store.load(projectRoot: root.path)
        try store.save(
            enabled: true,
            ruleDirsText: "rules\npackages/local-rules",
            rulePacksText: "burin/core\n"
        )

        let data = try Data(contentsOf: settingsURL)
        let decoded = try JSONDecoder().decode(BurinSettings.self, from: data)
        XCTAssertEqual(decoded.hooks?.hooks[.stop]?.first?.hooks.first?.command, "echo done")
        XCTAssertEqual(decoded.ruleEngine?.enabled, true)
        XCTAssertEqual(decoded.ruleEngine?.ruleDirs, ["rules", "packages/local-rules"])
        XCTAssertEqual(decoded.ruleEngine?.rulePacks, ["burin/core"])
    }
}
