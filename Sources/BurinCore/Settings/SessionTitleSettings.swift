//
//  SessionTitleSettings.swift
//  BurinCore
//
//  Cross-platform reader/writer for the top-level `sessionTitles` block in
//  `~/.burin/config.json`. This is the Swift twin of the TUI's Rust
//  `session_title_config`: both read and write the SAME machine-global file and
//  shape, so a choice made in one surface is honored by the other.
//
//  Both surfaces re-encode `config.json` as a whole, so a field one side knows
//  about and the other does not is dropped on the other side's next write. A
//  committed fixture (`test-fixtures/session-title-config.canonical.json`) is
//  decoded by both test suites to keep the two schemas locked together.
//
//  Pure Foundation. This type owns the persisted preference only; generating a
//  name lives in `SessionTitleService` in the host layer.
//

import Foundation

/// Who names a session.
///
/// The raw values are the wire contract shared with the Rust twin and with any
/// config file a person hand-edits. The user-facing labels live in the settings
/// catalog, not here.
public enum SessionTitleMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// Name the session from what the work turned out to be, once it settles,
    /// keeping the name different from its siblings.
    case smart
    /// Name the session with an on-device model, so the name never leaves the
    /// machine. Only Apple platforms ship one; elsewhere the session keeps the
    /// deterministic name taken from the opening message.
    case instant
    /// Never generate a name.
    case off
}

public struct SessionTitleSettings: Codable, Equatable, Sendable {
    public var mode: SessionTitleMode
    /// Model alias for the naming call. `auto` lets Harn resolve the cheapest
    /// reachable route; a concrete alias pins it.
    public var model: String

    public init(mode: SessionTitleMode = .smart, model: String = "auto") {
        self.mode = mode
        self.model = model
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = SessionTitleSettings()
        // An unrecognized mode (written by a newer build) degrades to the
        // default rather than failing the whole block to defaults.
        mode = (try? container.decodeIfPresent(SessionTitleMode.self, forKey: .mode))
            .flatMap { $0 } ?? fallback.mode
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? fallback.model
    }

    /// Whether a name should be requested from the shared `oneshot/title-gen`
    /// pipeline, which leaves the device.
    public var usesSharedPipeline: Bool { mode == .smart }

    /// Whether a name should be requested from an on-device model.
    public var usesOnDeviceModel: Bool { mode == .instant }

    // MARK: - Persistence

    private static let rootKey = "sessionTitles"

    /// Absolute path to the shared machine-global config file. Sibling keys
    /// (`tui`, `notifications`) live in the same document and must not be
    /// clobbered.
    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    /// Load the persisted settings, or defaults when the file or block is
    /// absent or unreadable. Never throws.
    public static func load(path: String = configPath()) -> SessionTitleSettings {
        (try? BurinConfigFile.read(path: path, keyPath: [rootKey], defaultValue: Self())) ?? Self()
    }

    /// Load, mutate, and persist, merging only the `sessionTitles` block back
    /// into the existing root object so sibling keys survive.
    @discardableResult
    public static func update(
        path: String = configPath(),
        _ mutate: (inout SessionTitleSettings) -> Void
    ) throws -> SessionTitleSettings {
        try BurinConfigFile.update(
            path: path,
            keyPath: [rootKey],
            defaultValue: SessionTitleSettings(),
            mutate
        )
    }
}
