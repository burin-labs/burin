//
//  AutoSaveService.swift
//  burin
//
//  Decides when CrashCopies copies unsaved text: shortly after a change, when
//  Burin stops being the active app, or both. It never writes to the file itself.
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
            case .interval: return String(localized: "While typing")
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
            copyNow()
        }
    }

    /// The longest a change waits while the person keeps typing.
    @Published var interval: Interval {
        didSet {
            UserDefaults.standard.set(interval.rawValue, forKey: Keys.interval)
        }
    }

    @Published var saveMode: SaveMode {
        didSet {
            UserDefaults.standard.set(saveMode.rawValue, forKey: Keys.saveMode)
            stopWaiting()
            documentsChanged()
        }
    }

    /// Runs only from a change until its copy is made.
    private var timer: Timer?
    private var firstChange = Date.distantPast
    private var waits: (pause: TimeInterval, longest: TimeInterval?)?

    // MARK: - Init (load from UserDefaults)

    private init() {
        let defaults = UserDefaults.standard

        self.isEnabled = SettingsRegistry.bool(for: SettingsRegistry.recoveryCopies)

        // interval: default .tenSeconds
        let storedInterval = defaults.double(forKey: Keys.interval)
        self.interval = Interval(rawValue: storedInterval) ?? .tenSeconds

        // saveMode: default .both
        let storedMode = defaults.string(forKey: Keys.saveMode) ?? ""
        self.saveMode = SaveMode(rawValue: storedMode) ?? .both
    }

    // MARK: - Lifecycle

    /// Copies from now on `pause` after the last change, and no later than
    /// `longest` after the first one. Without `longest`, the setting says.
    func start(pause: TimeInterval = 2, longest: TimeInterval? = nil) {
        waits = (pause, longest)
    }

    func stop() {
        waits = nil
        stopWaiting()
    }

    /// An open document's text has changed, or it was opened, saved or closed.
    func documentsChanged() {
        guard let waits, isEnabled, saveMode != .focusLoss else { return }
        if timer == nil { firstChange = Date() }
        let due = min(Date().addingTimeInterval(waits.pause), firstChange.addingTimeInterval(waits.longest ?? interval.rawValue))
        if let timer {
            timer.fireDate = due
            return
        }
        let timer = Timer(fire: due, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.copyNow() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Trigger an auto-save on application focus loss.
    func saveOnFocusLoss() {
        guard isEnabled, saveMode != .interval else { return }
        copyNow()
    }

    private func stopWaiting() {
        timer?.invalidate()
        timer = nil
    }

    private func copyNow() {
        stopWaiting()
        UnsavedChangesManager.shared.updateCrashCopies()
    }
}
