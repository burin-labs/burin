//
//  PrivacyProfileStore.swift
//  BurinApp
//
//  Live IDE projection of the shared Burin privacy profile.
//

import BurinCore
import Combine
import SwiftUI

@MainActor
final class PrivacyProfileStore: ObservableObject {
    static let shared = PrivacyProfileStore()

    @Published private(set) var profile: PrivacyProfile
    /// False until a person chooses; until then inference stays local.
    @Published private(set) var isSaved: Bool
    @Published private(set) var persistenceError: String?

    private let configPath: String
    private var subscriptions: Set<AnyCancellable> = []

    init(
        configPath: String = PrivacyProfile.configPath(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.configPath = configPath
        do {
            let saved = try PrivacyProfile.loadSaved(path: configPath)
            self.profile = saved ?? PrivacyProfile()
            self.isSaved = saved != nil
        } catch {
            self.profile = PrivacyProfile()
            self.isSaved = false
            self.persistenceError = SettingsL10n.Privacy.readError
        }
        notificationCenter.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.reloadFromDisk() }
            .store(in: &subscriptions)
        if configPath == PrivacyProfile.configPath() {
            FolderTrustWatcher.shared.privacyChanges
                .sink { [weak self] _ in self?.reloadFromDisk() }
                .store(in: &subscriptions)
        }
    }

    func setInferenceReach(_ value: InferenceReach) {
        guard !isSaved || value != profile.inferenceReach else { return }
        persist {
            $0.inferenceReach = value
        }
    }

    @discardableResult
    func acceptHostedProviders(_ providers: [String]) -> Bool {
        do {
            try HostedProviderDisclosure.save(providers, path: configPath)
        } catch {
            persistenceError = SettingsL10n.Privacy.saveError
            return false
        }
        persist {
            $0.inferenceReach = .anyHosted
        }
        return persistenceError == nil && isSaved
    }

    func setAllowTrainingDiscounts(_ value: Bool) {
        // Discounts are a separate choice; they cannot create a destination.
        guard isSaved, value != profile.allowTrainingDiscounts else { return }
        persist { $0.allowTrainingDiscounts = value }
    }

    func reloadFromDisk() {
        do {
            let saved = try PrivacyProfile.loadSaved(path: configPath)
            let current = saved ?? PrivacyProfile()
            if current != profile { profile = current }
            if isSaved != (saved != nil) { isSaved = saved != nil }
            persistenceError = nil
        } catch {
            profile = PrivacyProfile()
            isSaved = false
            persistenceError = SettingsL10n.Privacy.readError
        }
    }

    /// Record and show providers added since the person enabled hosted use.
    func noteConfiguredProviders(projectRoot: String?) -> String? {
        guard profile.inferenceReach == .anyHosted else { return nil }
        let disclosed: [String]?
        do {
            disclosed = try HostedProviderDisclosure.load(path: configPath)
        } catch {
            persistenceError = SettingsL10n.Privacy.readError
            return nil
        }
        let configured = HarnLLMEnvironment.configuredHostedProviderIDs(projectRoot: projectRoot)
        let added = HostCoreDefaults.undisclosedHostedProviders(disclosed, configured: configured)
        guard !added.isEmpty else { return nil }
        let names = added.map { ProviderRegistry.shared.provider(named: $0)?.displayName ?? $0 }
        let notice = HostedProviderL10n.addedNotice(names)
        do {
            try HostedProviderDisclosure.save(configured, path: configPath)
        } catch {
            persistenceError = SettingsL10n.Privacy.saveError
        }
        return notice
    }

    private func persist(_ change: (inout PrivacyProfile) -> Void) {
        do {
            profile = try PrivacyProfile.update(path: configPath, change)
            isSaved = true
            persistenceError = nil
        } catch {
            reloadFromDisk()
            persistenceError = SettingsL10n.Privacy.saveError
        }
    }
}
