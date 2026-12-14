//
//  LocalAgentServerSettingsRuntimeModeTests.swift
//  BurinAppTests
//

import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class LocalAgentServerSettingsRuntimeModeTests: XCTestCase {
    private var environmentRuntimeMode: HarnRuntimeMode? {
        guard let value = ProcessInfo.processInfo.environment["BURIN_HARN_RUNTIME_MODE"] else {
            return nil
        }
        return HarnRuntimeMode(rawValue: value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "burin_harnRuntimeMode")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "burin_harnRuntimeMode")
        super.tearDown()
    }

    func testRuntimeModeReadsEnvironmentOrStoredDefault() {
        if let environmentRuntimeMode {
            let storedMode: HarnRuntimeMode = environmentRuntimeMode == .inProcess ? .externalServe : .inProcess
            UserDefaults.standard.set(storedMode.rawValue, forKey: "burin_harnRuntimeMode")
            XCTAssertEqual(LocalAgentServerSettings.runtimeMode, environmentRuntimeMode)
            return
        }

        XCTAssertEqual(LocalAgentServerSettings.runtimeMode, .externalServe)

        LocalAgentServerSettings.runtimeMode = .inProcess
        XCTAssertEqual(LocalAgentServerSettings.runtimeMode, .inProcess)

        LocalAgentServerSettings.runtimeMode = .externalServe
        XCTAssertEqual(LocalAgentServerSettings.runtimeMode, .externalServe)
        XCTAssertNil(UserDefaults.standard.string(forKey: "burin_harnRuntimeMode"),
                     "default value should clear the UserDefaults entry")

        UserDefaults.standard.set("not_a_mode", forKey: "burin_harnRuntimeMode")
        XCTAssertEqual(LocalAgentServerSettings.runtimeMode, .externalServe)
    }
}
