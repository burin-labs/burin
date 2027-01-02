//
//  PersonaInstaller.swift
//  BurinCore
//
//  Writes a persona manifest into either the repo-local or workspace-local
//  config directory, applying the user's overrides (model, budget,
//  schedule, repo scope, autonomy clamp). The Harn package persona is the
//  template; the installed copy is what actually runs.
//

import Foundation

public enum PersonaInstallScope: String, Codable, Sendable, CaseIterable {
    case repo
    case workspace

    public var displayName: String {
        switch self {
        case .repo: return "This repository"
        case .workspace: return "This workspace"
        }
    }
}

public struct PersonaInstallOverrides: Equatable, Sendable {
    public var modelOverride: String?
    public var maxTurns: Int?
    public var maxTokens: Int?
    public var maxUSD: Double?
    /// Optional schedule override expressed as a cron string. Replaces any
    /// existing schedule trigger; if nil, the manifest's triggers are kept
    /// as-is.
    public var schedule: String?
    /// Clamp the autonomy tier downwards. The installer never raises it
    /// above the manifest's declared tier.
    public var autonomyClamp: PersonaAutonomy?
    /// Optional repo slug to bind the installed persona to.
    public var repoSlug: String?

    public init(
        modelOverride: String? = nil,
        maxTurns: Int? = nil,
        maxTokens: Int? = nil,
        maxUSD: Double? = nil,
        schedule: String? = nil,
        autonomyClamp: PersonaAutonomy? = nil,
        repoSlug: String? = nil
    ) {
        self.modelOverride = modelOverride
        self.maxTurns = maxTurns
        self.maxTokens = maxTokens
        self.maxUSD = maxUSD
        self.schedule = schedule
        self.autonomyClamp = autonomyClamp
        self.repoSlug = repoSlug
    }
}

public enum PersonaInstallError: Error, LocalizedError, Equatable {
    case missingProjectRoot
    case writeFailed(String)
    case overridesViolatePolicy(String)

    public var errorDescription: String? {
        switch self {
        case .missingProjectRoot:
            return "No project is currently open — install scope requires a repo path."
        case .writeFailed(let why):
            return "Failed to install persona: \(why)"
        case .overridesViolatePolicy(let why):
            return "Overrides not allowed: \(why)"
        }
    }
}

public final class PersonaInstaller: @unchecked Sendable {
    private let projectRoot: () -> String?
    private let workspaceRoot: () -> String
    private let fileManager: FileManager

    public init(
        projectRoot: @escaping () -> String?,
        workspaceRoot: @escaping () -> String = { BurinPlatformPaths.burinDirectory },
        fileManager: FileManager = .default
    ) {
        self.projectRoot = projectRoot
        self.workspaceRoot = workspaceRoot
        self.fileManager = fileManager
    }

    /// Install a persona manifest at the given scope. Returns the resolved
    /// on-disk path of the installed file and the manifest as it was
    /// persisted (with overrides applied).
    @discardableResult
    public func install(
        _ template: PersonaManifest,
        scope: PersonaInstallScope,
        overrides: PersonaInstallOverrides = PersonaInstallOverrides()
    ) throws -> (path: String, manifest: PersonaManifest) {
        let resolved = try applyOverrides(to: template, overrides: overrides)
        let place = try place(for: scope)
        let directory = try resolveInstallDirectory(scope: scope)
        let path = (directory as NSString).appendingPathComponent("\(resolved.id).json")
        do {
            let data = try PersonaCatalog.encoder.encode(resolved)
            switch scope {
            case .repo: try ProjectHousekeeping.write(data, to: "\(place.folder)/\(resolved.id).json", in: place.root)
            case .workspace: try ProjectHousekeeping.writeOwn(data, to: path)
            }
        } catch {
            throw PersonaInstallError.writeFailed(String(describing: error))
        }
        return (path, resolved)
    }

    /// Remove an installed persona. No-op if the file isn't present.
    public func uninstall(id: String, scope: PersonaInstallScope) throws {
        let place = try place(for: scope)
        let directory = try resolveInstallDirectory(scope: scope)
        let path = (directory as NSString).appendingPathComponent("\(id).json")
        guard fileManager.fileExists(atPath: path) else { return }
        do {
            switch scope {
            case .repo: try ProjectHousekeeping.removeFile("\(place.folder)/\(id).json", in: place.root)
            case .workspace: try ProjectHousekeeping.removeFile("\(id).json", in: directory)
            }
        } catch {
            throw PersonaInstallError.writeFailed(String(describing: error))
        }
    }

