//
//  RepoEnvironmentProfile.swift
//  BurinCore
//
//  Deterministic repository environment profile used by worktree bootstrap,
//  the IDE, and the TUI. The profile records the repo-specific setup and
//  verification contract so isolated workers do not have to rediscover it.
//

import Foundation

public struct RepoEnvironmentCommand: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var command: String
    public var workingDirectory: String
    public var environment: [String: String]
    public var reason: String

    public init(
        id: String,
        label: String,
        command: String,
        workingDirectory: String = ".",
        environment: [String: String] = [:],
        reason: String
    ) {
        self.id = id
        self.label = label
        self.command = command
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.reason = reason
    }
}

public struct RepoArtifactPolicy: Codable, Equatable, Sendable, Identifiable {
    public enum Strategy: String, Codable, Sendable {
        case exclude
        case isolatePerWorktree
        case linkOrInstallFromLockfile
        case syncFromMain
    }

    public var id: String { path }
    public var path: String
    public var strategy: Strategy
    public var cachePath: String?
    public var reason: String

    public init(path: String, strategy: Strategy, cachePath: String? = nil, reason: String) {
        self.path = path
        self.strategy = strategy
        self.cachePath = cachePath
        self.reason = reason
    }
}

public struct RepoConcurrencyGuard: Codable, Equatable, Sendable, Identifiable {
    public var id: String { "\(scope):\(system)" }
    public var system: String
    public var scope: String
    public var policy: String
    public var environment: [String: String]

    public init(system: String, scope: String, policy: String, environment: [String: String] = [:]) {
        self.system = system
        self.scope = scope
        self.policy = policy
        self.environment = environment
    }
}

public struct RepoEnvironmentProfile: Codable, Equatable, Sendable {
    public static let fileName = "environment-profile.json"
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var packageManagers: [String]
    public var runtimes: [String]
    public var setupCommands: [RepoEnvironmentCommand]
    public var testCommands: [RepoEnvironmentCommand]
    public var serviceCommands: [RepoEnvironmentCommand]
    /// The repository's own declared checks (Makefile, justfile, package
    /// scripts, CI steps), derived by the shared Harn profile.
    public var checkCommands: [RepoEnvironmentCommand]
    public var conventionFiles: [String]
    public var lockFiles: [String]
    public var containerRequirements: [String]
    public var artifactPolicies: [RepoArtifactPolicy]
    public var concurrencyGuards: [RepoConcurrencyGuard]
    public var mcpConfigPolicy: RepoArtifactPolicy?

    public init(
        schemaVersion: Int = RepoEnvironmentProfile.currentSchemaVersion,
        packageManagers: [String] = [],
        runtimes: [String] = [],
        setupCommands: [RepoEnvironmentCommand] = [],
        testCommands: [RepoEnvironmentCommand] = [],
        serviceCommands: [RepoEnvironmentCommand] = [],
        checkCommands: [RepoEnvironmentCommand] = [],
        conventionFiles: [String] = [],
        lockFiles: [String] = [],
        containerRequirements: [String] = [],
        artifactPolicies: [RepoArtifactPolicy] = [],
        concurrencyGuards: [RepoConcurrencyGuard] = [],
        mcpConfigPolicy: RepoArtifactPolicy? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.packageManagers = packageManagers
        self.runtimes = runtimes
        self.setupCommands = setupCommands
        self.testCommands = testCommands
        self.serviceCommands = serviceCommands
        self.checkCommands = checkCommands
        self.conventionFiles = conventionFiles
        self.lockFiles = lockFiles
        self.containerRequirements = containerRequirements
        self.artifactPolicies = artifactPolicies
        self.concurrencyGuards = concurrencyGuards
        self.mcpConfigPolicy = mcpConfigPolicy
    }

    public static func path(projectRoot: String) -> String {
        let burinDir = (projectRoot as NSString).appendingPathComponent(".burin")
        return (burinDir as NSString).appendingPathComponent(fileName)
    }

    public static func load(projectRoot: String, fileManager: FileManager = .default) throws -> Self? {
        let profilePath = path(projectRoot: projectRoot)
        guard fileManager.fileExists(atPath: profilePath) else { return nil }
        let data = try Data(contentsOf: URL(fileURLWithPath: profilePath))
        return try JSONDecoder().decode(Self.self, from: data)
    }

    public func save(projectRoot: String, fileManager: FileManager = .default) throws {
        let profilePath = Self.path(projectRoot: projectRoot)
        let parent = (profilePath as NSString).deletingLastPathComponent
        if !fileManager.fileExists(atPath: parent) {
            try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        try data.write(to: URL(fileURLWithPath: profilePath), options: .atomic)
    }
}

public struct RepoEnvironmentProfileCommandSummary: Codable, Equatable, Sendable {
    public var total: Int
    public var runnable: Int

