//
//  TestbenchRunSettingsStoreTests.swift
//  BurinAppTests
//

import XCTest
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
        XCTAssertEqual(store.mode(of: scripted), .mock)
        XCTAssertEqual(store.mode(of: live), .live)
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

    func testReplayModeCreatesLLMFixtureFromTape() throws {
        let root = try makeScratchRoot()
        let tapeURL = try writeTapeBundle(projectRoot: root)
        let store = TestbenchRunSettingsStore()
        store.configure(projectRoot: root.path)

        store.setReplayTapePath(tapeURL.path)
        store.setMode(.replay)
        let environment = store.runtimeEnvironment(projectRoot: root.path)

        let fixturePath = try XCTUnwrap(environment["BURIN_LLM_MOCK_PATH"])
        XCTAssertEqual(environment["BURIN_TESTBENCH_REPLAY_TAPE"], tapeURL.path)
        XCTAssertEqual(environment["BURIN_CACHE_DISABLE"], "1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixturePath))
        XCTAssertTrue(try String(contentsOfFile: fixturePath).contains("\"text\":\"fixture answer\""))
        XCTAssertNil(store.lastRuntimeError)
    }

    func testMissingReplayTapeFailsClosedInsteadOfFallingBackToLiveProvider() throws {
        let root = try makeScratchRoot()
        let store = TestbenchRunSettingsStore()
        store.configure(projectRoot: root.path)

        store.setReplayTapePath(root.appendingPathComponent("missing.tape").path)
        store.setMode(.replay)
        let environment = store.runtimeEnvironment(projectRoot: root.path)

        let mockPath = try XCTUnwrap(environment["BURIN_LLM_MOCK_PATH"])
        XCTAssertTrue(mockPath.hasSuffix(".burin/testbench/missing-llm-fixture.jsonl"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mockPath))
        XCTAssertEqual(environment["BURIN_CACHE_DISABLE"], "1")
        XCTAssertEqual(store.lastRuntimeError, "Replay tape not found.")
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

    @discardableResult
    private func writeTapeBundle(projectRoot: URL) throws -> URL {
        let runRoot = projectRoot.appendingPathComponent(".harn-runs/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: runRoot, withIntermediateDirectories: true)
        let tapeURL = runRoot.appendingPathComponent("run.tape", isDirectory: false)
        let tape = """
        {"type":"header","version":1,"harn_version":"0.8.11","script_path":"scripts/demo.harn","argv":["--demo"]}
        {"type":"record","seq":0,"virtual_time_ms":10,"monotonic_ms":0,"kind":"clock_read","source":"wall","value_ms":10}
        {"type":"record","seq":1,"virtual_time_ms":20,"monotonic_ms":10,"kind":"llm_call","response":{"text":"fixture answer"}}
        """
        try tape.write(to: tapeURL, atomically: true, encoding: .utf8)
        return tapeURL
    }
}
