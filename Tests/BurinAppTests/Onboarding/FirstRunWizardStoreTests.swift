import Foundation
import XCTest
@testable import BurinApp

final class FirstRunWizardStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-first-run-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
    }

    func testDefaultConfigDirectoryUsesXDGConfigHomeWhenPresent() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let directory = FirstRunWizardStore.defaultConfigDirectory(
            environment: ["XDG_CONFIG_HOME": "/tmp/config"],
            homeDirectory: home
        )

        XCTAssertEqual(directory.path, "/tmp/config/burin")
    }

    func testStateRoundTripsAndCompletionMarkerSuppressesLaunch() throws {
        let store = FirstRunWizardStore(configDirectory: tempDir)
        var state = FirstRunWizardState()
        state.step = .demoCTA
        state.remoteProviderConsent = true

        try store.saveState(state)
        XCTAssertEqual(store.loadState(), state)
        XCTAssertTrue(store.shouldPresentOnLaunch)

        try store.markCompleted(state)

        XCTAssertFalse(store.shouldPresentOnLaunch)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.completedMarkerURL.path))
    }
}