    public init(total: Int = 0, runnable: Int = 0) {
        self.total = total
        self.runnable = runnable
    }
}

public struct RepoEnvironmentProfileDoctorReport: Codable, Equatable, Sendable {
    public var profilePath: String
    public var profileExists: Bool
    public var source: String
    public var valid: Bool
    public var schemaVersion: Int?
    public var setupCommands: RepoEnvironmentProfileCommandSummary
    public var testCommands: RepoEnvironmentProfileCommandSummary
    public var serviceCommands: RepoEnvironmentProfileCommandSummary
    public var artifactPolicies: Int
    public var concurrencyGuards: Int
    public var issues: [String]

    public init(
        profilePath: String,
        profileExists: Bool,
        source: String,
        schemaVersion: Int?,
        setupCommands: RepoEnvironmentProfileCommandSummary = .init(),
        testCommands: RepoEnvironmentProfileCommandSummary = .init(),
        serviceCommands: RepoEnvironmentProfileCommandSummary = .init(),
        artifactPolicies: Int = 0,
        concurrencyGuards: Int = 0,
        issues: [String] = []
    ) {
        self.profilePath = profilePath
        self.profileExists = profileExists
        self.source = source
        self.valid = issues.isEmpty
        self.schemaVersion = schemaVersion
        self.setupCommands = setupCommands
        self.testCommands = testCommands
        self.serviceCommands = serviceCommands
        self.artifactPolicies = artifactPolicies
        self.concurrencyGuards = concurrencyGuards
        self.issues = issues
    }
}

public struct RepoEnvironmentProfileDoctorInspection: Equatable, Sendable {
    public var profile: RepoEnvironmentProfile
    public var report: RepoEnvironmentProfileDoctorReport
    public var usingDetectedFallback: Bool

    public init(
        profile: RepoEnvironmentProfile,
        report: RepoEnvironmentProfileDoctorReport,
        usingDetectedFallback: Bool
    ) {
        self.profile = profile
        self.report = report
        self.usingDetectedFallback = usingDetectedFallback
    }
}

/// Thin facade over the shared Harn profile-doctor implementation
/// (`workspace/env.harn doctor`, backed by `lib/host/env-doctor.harn`). The
/// validation contract used to live here natively AND in Rust
/// (`burin_tui_util::env_profile_commands::validate_profile_contract`); both
/// native validators were retired in the host-seam consolidation. This enum
/// now only forwards to `EnvironmentPipeline`, keeping the same call surface
/// for the worktree-manager UI. Fallbacks apply only when the pipeline cannot
/// be run (e.g. the pinned harn binary is missing) — a degraded, side-effect-
/// free report rather than a second implementation.
public enum RepoEnvironmentProfileDoctor {
    public static let savedProfileSource = ".burin/environment-profile.json"
    public static let detectedProfileSource = "detected project markers"

    /// Issue surfaced when the shared Harn doctor pipeline could not be run.
    /// Reported as an issue (rather than an empty issue list) so the validation
    /// gate fails *closed*: a broken pipeline must not silently mark a profile
    /// valid or let an unvalidated save through.
    static let pipelineUnavailableIssue =
        "environment profile doctor is unavailable (the harn pipeline could not be run)."

    public static func inspect(
        projectRoot: String,
        fileManager: FileManager = .default
    ) -> RepoEnvironmentProfileDoctorInspection {
        if let inspection = EnvironmentPipeline.doctorInspection(projectRoot: projectRoot) {
            return inspection
        }
        // Pipeline unavailable: degrade without inventing a native validator,
        // and fail closed (an issue means `valid == false`).
        let path = RepoEnvironmentProfile.path(projectRoot: projectRoot)
        let profileExists = fileManager.fileExists(atPath: path)
        let profile = EnvironmentPipeline.deriveProfile(projectRoot: projectRoot)
            ?? RepoEnvironmentProfile()
        return RepoEnvironmentProfileDoctorInspection(
            profile: profile,
            report: RepoEnvironmentProfileDoctorReport(
                profilePath: path,
                profileExists: profileExists,
                source: profileExists ? savedProfileSource : detectedProfileSource,
                schemaVersion: nil,
                issues: [pipelineUnavailableIssue]
            ),
            usingDetectedFallback: false
        )
    }

    public static func report(
        profile: RepoEnvironmentProfile,
        projectRoot: String,
        source: String,
        profileExists: Bool,
        additionalIssues: [String] = []
    ) -> RepoEnvironmentProfileDoctorReport {
        if var report = EnvironmentPipeline.doctorReport(
            profile: profile,
            projectRoot: projectRoot,
            source: source,
            profileExists: profileExists
        ) {
            if !additionalIssues.isEmpty {
                report.issues = additionalIssues + report.issues
                report.valid = report.issues.isEmpty
            }
            return report
        }
        // Pipeline unavailable: fail closed with the caller's issues plus an
        // unavailable marker, so `validate` never silently returns "ok".
        return RepoEnvironmentProfileDoctorReport(
            profilePath: RepoEnvironmentProfile.path(projectRoot: projectRoot),
            profileExists: profileExists,
            source: source,
            schemaVersion: profile.schemaVersion,
            issues: additionalIssues + [pipelineUnavailableIssue]
        )
    }

    public static func validate(_ profile: RepoEnvironmentProfile) -> [String] {
        report(
            profile: profile,
            projectRoot: ".",
            source: savedProfileSource,
            profileExists: true
        ).issues
    }
}
