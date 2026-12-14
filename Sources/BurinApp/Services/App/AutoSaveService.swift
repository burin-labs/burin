//
//  AutoSaveService.swift
//  burin
//
//  Periodically caches unsaved document content to the recovery directory
//  (~/.burin/unsaved/) so work is preserved if the app crashes or the system
//  shuts down unexpectedly. Recovery files are written to a side directory —
//  never to the original file — so user intent is respected.
//

import Foundation
import BurinCore

@MainActor
final class AutoSaveService: ObservableObject {
    static let shared = AutoSaveService()

    // MARK: - Interval presets

    enum Interval: Double, CaseIterable, Identifiable {
        case fiveSeconds = 5
        case tenSeconds = 10
        case fifteenSeconds = 15
        case thirtySeconds = 30
        case sixtySeconds = 60
        case twoMinutes = 120
        case fiveMinutes = 300

        var id: Double { rawValue }

        var label: String {
            switch self {
            case .fiveSeconds: return String(localized: "5 seconds")
            case .tenSeconds: return String(localized: "10 seconds")
            case .fifteenSeconds: return String(localized: "15 seconds")
            case .thirtySeconds: return String(localized: "30 seconds")
            case .sixtySeconds: return String(localized: "1 minute")
            case .twoMinutes: return String(localized: "2 minutes")
            case .fiveMinutes: return String(localized: "5 minutes")
            }
        }
    }

    // MARK: - Save mode

    enum SaveMode: String, CaseIterable, Identifiable {
        case interval
        case focusLoss
        case both

        var id: String { rawValue }

        var label: String {
            switch self {
            case .interval: return String(localized: "On a timer")
            case .focusLoss: return String(localized: "When leaving Burin")
            case .both: return String(localized: "Both")
            }
        }
    }

    // MARK: - UserDefaults keys

    private enum Keys {
        static let isEnabled = SettingsRegistry.recoveryCopies.key
        static let interval = "burin_autoSaveInterval"
        static let saveMode = "burin_autoSaveMode"
    }

    // MARK: - Published properties

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.isEnabled)
            if isEnabled && isRunning {
                startTimer()
            } else if !isEnabled {
                stopTimer()
            }
        }
    }

    @Published var interval: Interval {
        didSet {
            UserDefaults.standard.set(interval.rawValue, forKey: Keys.interval)
            guard isRunning else { return }
            restartTimerIfNeeded()
        }
    }

    @Published var saveMode: SaveMode {
        didSet {
            UserDefaults.standard.set(saveMode.rawValue, forKey: Keys.saveMode)
            guard isRunning else { return }
            restartTimerIfNeeded()
        }
    }

    private var timer: Timer?
    private var isRunning = false

    // MARK: - Init (load from UserDefaults)

    private init() {
        let defaults = UserDefaults.standard

        self.isEnabled = SettingsRegistry.bool(for: SettingsRegistry.recoveryCopies)

        // interval: default .thirtySeconds
        let storedInterval = defaults.double(forKey: Keys.interval)
        self.interval = Interval(rawValue: storedInterval) ?? .thirtySeconds

        // saveMode: default .both
        let storedMode = defaults.string(forKey: Keys.saveMode) ?? ""
        self.saveMode = SaveMode(rawValue: storedMode) ?? .both
    }

    // MARK: - Lifecycle

    /// Start the auto-save timer. Call when a project is opened.
    func start() {
        isRunning = true
        guard isEnabled else { return }
        startTimerIfIntervalBased()
    }

    /// Stop the auto-save timer. Call on app quit or project close.
    func stop() {
        isRunning = false
        stopTimer()
    }

    /// Trigger an auto-save on application focus loss.
    func saveOnFocusLoss() {
        guard isEnabled, saveMode != .interval else { return }
        performAutoSave()
    }

    // MARK: - Timer management

    private func startTimerIfIntervalBased() {
        guard saveMode != .focusLoss else { return }
        startTimer()
    }

    private func restartTimerIfNeeded() {
        stopTimer()
        startTimerIfIntervalBased()
    }

    private func startTimer() {
        stopTimer()
        guard saveMode != .focusLoss else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval.rawValue, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in self.performAutoSave() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func performAutoSave() {
        guard UnsavedChangesManager.shared.hasUnsavedChanges else { return }
        Task.detached(priority: .background) {
            await UnsavedChangesManager.shared.cacheUnsavedContent()
        }
    }
}
