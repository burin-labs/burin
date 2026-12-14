import XCTest
@testable import BurinCore

final class ModelSelectionSettingsTests: XCTestCase {
    private var tempDirectory: URL!
    private var configPath: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelSelectionSettingsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        configPath = tempDirectory.appendingPathComponent("config.json").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDirectory)
        tempDirectory = nil
        configPath = nil
        try super.tearDownWithError()
    }

    func testMissingRecordIsDistinctFromInvalidRecord() throws {
        XCTAssertEqual(ModelSelectionSettings.load(path: configPath), .absent)

        try Data(#"{"modelSelection":{"provider":"openai"}}"#.utf8)
            .write(to: URL(fileURLWithPath: configPath))
        XCTAssertEqual(ModelSelectionSettings.load(path: configPath), .invalid)
    }

    func testPersistUsesTypedDeltaAndPreservesOtherSurfaceFields() throws {
        let seed: [String: Any] = [
            "tui": ["session": ["conversationLanguage": "fr"]],
            "modelSelection": [
                "provider": "ollama",
                "modelId": "old",
                "preference": "user",
                "futureField": ["keep": true]
            ]
        ]
        try JSONSerialization.data(withJSONObject: seed)
            .write(to: URL(fileURLWithPath: configPath))
        let selection = try XCTUnwrap(ModelSelectionSettings(
            provider: "openai",
            modelID: "gpt-5.6-sol",
            preference: .user,
            reasoningEffort: "high"
        ))

        try ModelSelectionSettings.persist(selection, path: configPath)

        XCTAssertEqual(ModelSelectionSettings.load(path: configPath), .value(selection))
        let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tui = try XCTUnwrap(root["tui"] as? [String: Any])
        let session = try XCTUnwrap(tui["session"] as? [String: Any])
        let rawSelection = try XCTUnwrap(root["modelSelection"] as? [String: Any])
        XCTAssertEqual(session["conversationLanguage"] as? String, "fr")
        XCTAssertEqual(rawSelection["futureField"] as? [String: Bool], ["keep": true])
    }

    func testSharedFixtureRoundTripsEveryField() throws {
        let selection = try XCTUnwrap(ModelSelectionSettings(
            provider: "openai",
            modelID: "gpt-5.6-sol",
            preference: .user,
            reasoningEffort: "high"
        ))
        XCTAssertEqual(ModelSelectionSettings.load(path: Self.sharedFixturePath()), .value(selection))
    }

    private static func sharedFixturePath() -> String {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        directory.deleteLastPathComponent()
        directory.deleteLastPathComponent()
        return directory
            .appendingPathComponent("Sources/BurinCore/Resources/model-selection-config.fixture.json")
            .path
    }
}
