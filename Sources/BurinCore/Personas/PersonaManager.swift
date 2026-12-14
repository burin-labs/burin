//
//  PersonaManager.swift
//  BurinCore
//
//  Single facade over the PersonaCatalog + PersonaInstaller +
//  PersonaFixtureRunner. The Burin Code persona-manager UI binds to one
//  instance of this.
//
//  The manager is also what decides install scope ergonomics — when the user
//  hits "Install for this repo" it routes to the installer with `.repo`, and
//  when there is no project open it falls back to `.workspace`.
//

import Foundation

public final class PersonaManager: @unchecked Sendable {
    public let catalog: PersonaCatalog
    public let installer: PersonaInstaller
    public let fixtureRunner: PersonaFixtureRunner

    private let projectRootProvider: () -> String?

    public init(
        projectRoot: @escaping () -> String?,
        executor: PersonaPipelineExecuting? = nil,
        packageLoader: PersonaPackageLoading = HarnPersonaCatalogLoader()
    ) {
        self.catalog = PersonaCatalog(
            projectRoot: projectRoot,
            packageLoader: packageLoader
        )
        self.installer = PersonaInstaller(projectRoot: projectRoot)
        self.fixtureRunner = PersonaFixtureRunner(
            executor: executor ?? SyntheticPersonaPipelineExecutor()
        )
        self.projectRootProvider = projectRoot
    }

    /// Convenience: pull the local snapshot, useful for the initial UI render.
    public func loadLocalSnapshot(workspaceTrust: WorkspaceTrustLevel? = nil) -> PersonaCatalogSnapshot {
        catalog.loadLocalSnapshot(workspaceTrust: workspaceTrust)
    }

    public func load(workspaceTrust: WorkspaceTrustLevel? = nil) -> PersonaCatalogSnapshot {
        catalog.loadLocalSnapshot(workspaceTrust: workspaceTrust)
    }

    /// Install with sensible scope defaulting: repo when a project is open,
    /// workspace otherwise. The UI surfaces both options explicitly anyway,
    /// but CLI / hotkey paths benefit from a sane default.
    @discardableResult
    public func installWithDefaultScope(
        _ template: PersonaManifest,
        overrides: PersonaInstallOverrides = PersonaInstallOverrides()
    ) throws -> (path: String, manifest: PersonaManifest) {
        let scope: PersonaInstallScope = (projectRootProvider()?.isEmpty == false) ? .repo : .workspace
        return try installer.install(template, scope: scope, overrides: overrides)
    }

    /// Run a named fixture against a persona, returning the structured result
    /// the UI uses to render transcript + handoffs + receipt + cost.
    public func runFixture(
        _ manifest: PersonaManifest,
        named: String
    ) async throws -> PersonaFixtureRunResult {
        try await fixtureRunner.run(manifest: manifest, fixtureNamed: named)
    }
}
