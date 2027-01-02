//
//  ConfigSchemaParityTests.swift
//  BurinCoreTests
//
//  `spec/config-schema.json` lists every key in the shared `~/.burin/config.json`;
//  the help center's settings-file page is generated from it and the Rust twins
//  are held to it by `burin-tui-util`'s parity test. This is the Swift side of
//  that contract: every block a Swift settings type encodes must produce exactly
//  its desktop leaf paths, with each optional populated so an omitted nil cannot
//  hide a field. The mixed tui block also names its shared-runtime reader.
//
//  Falsifier: add a stored property to any of these types, or a registry row the
//  desktop app reads, without the other, and the matching test fails naming the
//  path.
//

import Foundation
import XCTest
@testable import BurinCore

final class ConfigSchemaParityTests: XCTestCase {
    func testPrivacyBlockMatchesTheRegistry() throws {
        try assertBlockMatches("privacy", PrivacyProfile())
    }

    func testModelSelectionBlockMatchesTheRegistry() throws {
        let settings = try XCTUnwrap(ModelSelectionSettings(
            provider: "openai",
            modelID: "gpt",
            preference: .user,
            reasoningEffort: "high"
        ))
        try assertBlockMatches("modelSelection", settings)
    }

    func testAgentBlockMatchesTheRegistry() throws {
        try assertBlockMatches(
            "agent",
            AgentSettings(
                terminalWrapup: .init(enabled: true),
                spendingLimits: .init(maxCostUsd: 1, maxTokens: 1)
            )
        )
    }

    func testNotificationsBlockMatchesTheRegistry() throws {
        try assertBlockMatches("notifications", NotificationSettings())
    }

    func testFileBlurbBlockMatchesTheRegistry() throws {
        try assertBlockMatches("fileBlurbs", FileBlurbSettings())
    }

    func testRewindBlockMatchesTheRegistry() throws {
        try assertBlockMatches("rewind", RewindSettings())
    }

    func testGitHubCliLoginBlockMatchesTheRegistry() throws {
        try assertBlockMatches("githubCliLogin", GitHubCliLoginSettings(decision: .allowed))
    }

    func testSignalsBlockMatchesTheRegistry() throws {
        try assertBlockMatches(
            "signals",
            SignalsSettings(quietHours: .init(start: "22:00", end: "07:00"))
        )
    }

    func testSessionTitlesBlockMatchesTheRegistry() throws {
        try assertBlockMatches("sessionTitles", SessionTitleSettings())
    }

    func testPermissionsBlockMatchesTheRegistry() throws {
        try assertBlockMatches("permissions", PermissionsSettings(wildcardRules: .always))
    }

    func testConnectedServicesBlockMatchesTheRegistry() throws {
        let service = try XCTUnwrap(ConnectedService(rawValue: "duffel"))
        try assertBlockMatches("connectedServices", ConnectedServicesSettings(enabled: [service]))
    }

    func testExternalActionsBlockMatchesTheRegistry() throws {
        try assertBlockMatches("externalActions", ExternalActionUserPolicy())
    }

    /// Swift owns transcript density and the status-line detail. The Burin runtime launched by the IDE
    /// owns sandbox-profile decoding and resolution, as it does for the TUI
    /// and headless paths. Its session-config parity tests cover that reader;
    /// it does not need a second Swift setting or writer.
    func testTuiBlockDesktopLeavesMatchNativeAndRuntimeReaders() throws {
        let registry = try loadRegistry()
        let leaves = registry.blocks
            .filter { $0.key == "tui" }
            .flatMap(\.keys)
        let nativeReadWrite = leaves.filter { $0.surfaces["ide"] == "read_write" }.map(\.path)
        let runtimeRead = leaves.filter { $0.surfaces["ide"] == "read" }.map(\.path)
        XCTAssertEqual(nativeReadWrite, [
            StatusLineDetailSettings.keyPath.joined(separator: "."),
            TranscriptDensitySettings.keyPath.joined(separator: ".")
        ])
        XCTAssertEqual(runtimeRead, ["tui.session.sandboxProfile"])
    }

    /// Blocks the registry says the desktop app never reads have no Swift twin
    /// by design. This pins that list so a block cannot gain desktop readers in
    /// the registry without a type (and a test above) appearing here.
    func testBlocksWithoutADesktopTwinAreExactlyTheTerminalOnlyOnes() throws {
        let registry = try loadRegistry()
        let desktopBlind = registry.blocks
            .filter { block in block.keys.allSatisfy { $0.surfaces["ide"] == "none" } }
            .map(\.key)
            .sorted()
        XCTAssertEqual(desktopBlind, ["lane", "voice"])
    }

