//
//  TestbenchRunSettingsStoreTests.swift
//  BurinAppTests
//

import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class TestbenchRunSettingsStoreTests: XCTestCase {
    /// A notification can belong to a project other than the one shown.
    func testTheModeOfAnotherProjectIsReadWithoutSwitchingToIt() throws {
        let scripted = try makeScratchRoot().path
        let live = try makeScratchRoot().path
        let store = TestbenchRunSettingsStore()
        store.configure(projectRoot: scripted)
        store.setMode(.mock)
        store.configure(projectRoot: live)
        XCTAssertEqual(TestbenchRunSettings.saved(in: scripted).mode, .mock)
        XCTAssertEqual(TestbenchRunSettings.saved(in: live).mode, .live)
        XCTAssertEqual(store.projectRoot, live)
    }

    func testMockModeExportsLLMMockEnvironment() throws {
        let root = try makeScratchRoot()
        let fixture = root.appendingPathComponent("llm.jsonl", isDirectory: false)
        try #"{"text":"mocked"}"#.write(to: fixture, atomically: true, encoding: .utf8)
        let store = TestbenchRunSettingsStore()
        store.configure(projectRoot: root.path)

        store.setMockFixturePath(fixture.path)
        store.setMode(.mock)
        let environment = store.runtimeEnvironment(projectRoot: root.path)

        XCTAssertEqual(environment["BURIN_LLM_MOCK_PATH"], fixture.path)
        XCTAssertEqual(environment["BURIN_CACHE_DISABLE"], "1")
        XCTAssertNil(store.lastRuntimeError)
        let settingsPath = root.appendingPathComponent(".burin/testbench-settings.json").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsPath))
    }

    func testMissingFixtureFailsClosedInsteadOfFallingBackToLiveProvider() throws {
        let root = try makeScratchRoot()
        let store = TestbenchRunSettingsStore()
        store.configure(projectRoot: root.path)

        store.setMockFixturePath(root.appendingPathComponent("missing.jsonl").path)
        store.setMode(.mock)
        let environment = store.runtimeEnvironment(projectRoot: root.path)

        let mockPath = try XCTUnwrap(environment["BURIN_LLM_MOCK_PATH"])
        XCTAssertTrue(mockPath.hasSuffix(".burin/testbench/missing-llm-fixture.jsonl"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mockPath))
        XCTAssertEqual(environment["BURIN_CACHE_DISABLE"], "1")
        XCTAssertEqual(store.lastRuntimeError, String(localized: "The file with prepared answers is missing."))
    }

    func testExecutionPlanLoadsRequestedProjectBeforeClassifyingProviderWork() throws {
        let liveRoot = try makeScratchRoot()
        let fixtureRoot = try makeScratchRoot()
        let fixture = fixtureRoot.appendingPathComponent("llm.jsonl", isDirectory: false)
        try #"{"text":"fixture"}"#.write(to: fixture, atomically: true, encoding: .utf8)
        let store = TestbenchRunSettingsStore()
        store.configure(projectRoot: fixtureRoot.path)
        store.setMockFixturePath(fixture.path)
        store.setMode(.mock)
        store.configure(projectRoot: liveRoot.path)
        XCTAssertEqual(store.settings.mode, .live)

        let plan = store.executionPlan(projectRoot: fixtureRoot.path)

        XCTAssertEqual(plan.projectRoot, fixtureRoot.path)
        XCTAssertEqual(plan.mode, .mock)
        XCTAssertEqual(plan.modelSource, .fixture)
        XCTAssertEqual(plan.runtimeEnvironment["BURIN_LLM_MOCK_PATH"], fixture.path)
        XCTAssertNil(plan.runtimeError)
    }

    private func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-testbench-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
