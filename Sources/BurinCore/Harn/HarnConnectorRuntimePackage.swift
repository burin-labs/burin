//
//  HarnConnectorRuntimePackage.swift
//  BurinCore
//
//  Project-optional package boundary for Harn connector registry commands.
//

import Foundation

public enum HarnConnectorRuntimePackageError: Error, LocalizedError {
    case bundledResourcesUnavailable
    case bundledPackageIncomplete
    case stagingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .bundledResourcesUnavailable:
            return "Burin's connected-service resources are unavailable."
        case .bundledPackageIncomplete:
            return "Burin's connected-service package is incomplete. Reinstall Burin and try again."
        case .stagingFailed(let detail):
            return "Burin could not prepare connected services: \(detail)"
        }
    }
}

/// A trusted Harn package boundary for connector registry and setup commands.
/// The active code project remains untouched. Project-free sessions receive a
/// short-lived projection of Burin's signed, bundled package metadata.
public final class HarnConnectorRuntimePackage: @unchecked Sendable {
    public let workingDirectory: URL
    private let stagedDirectory: URL?
    private let fileManager: FileManager
    private let lock = NSLock()
    private var isCleanedUp = false

    private init(workingDirectory: URL, stagedDirectory: URL?, fileManager: FileManager) {
        self.workingDirectory = workingDirectory
        self.stagedDirectory = stagedDirectory
        self.fileManager = fileManager
    }

    deinit { cleanup() }

    public func cleanup() {
        let target: URL? = lock.withLock {
            guard !isCleanedUp else { return nil }
            isCleanedUp = true
            return stagedDirectory
        }
        guard let target else { return }
        try? fileManager.removeItem(at: target)
    }

    public static func prepare(
        projectRoot: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = BurinCoreResources.bundle,
        fileManager: FileManager = .default,
        trustStore: WorkspaceTrustStore = .shared
    ) throws -> HarnConnectorRuntimePackage {
        // The manifest can name connectors, so it counts once the folder is trusted.
        let project = URL(fileURLWithPath: projectRoot, isDirectory: true).standardizedFileURL
        if fileManager.fileExists(atPath: project.appendingPathComponent("harn.toml").path),
           trustStore.allowsProjectPrograms(in: project.path) {
            return Self(workingDirectory: project, stagedDirectory: nil, fileManager: fileManager)
        }

        if let installPath = environment["BURIN_INSTALL_REPO_ROOT"] {
            let install = URL(fileURLWithPath: installPath, isDirectory: true).standardizedFileURL
            if fileManager.fileExists(atPath: install.appendingPathComponent("harn.toml").path) {
                return Self(workingDirectory: install, stagedDirectory: nil, fileManager: fileManager)
            }
        }

        return try prepareBundledProjection(bundle: bundle, fileManager: fileManager)
    }

    /// Stage Burin's own bundled package projection, ignoring any manifest the
    /// open project happens to carry.
    ///
    /// `prepare` prefers the project's boundary because connector commands act
    /// on the project. Readiness asks a different question — whether *Burin's*
    /// runtime is intact — so it always needs the bundled projection.
    public static func prepareBundledProjection(
        bundle: Bundle = BurinCoreResources.bundle,
        fileManager: FileManager = .default
    ) throws -> HarnConnectorRuntimePackage {
        guard let resources = bundle.resourceURL else {
            throw HarnConnectorRuntimePackageError.bundledResourcesUnavailable
        }
        let manifest = resources.appendingPathComponent("harn-runtime.toml")
        let capabilities = resources.appendingPathComponent("harn-static-check-capabilities.json")
        let projection = resources.appendingPathComponent("harn-package-state", isDirectory: true)
        let lockfile = projection.appendingPathComponent("project/harn.lock")
        let packageState = projection.appendingPathComponent("state", isDirectory: true)
        let pipelines = resources.appendingPathComponent("pipelines", isDirectory: true)
        guard [manifest, capabilities, lockfile, packageState, pipelines].allSatisfy({
            fileManager.fileExists(atPath: $0.path)
        }) else {
            throw HarnConnectorRuntimePackageError.bundledPackageIncomplete
        }

        let staging = fileManager.temporaryDirectory.appendingPathComponent(
            "burin-connector-runtime-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
            try fileManager.copyItem(at: manifest, to: staging.appendingPathComponent("harn.toml"))
            try fileManager.copyItem(at: capabilities, to: staging.appendingPathComponent(capabilities.lastPathComponent))
            try fileManager.copyItem(at: lockfile, to: staging.appendingPathComponent("harn.lock"))
            try fileManager.copyItem(at: packageState, to: staging.appendingPathComponent(".harn"))
            try fileManager.createSymbolicLink(
                at: staging.appendingPathComponent("pipelines", isDirectory: true),
                withDestinationURL: pipelines
            )
            return Self(workingDirectory: staging, stagedDirectory: staging, fileManager: fileManager)
        } catch {
            try? fileManager.removeItem(at: staging)
            throw HarnConnectorRuntimePackageError.stagingFailed(error.localizedDescription)
        }
    }
}
