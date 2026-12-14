//
//  ExtensionRegistry.swift
//  burin
//
//  The observable host-side registry of installed extensions. Replaces the
//  legacy `ExtensionManager` (extension.json + CapabilityDeclaration) with the
//  unified `Contribution` model loaded from `.harnpack` metadata via
//  `ExtensionStore`. Pure model/IO lives in `ExtensionStore` (cross-platform);
//  this Combine-gated wrapper exposes published state to SwiftUI (macOS).
//
//  Guarded behind `canImport(Combine)` for the same reason as the type it
//  replaces: the published hooks are consumed directly by BurinApp views, and
//  BurinApp is macOS-only.
//

import Foundation

#if canImport(Combine)
import Combine

@MainActor
public final class ExtensionRegistry: ObservableObject {
    public static let shared = ExtensionRegistry()

    /// All installed extensions (enabled and disabled).
    @Published public private(set) var extensions: [InstalledExtension] = []
    /// Non-fatal load problems, surfaced in the extensions UI.
    @Published public private(set) var loadErrors: [String] = []

    private let store: ExtensionStore
    private var firstPartyCheck: @Sendable (String) -> Bool

    public init(
        store: ExtensionStore = ExtensionStore(),
        firstPartyCheck: @escaping @Sendable (String) -> Bool = ExtensionRegistry.defaultFirstPartyCheck
    ) {
        self.store = store
        self.firstPartyCheck = firstPartyCheck
    }

    // `nonisolated`: the value is a pure `@Sendable` closure that needs no
    // main-actor isolation, so it can be used as a default argument / read from
    // any context (e.g. HarnpackImporter) without a Swift-6 isolation warning.
    /// First-party = signed by a trusted Burin-Labs key. Until the unified
    /// signer registry lands, fall back to a publisher-name heuristic so the
    /// UI can still distinguish first- vs third-party install warnings.
    public nonisolated static let defaultFirstPartyCheck: @Sendable (String) -> Bool = { id in
        id.hasPrefix("harn-") || id.hasPrefix("@burin/") || id.hasPrefix("burin-")
    }

    // MARK: - Scanning

    public func scan(projectRoot: String? = nil, workspaceTrust: WorkspaceTrustLevel? = nil) {
        let trustLevel =
            projectRoot.map {
                WorkspaceTrustStore.effectiveTrustLevel(projectRoot: $0, explicitTrust: workspaceTrust)
            } ?? .trusted

        var installed = store.loadInstalled(firstPartyCheck: firstPartyCheck)

        // An untrusted workspace may not auto-enable project-scoped packs.
        // (Today extensions install user-globally; project-scoped install is a
        // follow-up, so this gate is forward-looking but cheap to honor.)
        if !trustLevel.allowsProjectCapabilities {
            installed = installed.map { ext in
                var ext = ext
                if !ext.isFirstParty { ext.isEnabled = false }
                return ext
            }
        }
        extensions = installed
        loadErrors = []
    }

    // MARK: - Contribution queries

    /// Enabled contributions of a kind across all installed extensions,
    /// each paired with its owning extension for `extension_id` scoping and
    /// asset resolution.
    public func contributions(ofKind kind: String) -> [(installed: InstalledExtension, contribution: Contribution)] {
        extensions.flatMap { ext in
            ext.contributions(ofKind: kind).map { (ext, $0) }
        }
    }

    /// The first enabled previewer whose globs match `path`, if any.
    public func previewer(forFile path: String)
        -> (installed: InstalledExtension, contribution: Contribution)? {
        for entry in contributions(ofKind: ContributionKind.preview) {
            let globs = entry.contribution.config["globs"]?.stringArray ?? []
            let activation = entry.contribution.activation.map { [$0] } ?? []
            if (globs + activation).contains(where: { Self.glob($0, matches: path) }) {
                return entry
            }
        }
        return nil
    }

    /// Reuses BurinCore's `GlobMatcher` with basename matching so `*.tex`
    /// matches an absolute file path.
    static func glob(_ pattern: String, matches path: String) -> Bool {
        GlobMatcher(pattern: pattern, options: .matchBasename).matches(path)
    }

    /// Enabled language contributions whose extension set or `when` matches.
    public func languageContribution(forFile path: String)
        -> (installed: InstalledExtension, contribution: Contribution)? {
        for entry in contributions(ofKind: ContributionKind.language) {
            let exts = entry.contribution.config["extensions"]?.stringArray ?? []
            let matchesExt = exts.contains { (path as NSString).pathExtension == $0.replacingOccurrences(of: ".", with: "") }
            let activation = entry.contribution.activation
            let matchesWhen = activation.map { Self.glob($0, matches: path) } ?? false
            if matchesExt || matchesWhen { return entry }
        }
        return nil
    }

    // MARK: - Enable / disable

    public func setEnabled(_ extensionId: String, enabled: Bool) {
        guard let idx = extensions.firstIndex(where: { $0.id == extensionId }) else { return }
        extensions[idx].isEnabled = enabled
        var state = store.loadState()
        var disabled = Set(state.disabled)
        if enabled { disabled.remove(extensionId) } else { disabled.insert(extensionId) }
        state.disabled = disabled.sorted()
        try? store.saveState(state)
    }

    public func isEnabled(_ extensionId: String) -> Bool {
        extensions.first(where: { $0.id == extensionId })?.isEnabled ?? false
    }

    // MARK: - Recommendations

    /// Ids from the project's checked-in `.burin/extensions.json` that aren't
    /// already installed and haven't been marked unwanted — the input to the
    /// non-intrusive first-time-setup recommender (surfaced via the
    /// CrystallizationInbox; UI wiring is a follow-up).
    public func recommendedNotInstalled(projectRoot: String) -> [String] {
        let recs = ProjectExtensionRecommendations.load(projectRoot: projectRoot)
        let installedIds = Set(extensions.map { $0.id })
        let unwanted = Set(recs.unwantedRecommendations)
        return recs.recommendations.filter {
            !installedIds.contains($0) && !unwanted.contains($0)
        }
    }

    // MARK: - Commands

    /// All enabled `editor.command` contributions as palette-ready commands.
    public var commands: [ContributionCommand] {
        contributions(ofKind: ContributionKind.command).map {
            ContributionCommand(extensionId: $0.installed.id, basePath: $0.installed.basePath, contribution: $0.contribution)
        }
    }

    /// Run a command contribution by invoking its pack-relative `.harn`
    /// handler through the bundled harn binary in the project directory.
    /// Returns the handler's stdout (or an error string). Unlike the legacy
    /// shell-script path, commands are Harn modules — sandboxable and routed
    /// through the host capability surface.
    public func runCommand(_ command: ContributionCommand, projectRoot: String?) async -> String {
        guard let handler = command.handler, !handler.isEmpty else {
            return "Error: command \(command.id) declares no handler"
        }
        guard let harn = HarnVMBridge.findBundledBinary(named: "harn") else {
            return "Error: harn binary unavailable"
        }
        let handlerPath = (command.basePath as NSString).appendingPathComponent(handler)
        var env = ProcessInfo.processInfo.environment
        env["BURIN_PROJECT_ROOT"] = projectRoot ?? ""
        env["BURIN_EXTENSION_ID"] = command.extensionId
        do {
            return try SubprocessDrain.run(
                executable: harn,
                arguments: ["run", handlerPath],
                currentDirectory: projectRoot,
                environment: env,
                timeout: nil,
                standardInput: .inherit,
                outputMode: .combined
            ).stdout
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }
}

#endif  // canImport(Combine)
