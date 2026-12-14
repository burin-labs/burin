//
//  NotificationSettings.swift
//  BurinCore
//
//  Cross-platform reader/writer for the top-level `notifications` block in
//  `~/.burin/config.json`. This is the Swift twin of the TUI's Rust config
//  (PR1): both read and write the SAME machine-global file and shape, so a
//  toggle flipped in one surface is honored by the other.
//
//  Pure Foundation — no AppKit / UserNotifications. Delivery lives in the
//  host layer (BurinApp); this type only owns the persisted preference and
//  the gating predicate.
//

import Foundation

/// A turn-lifecycle event that may raise a notification.
public enum NotificationEvent: String, Sendable, Equatable, CaseIterable {
    case turnComplete
    case needsInput
    case failed
}

public struct NotificationSettings: Codable, Equatable, Sendable {
    public struct Events: Codable, Equatable, Sendable {
        public var turnComplete: Bool
        public var needsInput: Bool
        public var failed: Bool

        public init(turnComplete: Bool = true, needsInput: Bool = true, failed: Bool = true) {
            self.turnComplete = turnComplete
            self.needsInput = needsInput
            self.failed = failed
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let fallback = Events()
            turnComplete = try container.decodeIfPresent(Bool.self, forKey: .turnComplete) ?? fallback.turnComplete
            needsInput = try container.decodeIfPresent(Bool.self, forKey: .needsInput) ?? fallback.needsInput
            failed = try container.decodeIfPresent(Bool.self, forKey: .failed) ?? fallback.failed
        }
    }

    public struct Channels: Codable, Equatable, Sendable {
        public var desktop: Bool
        public var sound: Bool
        public var bell: Bool

        public init(desktop: Bool = true, sound: Bool = true, bell: Bool = false) {
            self.desktop = desktop
            self.sound = sound
            self.bell = bell
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let fallback = Channels()
            desktop = try container.decodeIfPresent(Bool.self, forKey: .desktop) ?? fallback.desktop
            sound = try container.decodeIfPresent(Bool.self, forKey: .sound) ?? fallback.sound
            bell = try container.decodeIfPresent(Bool.self, forKey: .bell) ?? fallback.bell
        }
    }

    /// Optional LLM turn-summary preference. When `enabled`, the IDE replaces a
    /// notification's plain body with a one-line headline resolved via the shared
    /// `oneshot/notification-summary` pipeline (see `NotificationSummaryService`);
    /// `model` picks the summarizer (`auto` = resolve in Harn). Any failure
    /// degrades silently to the plain notification.
    public struct Summary: Codable, Equatable, Sendable {
        public var enabled: Bool
        public var model: String

        public init(enabled: Bool = false, model: String = "auto") {
            self.enabled = enabled
            self.model = model
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let fallback = Summary()
            enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
            model = try container.decodeIfPresent(String.self, forKey: .model) ?? fallback.model
        }
    }

    public var enabled: Bool
    public var events: Events
    public var channels: Channels
    public var onlyWhenUnfocused: Bool
    public var minTurnSeconds: Int
    public var summary: Summary

    public init(
        enabled: Bool = false,
        events: Events = Events(),
        channels: Channels = Channels(),
        onlyWhenUnfocused: Bool = true,
        minTurnSeconds: Int = 0,
        summary: Summary = Summary()
    ) {
        self.enabled = enabled
        self.events = events
        self.channels = channels
        self.onlyWhenUnfocused = onlyWhenUnfocused
        self.minTurnSeconds = minTurnSeconds
        self.summary = summary
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = NotificationSettings()
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        events = try container.decodeIfPresent(Events.self, forKey: .events) ?? fallback.events
        channels = try container.decodeIfPresent(Channels.self, forKey: .channels) ?? fallback.channels
        onlyWhenUnfocused = try container.decodeIfPresent(Bool.self, forKey: .onlyWhenUnfocused)
            ?? fallback.onlyWhenUnfocused
        minTurnSeconds = try container.decodeIfPresent(Int.self, forKey: .minTurnSeconds) ?? fallback.minTurnSeconds
        summary = try container.decodeIfPresent(Summary.self, forKey: .summary) ?? fallback.summary
    }

