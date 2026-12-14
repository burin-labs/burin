//
//  WorktreeLifecyclePlan.swift
//  BurinCore
//
//  User-editable setup/teardown contract for linked worktrees.
//

import Foundation
import TOMLDecoder

public enum WorktreeLifecyclePhase: String, Codable, Sendable {
    case setup
    case teardown
}

public struct WorktreeLifecycleCommand: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var enabled: Bool
    public var command: String
    public var workingDirectory: String
    public var environment: [String: String]
    public var timeoutSeconds: Int
    public var reason: String?

    public init(
        id: String,
        label: String,
        enabled: Bool = true,
        command: String,
        workingDirectory: String = ".",
        environment: [String: String] = [:],
        timeoutSeconds: Int = 900,
        reason: String? = nil
    ) {
        self.id = id
        self.label = label
        self.enabled = enabled
        self.command = command
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.timeoutSeconds = timeoutSeconds
        self.reason = reason
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, label, enabled, command, workingDirectory, environment, timeoutSeconds, reason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? id
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        command = try container.decode(String.self, forKey: .command)
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory) ?? "."
        environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        timeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 900
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
    }
}

public struct WorktreeLifecyclePlan: Codable, Equatable, Sendable {
    public static let fileName = "worktree-lifecycle.toml"
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var enabled: Bool
    public var setupOnCreate: Bool
    public var teardownOnRemove: Bool
    public var setupCommands: [WorktreeLifecycleCommand]
    public var teardownCommands: [WorktreeLifecycleCommand]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        enabled: Bool = true,
        setupOnCreate: Bool = true,
        teardownOnRemove: Bool = true,
        setupCommands: [WorktreeLifecycleCommand] = [],
        teardownCommands: [WorktreeLifecycleCommand] = []
    ) {
        self.schemaVersion = schemaVersion
        self.enabled = enabled
        self.setupOnCreate = setupOnCreate
        self.teardownOnRemove = teardownOnRemove
        self.setupCommands = setupCommands
        self.teardownCommands = teardownCommands
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, enabled, setupOnCreate, teardownOnRemove, setupCommands, teardownCommands
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        setupOnCreate = try container.decodeIfPresent(Bool.self, forKey: .setupOnCreate) ?? true
        teardownOnRemove = try container.decodeIfPresent(Bool.self, forKey: .teardownOnRemove) ?? true
        setupCommands = try container.decodeIfPresent(
            [WorktreeLifecycleCommand].self,
            forKey: .setupCommands
        ) ?? []
        teardownCommands = try container.decodeIfPresent(
            [WorktreeLifecycleCommand].self,
            forKey: .teardownCommands
        ) ?? []
    }
}

public enum WorktreeLifecyclePlanStore {
    public static func path(projectRoot: String) -> String {
        let burinDir = (projectRoot as NSString).appendingPathComponent(".burin")
        return (burinDir as NSString).appendingPathComponent(WorktreeLifecyclePlan.fileName)
    }

