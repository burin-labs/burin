//
//  AmbientAdvisorController.swift
//  BurinApp
//
//  App-side lifecycle for the opt-in ambient advisor.
//

import Foundation
import BurinCore

enum AmbientAdvisorSettings {
    static let enabledDefaultsKey = "burin_ambientAdvisorEnabled"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledDefaultsKey)
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledDefaultsKey)
        NotificationCenter.default.post(name: .ambientAdvisorSettingsDidChange, object: nil)
    }
}

@MainActor
final class AmbientAdvisorTelemetry: ObservableObject {
    static let shared = AmbientAdvisorTelemetry()

    @Published private(set) var snapshot: AmbientAdvisorMetricsSnapshot

    private let defaults: UserDefaults
    private let storageKey: String

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "burin_ambientAdvisorMetrics"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.snapshot = Self.load(defaults: defaults, key: storageKey)
    }

    func recordShown() {
        mutate { $0.shownCount += 1 }
    }

    func recordAccepted() {
        mutate { $0.acceptedCount += 1 }
    }

    func recordDismissed() {
        mutate { $0.dismissedCount += 1 }
    }

    func recordManualDisable() {
        mutate { $0.manualDisableCount += 1 }
    }

    func reset() {
        snapshot = AmbientAdvisorMetricsSnapshot()
        persist()
    }

    private func mutate(_ update: (inout AmbientAdvisorMetricsSnapshot) -> Void) {
        var next = snapshot
        update(&next)
        snapshot = next
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private static func load(defaults: UserDefaults, key: String) -> AmbientAdvisorMetricsSnapshot {
        guard let data = defaults.data(forKey: key),
              let snapshot = try? JSONDecoder().decode(AmbientAdvisorMetricsSnapshot.self, from: data)
        else {
            return AmbientAdvisorMetricsSnapshot()
        }
        return snapshot
    }
}

@MainActor
final class AmbientAdvisorController: ObservableObject {
    @Published private(set) var currentTip: AmbientAdvisorTip?

    private let defaults: UserDefaults
    private let config: AmbientAdvisorConfig
    private let telemetry: AmbientAdvisorTelemetry
    private let lastPresentedDefaultsKey = "burin_ambientAdvisorLastPresentedAt"
    private var lastUserActivityAt: Date?
    private var dismissedTipIDs = Set<String>()

    init(
        defaults: UserDefaults = .standard,
        config: AmbientAdvisorConfig = .default,
        telemetry: AmbientAdvisorTelemetry = .shared
    ) {
        self.defaults = defaults
        self.config = config
        self.telemetry = telemetry
    }

    var isEnabled: Bool {
        AmbientAdvisorSettings.isEnabled(defaults: defaults)
    }

    func noteUserActivity(now: Date = Date()) {
        lastUserActivityAt = now
        currentTip = nil
    }

    func evaluate(
        signals: [AmbientAdvisorSignal],
        agentIsProcessing: Bool,
        now: Date = Date()
    ) {
        let result = AmbientAdvisorEvaluator.evaluate(
            AmbientAdvisorEvaluationInput(
                enabled: isEnabled,
                now: now,
                agentIsProcessing: agentIsProcessing,
                lastUserActivityAt: lastUserActivityAt,
                lastPresentedAt: lastPresentedAt,
                dismissedTipIDs: dismissedTipIDs,
                signals: signals
            ),
            config: config
        )

        if let tip = result.tip {
            present(tip, now: now)
            return
        }

        switch result.suppressionReason {
        case .cooldown:
            break
        case .disabled, .agentBusy, .activeUserInput, .noGroundedSignal,
             .belowConfidenceThreshold, .dismissed, nil:
            currentTip = nil
        }
    }

    func dismissCurrentTip(now: Date = Date()) {
        guard let tip = currentTip else { return }
        dismissedTipIDs.insert(tip.id)
        currentTip = nil
        defaults.set(now, forKey: lastPresentedDefaultsKey)
        telemetry.recordDismissed()
    }

    func acceptCurrentTip(perform action: (AmbientAdvisorTipAction) -> Void, now: Date = Date()) {
        guard let tip = currentTip else { return }
        currentTip = nil
        defaults.set(now, forKey: lastPresentedDefaultsKey)
        telemetry.recordAccepted()
        action(tip.action)
    }

    func clearDismissedTips() {
        dismissedTipIDs.removeAll()
    }

    private var lastPresentedAt: Date? {
        defaults.object(forKey: lastPresentedDefaultsKey) as? Date
    }

    private func present(_ tip: AmbientAdvisorTip, now: Date) {
        guard currentTip?.id != tip.id else { return }
        currentTip = tip
        defaults.set(now, forKey: lastPresentedDefaultsKey)
        telemetry.recordShown()
    }
}