    // MARK: - Gating

    /// Whether a system notification should fire for `event`.
    ///
    /// Single source of truth for the decision: master `enabled`, the
    /// per-event flag, and focus. `turnComplete`/`failed` are suppressed when
    /// the IDE is the foreground app and `onlyWhenUnfocused` is set;
    /// `needsInput` is never suppressed by focus (the user must act even while
    /// looking at the window).
    public enum Eligibility: String, Sendable, Equatable {
        case allowed, disabled, eventDisabled = "event_disabled", focused
    }

    public func eligibility(event: NotificationEvent, isActive: Bool) -> Eligibility {
        guard enabled else { return .disabled }
        guard isEventEnabled(event) else { return .eventDisabled }
        switch event {
        case .needsInput:
            return .allowed
        case .turnComplete, .failed:
            if isActive && onlyWhenUnfocused { return .focused }
            return .allowed
        }
    }

    public func shouldNotify(event: NotificationEvent, isActive: Bool) -> Bool {
        eligibility(event: event, isActive: isActive) == .allowed
    }

    public func isEventEnabled(_ event: NotificationEvent) -> Bool {
        switch event {
        case .turnComplete: return events.turnComplete
        case .needsInput: return events.needsInput
        case .failed: return events.failed
        }
    }

    /// Whether an elapsed turn duration clears the `minTurnSeconds` floor.
    ///
    /// Mirrors the TUI's `NotificationConfig::passes_min_turn` exactly so both
    /// hosts agree: `needsInput` is exempt (a parked prompt is worth surfacing
    /// immediately), and otherwise the turn must run at least `minTurnSeconds`
    /// (`>=`, so `minTurnSeconds == 0` disables the gate). Seconds are whole
    /// numbers to match the Rust `u64` comparison — callers floor a fractional
    /// duration before calling.
    public func passesMinTurn(event: NotificationEvent, elapsedSeconds: Int) -> Bool {
        if event == .needsInput { return true }
        return elapsedSeconds >= minTurnSeconds
    }

    // MARK: - Persistence

    private static let rootKey = "notifications"

    /// Absolute path to the shared machine-global config file. Sibling keys
    /// (e.g. `tui`) live in the same document and must not be clobbered.
    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    /// The measured configuration read, before projecting fallback preferences.
    public enum Reading: Sendable, Equatable {
        case available(NotificationSettings)
        case missing
        case unreadable(domain: String, code: Int)
        case malformed

        public var settings: NotificationSettings {
            if case .available(let settings) = self { return settings }
            return NotificationSettings()
        }
    }

    public static func read(path: String = configPath()) -> Reading {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch {
            let error = error as NSError
            return .unreadable(domain: error.domain, code: error.code)
        }
        do {
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .malformed
            }
            guard let block = root[rootKey] else { return .available(NotificationSettings()) }
            let blockData = try JSONSerialization.data(withJSONObject: block)
            return .available(try JSONDecoder().decode(NotificationSettings.self, from: blockData))
        } catch {
            return .malformed
        }
    }

    /// Load persisted settings, preserving defaults for absent or unreadable configuration.
    public static func load(path: String = configPath()) -> NotificationSettings {
        read(path: path).settings
    }

    /// Load, mutate, and persist — merging only the `notifications` block back
    /// into the existing root object so sibling keys survive.
    @discardableResult
    public static func update(
        path: String = configPath(),
        _ mutate: (inout NotificationSettings) -> Void
    ) throws -> NotificationSettings {
        try BurinConfigFile.update(
            path: path,
            keyPath: [rootKey],
            defaultValue: NotificationSettings(),
            mutate
        )
    }

}