    public static func loadOrCreateDefault(
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws -> WorktreeLifecyclePlan {
        let planPath = path(projectRoot: projectRoot)
        if fileManager.fileExists(atPath: planPath) {
            return try load(projectRoot: projectRoot, fileManager: fileManager)
        }

        let plan = defaultPlan(projectRoot: projectRoot, fileManager: fileManager)
        try write(plan, projectRoot: projectRoot, fileManager: fileManager)
        return plan
    }

    public static func load(
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws -> WorktreeLifecyclePlan {
        let planPath = path(projectRoot: projectRoot)
        guard let data = fileManager.contents(atPath: planPath) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: planPath])
        }
        return try TOMLDecoder().decode(WorktreeLifecyclePlan.self, from: data)
    }

    public static func write(
        _ plan: WorktreeLifecyclePlan,
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws {
        let planPath = path(projectRoot: projectRoot)
        let parent = (planPath as NSString).deletingLastPathComponent
        if !fileManager.fileExists(atPath: parent) {
            try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        try serialize(plan).write(toFile: planPath, atomically: true, encoding: .utf8)
    }

    public static func defaultPlan(
        projectRoot: String,
        fileManager: FileManager = .default
    ) -> WorktreeLifecyclePlan {
        let profile = (try? RepoEnvironmentProfile.load(projectRoot: projectRoot, fileManager: fileManager))
            ?? EnvironmentPipeline.deriveProfile(projectRoot: projectRoot)
            ?? RepoEnvironmentProfile()
        let codexSetup = codexEnvironmentSetupCommand(projectRoot: projectRoot, fileManager: fileManager)
        let profileSetupEnabled = codexSetup == nil
        var setupCommands: [WorktreeLifecycleCommand] = codexSetup.map { [$0] } ?? []
        setupCommands.append(contentsOf: profile.setupCommands.map {
            lifecycleCommand(from: $0, phase: .setup, enabled: profileSetupEnabled)
        })

        var cleanupPaths = cleanupPaths(from: profile)
        cleanupPaths.append(contentsOf: detectedCachePaths(projectRoot: projectRoot, fileManager: fileManager))
        let teardownCommands = stableCleanupPaths(cleanupPaths).map { cleanup in
            WorktreeLifecycleCommand(
                id: "cleanup-\(commandIDComponent(cleanup.path))",
                label: "Remove \(cleanup.path)",
                command: "rm -rf -- \(shellQuote(cleanup.path))",
                workingDirectory: ".",
                timeoutSeconds: 300,
                reason: cleanup.reason
            )
        }

        return WorktreeLifecyclePlan(
            setupCommands: stableLifecycleCommands(setupCommands),
            teardownCommands: teardownCommands
        )
    }

    public static func commands(
        in plan: WorktreeLifecyclePlan,
        phase: WorktreeLifecyclePhase
    ) -> [WorktreeLifecycleCommand] {
        guard plan.enabled else { return [] }
        switch phase {
        case .setup:
            guard plan.setupOnCreate else { return [] }
            return plan.setupCommands.filter(\.enabled)
        case .teardown:
            guard plan.teardownOnRemove else { return [] }
            return plan.teardownCommands.filter(\.enabled)
        }
    }

    public static func validate(_ command: WorktreeLifecycleCommand) -> String? {
        let trimmedCommand = command.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty else { return "Command \(command.id) is empty." }
        guard isSafeWorkingDirectory(command.workingDirectory) else {
            return "Command \(command.id) has unsafe working directory \(command.workingDirectory)."
        }
        guard command.timeoutSeconds > 0 else {
            return "Command \(command.id) must have a positive timeout."
        }
        return nil
    }

    public static func validate(_ plan: WorktreeLifecyclePlan) -> [String] {
        (plan.setupCommands + plan.teardownCommands)
            .filter(\.enabled)
            .compactMap(validate)
    }

    public static func isSafeWorkingDirectory(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "." || WorktreeSyncManifestStore.isSafeRelativePath(trimmed)
    }

    private static func lifecycleCommand(
        from command: RepoEnvironmentCommand,
        phase: WorktreeLifecyclePhase,
        enabled: Bool
    ) -> WorktreeLifecycleCommand {
        let reason: String
        if enabled {
            reason = command.reason
        } else {
            reason = "\(command.reason) Disabled because .codex/environments/environment.toml already defines setup."
        }
        return WorktreeLifecycleCommand(
            id: "\(phase.rawValue)-\(command.id)",
            label: command.label,
            enabled: enabled,
            command: command.command,
            workingDirectory: command.workingDirectory,
            environment: command.environment,
            reason: reason
        )
    }

    private static func codexEnvironmentSetupCommand(
        projectRoot: String,
        fileManager: FileManager
    ) -> WorktreeLifecycleCommand? {
        let path = (projectRoot as NSString)
            .appendingPathComponent(".codex/environments/environment.toml")
        guard let data = fileManager.contents(atPath: path),
              let descriptor = try? TOMLDecoder().decode(CodexEnvironmentDescriptor.self, from: data),
              let script = descriptor.setup?.script.trimmingCharacters(in: .whitespacesAndNewlines),
              !script.isEmpty else {
            return nil
        }

        return WorktreeLifecycleCommand(
            id: "codex-environment-setup",
            label: "Run Codex environment setup",
            command: script,
            workingDirectory: ".",
            timeoutSeconds: 1_800,
            reason: "Tracked .codex/environments/environment.toml setup script."
        )
    }

    private static func cleanupPaths(from profile: RepoEnvironmentProfile) -> [CleanupPath] {
        profile.artifactPolicies.compactMap { policy in
            guard WorktreeSyncManifestStore.isSafeRelativePath(policy.path) else { return nil }
            switch policy.strategy {
            case .exclude, .isolatePerWorktree, .linkOrInstallFromLockfile:
                return CleanupPath(path: policy.path, reason: policy.reason)
            case .syncFromMain:
                return nil
            }
        }
    }

    private static func detectedCachePaths(
        projectRoot: String,
        fileManager: FileManager
    ) -> [CleanupPath] {
        WorktreeSyncManifestStore.knownWorkspaceCacheRelativePaths.compactMap { relativePath in
            guard WorktreeSyncManifestStore.isSafeRelativePath(relativePath) else { return nil }
            let absolutePath = (projectRoot as NSString).appendingPathComponent(relativePath)
            guard fileManager.fileExists(atPath: absolutePath) else { return nil }
            return CleanupPath(
                path: relativePath,
                reason: "Existing disposable workspace cache detected in the main checkout."
            )
        }
    }

    private static func stableLifecycleCommands(
        _ commands: [WorktreeLifecycleCommand]
    ) -> [WorktreeLifecycleCommand] {
        var seen: Set<String> = []
        return commands.filter { command in
            let key = "\(command.workingDirectory)\u{0}\(command.command)"
            guard seen.insert(key).inserted else { return false }
            return true
        }
    }

    private static func stableCleanupPaths(_ paths: [CleanupPath]) -> [CleanupPath] {
        var seen: Set<String> = []
        return paths
            .sorted { $0.path < $1.path }
            .filter { seen.insert($0.path).inserted }
    }

    private static func serialize(_ plan: WorktreeLifecyclePlan) -> String {
        var lines = [
            "# Burin worktree lifecycle plan. Edit this file to control setup",
            "# after a linked worktree is created and teardown before it is removed.",
            "schema_version = \(plan.schemaVersion)",
            "enabled = \(plan.enabled ? "true" : "false")",
            "setup_on_create = \(plan.setupOnCreate ? "true" : "false")",
            "teardown_on_remove = \(plan.teardownOnRemove ? "true" : "false")",
            ""
        ]

        append(commands: plan.setupCommands, table: "setup_commands", to: &lines)
        append(commands: plan.teardownCommands, table: "teardown_commands", to: &lines)
        return lines.joined(separator: "\n")
    }

    private static func append(
        commands: [WorktreeLifecycleCommand],
        table: String,
        to lines: inout [String]
    ) {
        for command in commands {
            lines.append("[[\(table)]]")
            lines.append("id = \(tomlString(command.id))")
            lines.append("label = \(tomlString(command.label))")
            lines.append("enabled = \(command.enabled ? "true" : "false")")
            lines.append("command = \(tomlCommandString(command.command))")
            lines.append("working_directory = \(tomlString(command.workingDirectory))")
            lines.append("timeout_seconds = \(command.timeoutSeconds)")
            if !command.environment.isEmpty {
                lines.append("environment = \(tomlInlineTable(command.environment))")
            }
            if let reason = command.reason, !reason.isEmpty {
                lines.append("reason = \(tomlString(reason))")
            }
            lines.append("")
        }
    }

    private static func commandIDComponent(_ value: String) -> String {
        let sanitized = value.map { character -> Character in
            if character.isLetter || character.isNumber { return character }
            return "-"
        }
        let collapsed = String(sanitized)
            .split(separator: "-")
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "path" : collapsed
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func tomlInlineTable(_ values: [String: String]) -> String {
        let pairs = values.keys.sorted().map { key in
            "\(key) = \(tomlString(values[key] ?? ""))"
        }
        return "{ \(pairs.joined(separator: ", ")) }"
    }

    private static func tomlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func tomlCommandString(_ value: String) -> String {
        value.contains("\n") ? tomlMultilineString(value) : tomlString(value)
    }

    private static func tomlMultilineString(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'''", with: "'\"'\"'")
        return "'''\n\(escaped)'''"
    }
}

private struct CleanupPath: Equatable {
    var path: String
    var reason: String
}

private struct CodexEnvironmentDescriptor: Decodable {
    var setup: CodexEnvironmentSetup?
}

private struct CodexEnvironmentSetup: Decodable {
    var script: String
}
