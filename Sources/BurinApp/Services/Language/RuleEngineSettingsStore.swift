//
//  RuleEngineSettingsStore.swift
//  burin
//
//  Persists per-workspace Harn rule-engine LSP settings.
//

import Foundation
import os
import BurinCore
import LSPClient

private let ruleEngineSettingsLog = Logger(subsystem: "com.burin.code", category: "RuleEngineSettings")

@MainActor
final class RuleEngineSettingsStore: ObservableObject {
    static let shared = RuleEngineSettingsStore()

    @Published private(set) var settings = RuleEngineSettings()
    @Published private(set) var projectRoot: String?

    private let fileManager: FileManager
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    }

    func load(projectRoot: String) {
        self.projectRoot = projectRoot
        do {
            settings = try loadSettings(projectRoot: projectRoot).ruleEngine ?? RuleEngineSettings()
        } catch {
            settings = RuleEngineSettings()
            ruleEngineSettingsLog.error("Failed to load rule-engine settings: \(error.localizedDescription)")
        }
    }

    func save(
        enabled: Bool,
        ruleDirsText: String,
        rulePacksText: String
    ) throws {
        guard let projectRoot else { return }
        var burinSettings = try loadSettings(projectRoot: projectRoot)
        let updated = RuleEngineSettings(
            enabled: enabled,
            ruleDirs: Self.lines(from: ruleDirsText),
            rulePacks: Self.lines(from: rulePacksText)
        )
        burinSettings.ruleEngine = updated

        let url = settingsURL(projectRoot: projectRoot)
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try encoder.encode(burinSettings)
        try data.write(to: url, options: .atomic)
        settings = updated
    }

    var ruleDirsText: String {
        settings.ruleDirs.joined(separator: "\n")
    }

    var rulePacksText: String {
        settings.rulePacks.joined(separator: "\n")
    }

    var initializationOptions: [String: LSPJSONValue] {
        [
            "harn": .dictionary([
                "rules": .dictionary([
                    "enabled": .bool(settings.enabled),
                    "ruleDirs": .array(settings.ruleDirs.map { .string($0) }),
                    "rulePacks": .array(settings.rulePacks.map { .string($0) })
                ])
            ])
        ]
    }

    static func lines(from text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func loadSettings(projectRoot: String) throws -> BurinSettings {
        let url = settingsURL(projectRoot: projectRoot)
        guard let data = fileManager.contents(atPath: url.path) else {
            return BurinSettings()
        }
        return try decoder.decode(BurinSettings.self, from: data)
    }

    private func settingsURL(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
    }
}
