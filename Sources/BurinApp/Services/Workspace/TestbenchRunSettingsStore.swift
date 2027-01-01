//
//  TestbenchRunSettingsStore.swift
//  burin
//
//  Project-scoped controls for deterministic agent runs. Live mode leaves
//  providers untouched; mock mode feeds Harn's existing
//  BURIN_LLM_MOCK_PATH hook so the pipeline behavior stays Harn-owned.
//

import BurinCore
import Foundation
import os

private let testbenchRunSettingsLogger = Logger(
    subsystem: "com.burin.code",
    category: "TestbenchRunSettings"
)

enum TestbenchAgentRunMode: String, Codable {
    case live
    case mock

    /// Whether this run consumes the selected provider's live model supply.
    ///
    /// Mock still exercises the real Harn runtime and host surface,
    /// but its model responses come from the configured fixture. Treating
    /// it as a live turn needlessly stages credentials, starts local model
    /// servers, and can reject a deterministic run for an unrelated missing
    /// provider key.
    var modelSource: HarnLLMEnvironment.ModelSource {
        self == .live ? .liveProvider : .fixture
    }
}

struct TestbenchRunSettings: Codable, Equatable {
    var mode: TestbenchAgentRunMode = .live
    var mockFixturePath: String = ""
}

/// One immutable answer to how a turn obtains model responses.
///
/// The mode and its validated environment are derived after loading the same
/// project. Consumers must carry this plan through the turn instead of reading
/// global settings early and rebuilding the environment from a potentially
/// different project later.
struct TestbenchExecutionPlan: Sendable, Equatable {
    let projectRoot: String
    let mode: TestbenchAgentRunMode
    let modelSource: HarnLLMEnvironment.ModelSource
    let runtimeEnvironment: [String: String]
    let runtimeError: String?

    func apply(to environment: inout [String: String]) {
        environment.merge(runtimeEnvironment) { _, new in new }
    }
}

@MainActor
final class TestbenchRunSettingsStore: ObservableObject {
    static let shared = TestbenchRunSettingsStore()

    @Published private(set) var projectRoot: String?
    @Published var settings = TestbenchRunSettings() {
        didSet { saveIfConfigured() }
    }
    @Published private(set) var lastRuntimeError: String?

    private let fileManager: FileManager
    private var isLoading = false

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func configure(projectRoot: String?) {
        let normalized = projectRoot?.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = normalized?.isEmpty == false ? normalized : nil
        guard root != self.projectRoot else { return }
        self.projectRoot = root
        load()
    }

    func setMode(_ mode: TestbenchAgentRunMode) {
        settings.mode = mode
    }

    func setMockFixturePath(_ path: String) {
        settings.mockFixturePath = standardized(path)
    }

    func executionPlan(projectRoot: String) -> TestbenchExecutionPlan {
        configure(projectRoot: projectRoot)
        lastRuntimeError = nil

        let runtimeEnvironment: [String: String]
        switch settings.mode {
        case .live:
            runtimeEnvironment = [:]
        case .mock:
            let path = standardized(settings.mockFixturePath)
            guard fileManager.fileExists(atPath: path) else {
                let message = path.isEmpty ? String(localized: "No file with prepared answers is set.") : String(localized: "The file with prepared answers is missing.")
                runtimeEnvironment = failureEnvironment(message: message, projectRoot: projectRoot)
                return plan(projectRoot: projectRoot, runtimeEnvironment: runtimeEnvironment)
            }
            runtimeEnvironment = [
                "BURIN_LLM_MOCK_PATH": path,
                "BURIN_CACHE_DISABLE": "1"
            ]
        }
        return plan(projectRoot: projectRoot, runtimeEnvironment: runtimeEnvironment)
    }

    func runtimeEnvironment(projectRoot: String) -> [String: String] {
        executionPlan(projectRoot: projectRoot).runtimeEnvironment
    }

    /// How a project's turns are answered, whichever project is shown here.
    func mode(of root: String) -> TestbenchAgentRunMode {
        root == projectRoot ? settings.mode : read(Self.settingsURL(of: root)).mode
    }

    private var settingsURL: URL? { projectRoot.map(Self.settingsURL(of:)) }

    private static func settingsURL(of projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("testbench-settings.json", isDirectory: false)
    }

    private func load() {
        isLoading = true
        defer { isLoading = false }
        settings = settingsURL.map(read) ?? TestbenchRunSettings()
    }

    private func read(_ url: URL) -> TestbenchRunSettings {
        guard fileManager.fileExists(atPath: url.path) else { return TestbenchRunSettings() }
        do {
            return try JSONDecoder().decode(TestbenchRunSettings.self, from: Data(contentsOf: url))
        } catch {
            testbenchRunSettingsLogger.error(
                "Failed to load testbench settings: \(error.localizedDescription, privacy: .public)"
            )
            return TestbenchRunSettings()
        }
    }

    private func saveIfConfigured() {
        guard !isLoading, let settingsURL else { return }
        do {
            try fileManager.createDirectory(
                at: settingsURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: settingsURL, options: .atomic)
        } catch {
            testbenchRunSettingsLogger.error(
                "Failed to save testbench settings: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func failureEnvironment(message: String, projectRoot: String) -> [String: String] {
        lastRuntimeError = message
        let sentinelPath = URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin/testbench/missing-llm-fixture.jsonl", isDirectory: false)
            .path
        return [
            "BURIN_LLM_MOCK_PATH": sentinelPath,
            "BURIN_CACHE_DISABLE": "1"
        ]
    }

    private func plan(
        projectRoot: String,
        runtimeEnvironment: [String: String]
    ) -> TestbenchExecutionPlan {
        TestbenchExecutionPlan(
            projectRoot: standardized(projectRoot),
            mode: settings.mode,
            modelSource: settings.mode.modelSource,
            runtimeEnvironment: runtimeEnvironment,
            runtimeError: lastRuntimeError
        )
    }

    private func standardized(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        return (expanded as NSString).standardizingPath
    }
}
