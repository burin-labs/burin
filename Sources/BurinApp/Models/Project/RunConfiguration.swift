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
    let id: UUID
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

    private var projectPath: String?
    private let configDirectoryOverride: String?
    /// A test can hold it, like a Harn that never answers.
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

    /// Show a project's saved configurations at once, then merge in whatever
    /// detection finds. The task ends with the search.
    ///
    /// Detection recursively walks the project for build markers and reads the
    /// manifests it finds. On a large repo that is hundreds of filesystem calls,
    /// so it runs off the main actor (bc#6610).
    @discardableResult
    func loadForProject(_ path: String) -> Task<Void, Never> {
        let standardizedPath = (path as NSString).standardizingPath
        projectPath = standardizedPath
        configurations = loadSaved(for: standardizedPath)
        restoreSelection()
        let detectConfigurations = self.detectConfigurations
        let search = Task.detached(priority: .userInitiated) { detectConfigurations(standardizedPath) }
        return Task { merge(await search.value, for: standardizedPath) }
    }

    private func merge(_ detected: [RunConfiguration], for standardizedPath: String) {
        // A second project may have opened while detection was walking the
        // first one; its results are not ours to merge.
        guard projectPath == standardizedPath else { return }
        // Merge auto-detected configs that don't already exist by command scope.
        var known = Set(configurations.map { $0.launchIdentity(projectRoot: standardizedPath) })
        for config in detected where known.insert(config.launchIdentity(projectRoot: standardizedPath)).inserted {
            configurations.append(config)
        }
        restoreSelection()
    }

    /// The saved choice, or else the first configuration.
    private func restoreSelection() {
        let savedId = UserDefaults.standard.string(forKey: "burin_selectedRunConfig")
        selectedConfigId = (configurations.first { $0.id.uuidString == savedId } ?? configurations.first)?.id
    }

    func addConfiguration(_ config: RunConfiguration) {
        configurations.append(config)
        save()
    }

    func updateConfiguration(_ config: RunConfiguration) {
        if let idx = configurations.firstIndex(where: { $0.id == config.id }) {
            configurations[idx] = config
            save()
        }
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
        UserDefaults.standard.set(id.uuidString, forKey: "burin_selectedRunConfig")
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
