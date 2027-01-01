//
//  RunConfiguration.swift
//  burin
//
//  Run/debug/test configurations — JetBrains-style named profiles for launching tasks.
//  Auto-detects configs from repository and subproject manifests.
//

import Foundation
import Combine
import os
import BurinCore

private let runConfigurationLogger = Logger(subsystem: "com.burin.code", category: "RunConfiguration")

// MARK: - Model

enum RunConfigType: String, Codable, CaseIterable {
    case run = "Run"
    case debug = "Debug"
    case test = "Test"

    var icon: String {
        switch self {
        case .run: return "play.fill"
        case .debug: return "ant.fill"
        case .test: return "checkmark.circle"
        }
    }

    var color: String {
        switch self {
        case .run: return "green"
        case .debug: return "orange"
        case .test: return "blue"
        }
    }
}

struct RunConfiguration: Codable, Identifiable, Equatable {
    fileprivate(set) var id: UUID
    var name: String
    var command: String
    var arguments: String
    var workingDirectory: String
    var environmentVariables: [String: String]
    var type: RunConfigType
    var isAutoDetected: Bool

    init(
        id: UUID = UUID(),
        name: String,
        command: String,
        arguments: String = "",
        workingDirectory: String = "",
        environmentVariables: [String: String] = [:],
        type: RunConfigType = .run,
        isAutoDetected: Bool = false
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environmentVariables = environmentVariables
        self.type = type
        self.isAutoDetected = isAutoDetected
    }
}

extension RunConfiguration {
    var launchCommand: String {
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArguments = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedArguments.isEmpty else { return trimmedCommand }
        guard !trimmedCommand.isEmpty else { return trimmedArguments }
        return "\(trimmedCommand) \(trimmedArguments)"
    }

    /// Equal for two configurations that run the same command in the same
    /// folder, whatever they are called and whichever kind they are.
    func launchIdentity(projectRoot: String?) -> [String] {
        [resolvedWorkingDirectory(projectRoot: projectRoot), launchCommand]
    }

    /// The id of an entry Burin finds. It is the same each time the project
    /// opens, so that a saved choice still fits.
    func foundId(projectRoot: String?) -> UUID {
        UUID(stableFor: "burin.run:" + launchIdentity(projectRoot: projectRoot).joined(separator: "\u{0}"))
    }

    func resolvedWorkingDirectory(projectRoot: String?) -> String {
        let raw = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            let fallback = projectRoot ?? NSHomeDirectory()
            return (fallback as NSString).standardizingPath
        }
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return (expanded as NSString).standardizingPath
        }
        guard let projectRoot else { return (expanded as NSString).standardizingPath }
        return ((projectRoot as NSString).appendingPathComponent(expanded) as NSString).standardizingPath
    }
}

// MARK: - Manager

@MainActor
class RunConfigurationManager: ObservableObject {
    typealias ConfigurationDetector = @Sendable (String) -> [RunConfiguration]

    static let shared = RunConfigurationManager()

    @Published var configurations: [RunConfiguration] = []
    @Published var selectedConfigId: UUID?

    var selectedConfig: RunConfiguration? {
        configurations.first { $0.id == selectedConfigId }
    }

    /// The chosen entry's id for each project's path.
    private static let choicesKey = "burin_runChoices"

    private var projectPath: String?
    private let configDirectoryOverride: String?
    /// A test can hold it, and with it the opening of a project.
    var detectConfigurations: ConfigurationDetector

    init(
        configDirectory: String? = nil,
        detector: RunConfigurationDetector = RunConfigurationDetector(),
        detectConfigurations: ConfigurationDetector? = nil
    ) {
        self.configDirectoryOverride = configDirectory
        self.detectConfigurations = detectConfigurations ?? { path in
            detector.detect(in: path)
        }
    }

    /// Load saved configurations, then merge in whatever detection finds.
    ///
    /// Detection recursively walks the project for build markers and reads the
    /// manifests it finds. On a large repo that is hundreds of filesystem calls,
    /// so it runs off the main actor; the saved configurations land first so the
    /// launcher is usable before detection returns (bc#6610).
    func loadForProject(_ path: String) async {
        let standardizedPath = (path as NSString).standardizingPath
        projectPath = standardizedPath
        configurations = loadSaved(for: standardizedPath)
        let detectConfigurations = self.detectConfigurations
        let detected = await Task.detached(priority: .userInitiated) {
            detectConfigurations(standardizedPath)
        }.value
        // A second project may have opened while detection was walking the
        // first one; its results are not ours to merge.
        guard projectPath == standardizedPath else { return }
        // Merge auto-detected configs that don't already exist by command scope.
        var known = Set(configurations.map { $0.launchIdentity(projectRoot: standardizedPath) })
        for var config in detected where known.insert(config.launchIdentity(projectRoot: standardizedPath)).inserted {
            config.id = config.foundId(projectRoot: standardizedPath)
            // An edited entry keeps the id it was found with.
            while configurations.contains(where: { $0.id == config.id }) {
                config.id = UUID(stableFor: config.id.uuidString)
            }
            configurations.append(config)
        }
        // Restore the choice. Someone may have added the chosen entry's command
        // as their own since, which then stands in for it.
        let saved = Self.choices[standardizedPath].flatMap(UUID.init(uuidString:))
        let chosen = configurations.first { $0.id == saved }
            ?? configurations.first { $0.foundId(projectRoot: standardizedPath) == saved }
            ?? configurations.first
        if let chosen { selectedConfigId = chosen.id }
    }

    func addConfiguration(_ config: RunConfiguration) {
        configurations.append(config)
        save()
    }

