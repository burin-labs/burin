//
//  PersonaManagerStore.swift
//  BurinApp
//
//  ObservableObject backing the persona manager UI. Wraps the BurinCore
//  PersonaManager facade and translates async loads / installs / fixture runs
//  into UI-side state.
//

import Foundation
import Combine
import BurinCore

@MainActor
final class PersonaManagerStore: ObservableObject {
    @Published private(set) var snapshot: PersonaCatalogSnapshot
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var lastError: String?
    @Published var selectedManifestId: String?
    @Published private(set) var lastFixtureRun: PersonaFixtureRunResult?
    @Published private(set) var isRunningFixture: Bool = false
    @Published private(set) var fixtureError: String?

    let manager: PersonaManager
    private let workspaceTrust: WorkspaceTrustLevel?

    init(manager: PersonaManager, workspaceTrust: WorkspaceTrustLevel? = nil) {
        self.manager = manager
        self.workspaceTrust = workspaceTrust
        self.snapshot = manager.loadLocalSnapshot(workspaceTrust: workspaceTrust)
        if let first = snapshot.personas.first {
            self.selectedManifestId = first.id
        }
    }

    var personas: [PersonaManifest] { snapshot.personas }

    var selectedManifest: PersonaManifest? {
        guard let id = selectedManifestId else { return nil }
        return snapshot.personas.first(where: { $0.id == id })
    }

    func select(_ manifest: PersonaManifest) {
        selectedManifestId = manifest.id
        lastFixtureRun = nil
        fixtureError = nil
    }

    func reload() async {
        isLoading = true
        lastError = nil
        let next = manager.load(workspaceTrust: workspaceTrust)
        snapshot = next
        if selectedManifestId == nil {
            selectedManifestId = next.personas.first?.id
        }
        isLoading = false
    }

    @discardableResult
    func install(
        _ manifest: PersonaManifest,
        scope: PersonaInstallScope,
        overrides: PersonaInstallOverrides
    ) -> (path: String, manifest: PersonaManifest)? {
        do {
            let result = try manager.installer.install(manifest, scope: scope, overrides: overrides)
            // Refresh local snapshot so the installed copy appears in the
            // appropriate section.
            snapshot = manager.loadLocalSnapshot(workspaceTrust: workspaceTrust)
            return result
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func uninstall(id: String, scope: PersonaInstallScope) {
        do {
            try manager.installer.uninstall(id: id, scope: scope)
            snapshot = manager.loadLocalSnapshot(workspaceTrust: workspaceTrust)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func runFixture(_ manifest: PersonaManifest, fixtureName: String) async {
        isRunningFixture = true
        fixtureError = nil
        defer { isRunningFixture = false }
        do {
            let result = try await manager.runFixture(manifest, named: fixtureName)
            lastFixtureRun = result
        } catch {
            fixtureError = error.localizedDescription
            lastFixtureRun = nil
        }
    }

}