    public func resolveInstallDirectory(scope: PersonaInstallScope) throws -> String {
        let place = try place(for: scope)
        return (place.root as NSString).appendingPathComponent(place.folder)
    }

    private func place(for scope: PersonaInstallScope) throws -> (root: String, folder: String) {
        switch scope {
        case .repo:
            guard let root = projectRoot(), !root.isEmpty else {
                throw PersonaInstallError.missingProjectRoot
            }
            return (root, ".burin/personas")
        case .workspace:
            return (workspaceRoot(), "personas")
        }
    }

    // MARK: - Override application

    private func applyOverrides(
        to template: PersonaManifest,
        overrides: PersonaInstallOverrides
    ) throws -> PersonaManifest {
        var modelPolicy = template.modelPolicy
        if let modelOverride = overrides.modelOverride, !modelOverride.isEmpty {
            guard template.modelPolicy.allowOverride else {
                throw PersonaInstallError.overridesViolatePolicy("This persona pins its model")
            }
            modelPolicy = PersonaModelPolicy(
                preferred: modelOverride,
                fallback: template.modelPolicy.fallback,
                allowOverride: template.modelPolicy.allowOverride
            )
        }

        let budgets = PersonaBudgets(
            maxTurns: overrides.maxTurns ?? template.budgets.maxTurns,
            maxTokens: overrides.maxTokens ?? template.budgets.maxTokens,
            maxUSD: overrides.maxUSD ?? template.budgets.maxUSD
        )

        var triggers = template.triggers
        if let schedule = overrides.schedule, !schedule.isEmpty {
            triggers.removeAll(where: { $0.kind == .schedule })
            triggers.append(PersonaTrigger(
                kind: .schedule,
                label: "Scheduled \(schedule)",
                value: schedule
            ))
        }

        let autonomy: PersonaAutonomy
        if let clamp = overrides.autonomyClamp {
            // Clamp can only lower the autonomy tier, never raise it.
            autonomy = clamp.privilegeRank < template.autonomy.privilegeRank ? clamp : template.autonomy
        } else {
            autonomy = template.autonomy
        }

        var fixtures = template.fixtures
        if let repo = overrides.repoSlug, !repo.isEmpty {
            fixtures = fixtures.map { rebindRepo(fixture: $0, repoSlug: repo) }
        }

        return PersonaManifest(
            id: template.id,
            name: template.name,
            description: template.description,
            version: template.version,
            iconName: template.iconName,
            pipeline: template.pipeline,
            autonomy: autonomy,
            sideEffect: template.sideEffect,
            riskyCapabilities: template.riskyCapabilities,
            triggers: triggers,
            tools: template.tools,
            budgets: budgets,
            modelPolicy: modelPolicy,
            handoffs: template.handoffs,
            contextPacks: template.contextPacks,
            evals: template.evals,
            receipts: template.receipts,
            fixtures: fixtures,
            harnPackage: template.harnPackage,
            source: template.source,
            installedFrom: template.id
        )
    }

    private func rebindRepo(fixture: PersonaFixture, repoSlug: String) -> PersonaFixture {
        guard case .dict(var payload) = fixture.payload else {
            return fixture
        }
        payload = rewriteRepoSlug(in: payload, repoSlug: repoSlug)
        return PersonaFixture(
            name: fixture.name,
            description: fixture.description,
            payload: .dict(payload),
            estimatedCostCents: fixture.estimatedCostCents
        )
    }

    private func rewriteRepoSlug(
        in dict: [String: HarnValue],
        repoSlug: String
    ) -> [String: HarnValue] {
        var updated = dict
        for (key, value) in dict {
            if key == "repo", case .string = value {
                updated[key] = .string(repoSlug)
            } else if case .dict(let inner) = value {
                updated[key] = .dict(rewriteRepoSlug(in: inner, repoSlug: repoSlug))
            }
        }
        return updated
    }
}
