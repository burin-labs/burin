import BurinCore
import Foundation
import XCTest
@testable import BurinApp

final class PrivacyProfileStoreTests: XCTestCase {
    @MainActor
    func testTrainingToggleBeforeDestinationChoiceCannotAuthorizeHostedInference() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-privacy-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        try Data(#"{"otherSurface":{"retained":true}}"#.utf8).write(to: config)
        let store = PrivacyProfileStore(configPath: config.path, notificationCenter: NotificationCenter())
        XCTAssertFalse(store.isSaved)

        // This is the callback used by the actual Settings and onboarding toggle.
        store.setAllowTrainingDiscounts(true)
        XCTAssertNil(store.persistenceError)
        XCTAssertFalse(store.isSaved)
        XCTAssertNil(try PrivacyProfile.loadSaved(path: config.path))
        let effective = try PrivacyProfile.loadValidated(path: config.path)
        XCTAssertEqual(effective.inferenceReach, .localOnly)
        XCTAssertFalse(effective.allowTrainingDiscounts)
        XCTAssertThrowsError(try effective.requireUnattestedRemoteInference())
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
        XCTAssertEqual((saved["otherSurface"] as? [String: Bool])?["retained"], true)

        // The separate destination action is necessary to authorize hosted inference.
        store.setInferenceReach(.anyHosted)
        store.setAllowTrainingDiscounts(true)
        try PrivacyProfile.loadValidated(path: config.path).requireUnattestedRemoteInference()
        XCTAssertEqual(PrivacyProfileStore(configPath: config.path).profile.inferenceReach, .anyHosted)
    }
}