    /// `spec/config-schema.json` owns the product spend ceiling, and this holds
    /// the Swift literal to it.
    ///
    /// Two surfaces write this number: `AgentSettings.defaultMaxCostUsd` here
    /// and `DEFAULT_MAX_COST_USD` in `crates/burin-tui/util`. They agreed by
    /// coincidence, with nothing keeping them together, so a change to either
    /// would have capped the desktop app and the terminal at different amounts
    /// with no test failing. The Rust half is
    /// `agent_config::spend_ceiling_owner_tests`.
    ///
    /// Falsifier: change either literal without the registry row and this fails
    /// naming both numbers.
    func testTheRegistryOwnsTheDefaultSpendCeiling() throws {
        let registry = try loadRegistry()
        let declared = try XCTUnwrap(
            registry.blocks
                .flatMap(\.keys)
                .first { $0.path == "agent.spendingLimits.maxCostUsd" }?
                .default?
                .number,
            "the registry must declare a numeric default for the cost ceiling"
        )
        XCTAssertEqual(
            declared,
            AgentSettings.defaultMaxCostUsd,
            "spec/config-schema.json and AgentSettings.defaultMaxCostUsd must be the same number"
        )
    }

    /// A machine with no `agent` block is still capped, and turning the ceiling
    /// off still clears it. The desktop app arms the same two answers as the
    /// terminal, which is the whole point of one owner.
    func testAnAbsentBlockIsCappedAndAnOptOutIsNot() {
        let armed = AgentSettings.SpendingLimits().resolved
        XCTAssertEqual(armed.maxCostUsd, AgentSettings.defaultMaxCostUsd)
        XCTAssertTrue(armed.enabled)

        let optedOut = AgentSettings.SpendingLimits(enabled: false).resolved
        XCTAssertNil(optedOut.maxCostUsd)
        XCTAssertFalse(optedOut.enabled)
    }

    // MARK: - Helpers

    private func loadRegistry() throws -> ConfigSchemaRegistry {
        let root = try repositoryRoot(anchorFilePath: #filePath)
        let data = try Data(contentsOf: root.appendingPathComponent("spec/config-schema.json"))
        return try JSONDecoder().decode(ConfigSchemaRegistry.self, from: data)
    }

    private func assertBlockMatches<T: Encodable>(
        _ block: String,
        _ value: T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let registry = try loadRegistry()
        let expected = Set(
            registry.blocks
                .filter { $0.key == block }
                .flatMap(\.keys)
                .filter { $0.surfaces["ide"] != "none" }
                .map(\.path)
        )
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        let actual = leafPaths(prefix: block, value: encoded)
        let missingRows = actual.subtracting(expected).sorted()
        let staleRows = expected.subtracting(actual).sorted()
        XCTAssertTrue(
            missingRows.isEmpty && staleRows.isEmpty,
            """
            \(block): Swift encodes keys the registry lacks \(missingRows); \
            registry lists desktop-read keys Swift never encodes \(staleRows). \
            Update spec/config-schema.json and run pnpm run codegen:config-reference.
            """,
            file: file,
            line: line
        )
    }

    /// Dotted paths of every scalar or array leaf. Arrays are leaves: a list
    /// setting is one key, not a key per element.
    private func leafPaths(prefix: String, value: Any) -> Set<String> {
        guard let object = value as? [String: Any], !object.isEmpty else { return [prefix] }
        var paths = Set<String>()
        for (key, child) in object {
            paths.formUnion(leafPaths(prefix: "\(prefix).\(key)", value: child))
        }
        return paths
    }

    private func repositoryRoot(anchorFilePath: String) throws -> URL {
        var directory = URL(fileURLWithPath: anchorFilePath).deletingLastPathComponent()
        for _ in 0..<12 {
            if FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("spec/config-schema.json").path
            ) {
                return directory
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        throw XCTSkip("spec/config-schema.json not found above \(anchorFilePath)")
    }
}

private struct ConfigSchemaRegistry: Decodable {
    let blocks: [ConfigSchemaBlock]
}

private struct ConfigSchemaBlock: Decodable {
    let key: String
    let keys: [ConfigSchemaKey]
}

private struct ConfigSchemaKey: Decodable {
    let path: String
    let surfaces: [String: String]
    let `default`: ConfigSchemaDefault?
}

/// A registry default, decoded only far enough to read a number.
///
/// The column is heterogeneous (booleans, strings, numbers, null), so this
/// keeps the one shape a caller needs rather than modelling every type.
private struct ConfigSchemaDefault: Decodable {
    let number: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        number = try? container.decode(Double.self)
    }
}
