import Foundation

/// Neural-runtime facts that gate whether an installed guard model can run.
public enum HarnGuardNeuralRuntimeState: String, Sendable, Equatable {
    /// `security.guard_neural_runtime` is off.
    case featureFlagOff
    /// Feature flag is on, but no `harn-guard-neural` companion binary is present.
    case companionMissing
    /// Feature flag is on and a companion binary is available.
    case available
}

/// Typed availability projection for guard neural models.
///
/// Keeps four concepts distinct:
/// 1. preferred model (stored preference, may be uninstalled)
/// 2. selectable candidates (installed + integrity-valid)
/// 3. effective active model (selectable + usable runtime), otherwise `nil`
/// 4. non-neural fallback protection (heuristic Local ML / Spotlight)
public struct HarnGuardModelAvailability: Sendable, Equatable {
    public let preferredModelID: String
    public let models: [HarnGuardModelInfo]
    public let neuralRuntime: HarnGuardNeuralRuntimeState
    public let selectableModels: [HarnGuardModelInfo]
    public let effectiveActiveModelID: String?

    public init(
        preferredModelID: String,
        models: [HarnGuardModelInfo],
        neuralRuntime: HarnGuardNeuralRuntimeState,
        selectableModels: [HarnGuardModelInfo],
        effectiveActiveModelID: String?
    ) {
        self.preferredModelID = preferredModelID
        self.models = models
        self.neuralRuntime = neuralRuntime
        self.selectableModels = selectableModels
        self.effectiveActiveModelID = effectiveActiveModelID
    }

    public var isNeuralRuntimeUsable: Bool {
        neuralRuntime == .available
    }

    /// True when the stored preference is not currently the effective active model.
    public var retainsPreInstallPreference: Bool {
        preferredModelID != effectiveActiveModelID
    }

    /// Explicit non-neural protection users still have when no neural model can run.
    public var fallbackProtectionSummary: String {
        switch neuralRuntime {
        case .featureFlagOff:
            return """
            Neural runtime is disabled. Local ML uses the built-in heuristic classifier \
            with Spotlight framing until the neural runtime flag is enabled and a verified \
            model is installed.
            """
        case .companionMissing:
            return """
            Neural runtime companion is not bundled. Local ML uses the built-in heuristic \
            classifier with Spotlight framing until a verified model and neural companion \
            are available.
            """
        case .available:
            if effectiveActiveModelID != nil {
                return "Neural guard model is active for Local ML scoring; Spotlight framing still applies."
            }
            if !selectableModels.isEmpty {
                return """
                A verified neural model is installed but not selected as the active preference. \
                Local ML uses the built-in heuristic classifier with Spotlight framing until you \
                choose an installed verified model as Active.
                """
            }
            return """
            No verified installed neural model is available. Local ML uses the built-in \
            heuristic classifier with Spotlight framing until you install and verify a model.
            """
        }
    }

    public static func neuralRuntimeState(
        featureEnabled: Bool,
        companionPresent: Bool
    ) -> HarnGuardNeuralRuntimeState {
        if !featureEnabled { return .featureFlagOff }
        if !companionPresent { return .companionMissing }
        return .available
    }

    /// Installed models that passed integrity verification.
    public static func isSelectableCandidate(_ model: HarnGuardModelInfo) -> Bool {
        model.isInstalled && model.integrity == .ok
    }

    public static func resolve(
        preferredModelID: String?,
        models: [HarnGuardModelInfo],
        neuralRuntimeFeatureEnabled: Bool,
        neuralCompanionPresent: Bool
    ) -> HarnGuardModelAvailability {
        let preferred = normalizedPreferredModelID(preferredModelID)
        let selectable = models.filter(isSelectableCandidate(_:))
        let runtime = neuralRuntimeState(
            featureEnabled: neuralRuntimeFeatureEnabled,
            companionPresent: neuralCompanionPresent
        )

        let effective: String?
        if runtime == .available,
           selectable.contains(where: { $0.id == preferred }) {
            effective = preferred
        } else {
            // Removed, corrupt, gated/uninstalled, or runtime-unavailable preferences
            // never surface as the effective active model.
            effective = nil
        }

        return HarnGuardModelAvailability(
            preferredModelID: preferred,
            models: models,
            neuralRuntime: runtime,
            selectableModels: selectable,
            effectiveActiveModelID: effective
        )
    }

    public static func normalizedPreferredModelID(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? HarnGuardModelManager.recommendedModelID : trimmed
    }

    /// Preferred catalog id from user defaults (preference only; not effective availability).
    public static func preferredModelID(defaults: UserDefaults = .standard) -> String {
        normalizedPreferredModelID(
            defaults.string(forKey: SecurityDetectionMode.guardModelDefaultsKey)
        )
    }

    /// Effective neural model id for Local ML execution, or `nil` when none can run.
    public static func resolvedSecurityGuardModel(
        securityMode: SecurityDetectionMode?,
        preferredModelID: String?,
        models: [HarnGuardModelInfo],
        neuralRuntimeFeatureEnabled: Bool,
        neuralCompanionPresent: Bool
    ) -> String? {
        guard securityMode == .localMl else { return nil }
        return resolve(
            preferredModelID: preferredModelID,
            models: models,
            neuralRuntimeFeatureEnabled: neuralRuntimeFeatureEnabled,
            neuralCompanionPresent: neuralCompanionPresent
        ).effectiveActiveModelID
    }
}

/// Process-local cache so Settings UI and agent config share one availability inventory.
public enum HarnGuardModelSnapshotCache {
    private struct Entry: Sendable {
        let snapshot: HarnGuardModelSnapshot
        let projectRoot: String?
        let storedAt: Date
    }

    private static let box = MutexBox<Entry?>(initialState: nil)

    public static func store(_ snapshot: HarnGuardModelSnapshot, projectRoot: String?) {
        box.withLock {
            $0 = Entry(snapshot: snapshot, projectRoot: normalize(projectRoot), storedAt: Date())
        }
    }

    public static func clear() {
        box.withLock { $0 = nil }
    }

    public static func cachedSnapshot(
        projectRoot: String?,
        maxAge: TimeInterval = 60
    ) -> HarnGuardModelSnapshot? {
        let normalizedRoot = normalize(projectRoot)
        return box.withLock { entry in
            guard let entry else { return nil }
            guard entry.projectRoot == normalizedRoot else { return nil }
            guard Date().timeIntervalSince(entry.storedAt) <= maxAge else { return nil }
            return entry.snapshot
        }
    }

    private static func normalize(_ projectRoot: String?) -> String? {
        guard let projectRoot else { return nil }
        let trimmed = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