    func updateConfiguration(_ config: RunConfiguration) {
        guard let idx = configurations.firstIndex(where: { $0.id == config.id }), configurations[idx] != config else { return }
        configurations[idx] = config
        // Found entries are not saved, so an edited one becomes the person's own.
        configurations[idx].isAutoDetected = false
        save()
    }

    func removeConfiguration(id: UUID) {
        configurations.removeAll { $0.id == id }
        if selectedConfigId == id {
            selectedConfigId = configurations.first?.id
        }
        save()
    }

    func selectConfiguration(id: UUID) {
        selectedConfigId = id
        guard let projectPath else { return }
        UserDefaults.standard.set(Self.choices.merging([projectPath: id.uuidString]) { $1 }, forKey: Self.choicesKey)
    }

    private static var choices: [String: String] {
        UserDefaults.standard.dictionary(forKey: choicesKey) as? [String: String] ?? [:]
    }

    // MARK: - Selection

    /// None while the list belongs to another project: the one a window just
    /// left, or the one open in another window.
    func configurationToRun(in projectRoot: String?, activeFilePath: String?) -> RunConfiguration? {
        guard let projectRoot, (projectRoot as NSString).standardizingPath == projectPath else { return nil }
        guard let activeFilePath else { return selectedConfig }
        let preferred = preferredCandidate(forFilePath: activeFilePath)
        guard let selectedConfig else { return preferred?.config }
        guard let selected = candidate(for: selectedConfig, filePath: activeFilePath) else {
            return preferred?.config ?? selectedConfig
        }
        guard let preferred else { return selectedConfig }
        return selected.depth >= preferred.depth ? selectedConfig : preferred.config
    }

    func preferredConfiguration(forFilePath filePath: String?) -> RunConfiguration? {
        preferredCandidate(forFilePath: filePath)?.config
    }

    private func preferredCandidate(forFilePath filePath: String?) -> RunConfigurationCandidate? {
        guard let filePath,
              let projectPath,
              !configurations.isEmpty else { return nil }
        let standardizedFile = (filePath as NSString).standardizingPath
        guard standardizedFile == projectPath || standardizedFile.hasPrefix(projectPath + "/") else {
            return nil
        }

        return configurations
            .filter { !$0.launchCommand.isEmpty }
            .compactMap { candidate(for: $0, standardizedFile: standardizedFile, projectPath: projectPath) }
            .min(by: isLowerPriorityCandidate)
    }

    // MARK: - Persistence

    private func save() {
        guard let path = projectPath else { return }
        let userConfigs = configurations.filter { !$0.isAutoDetected }
        let data: Data
        do {
            data = try JSONEncoder().encode(userConfigs)
        } catch {
            runConfigurationLogger.error("Failed to encode user run configs for \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return
        }

        let dir = configDirectory()
        let file = (dir as NSString).appendingPathComponent(projectHash(path) + ".json")
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: file), options: .atomic)
        } catch {
            runConfigurationLogger.error("Failed to persist run configs at \(file, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    private func loadSaved(for path: String) -> [RunConfiguration] {
        let dir = configDirectory()
        let file = (dir as NSString).appendingPathComponent(projectHash(path) + ".json")
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            return try JSONDecoder().decode([RunConfiguration].self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            runConfigurationLogger.error("Failed to load run configs from \(file, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return []
        }
    }

    private func configDirectory() -> String {
        if let configDirectoryOverride {
            return configDirectoryOverride
        }
        return BurinPlatformPaths.burinFile("run-configs")
    }

    private func projectHash(_ path: String) -> String {
        // Simple hash from path for filename safety
        let hash = path.utf8.reduce(0) { ($0 &<< 5) &- $0 &+ UInt64($1) }
        return String(hash, radix: 16)
    }

    private func runPriority(_ config: RunConfiguration) -> Int {
        let name = config.name.lowercased()
        let command = config.launchCommand.lowercased()
        switch config.type {
        case .run:
            if name.contains("dev") || command.contains(" dev") || command.contains("run dev") {
                return 0
            }
            if name.contains("start") || command.contains(" start") {
                return 1
            }
            return 2
        case .debug:
            return 3
        case .test:
            return 4
        }
    }

    private func candidate(for config: RunConfiguration, filePath: String) -> RunConfigurationCandidate? {
        guard let projectPath else { return nil }
        let standardizedFile = (filePath as NSString).standardizingPath
        return candidate(for: config, standardizedFile: standardizedFile, projectPath: projectPath)
    }

    private func candidate(
        for config: RunConfiguration,
        standardizedFile: String,
        projectPath: String
    ) -> RunConfigurationCandidate? {
        guard !config.launchCommand.isEmpty else { return nil }
        let directory = config.resolvedWorkingDirectory(projectRoot: projectPath)
        guard standardizedFile == directory || standardizedFile.hasPrefix(directory + "/") else {
            return nil
        }
        return RunConfigurationCandidate(
            config: config,
            depth: directory.components(separatedBy: "/").count,
            priority: runPriority(config)
        )
    }

    private func isLowerPriorityCandidate(
        _ lhs: RunConfigurationCandidate,
        _ rhs: RunConfigurationCandidate
    ) -> Bool {
        if lhs.depth != rhs.depth {
            return lhs.depth > rhs.depth
        }
        if lhs.priority != rhs.priority {
            return lhs.priority < rhs.priority
        }
        return lhs.config.name < rhs.config.name
    }
}

private struct RunConfigurationCandidate {
    var config: RunConfiguration
    var depth: Int
    var priority: Int
}
