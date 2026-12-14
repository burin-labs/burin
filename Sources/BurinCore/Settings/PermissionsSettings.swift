//
//  PermissionsSettings.swift
//  BurinCore
//
//  Cross-platform reader/writer for the top-level `permissions` block in
//  `~/.burin/config.json`. The Swift twin of the TUI's Rust
//  `permissions_config` module: both read and write the SAME machine-global
//  file and shape, so a level chosen on one surface is honored by the other.
//
//  Sibling keys (`agent`, `tui`, `notifications`) live in the same document.
//  Writes go through `BurinConfigFile.update`, which merges at the key level —
//  serializing one surface's view of the root and writing the whole file blanks
//  whatever the other surface owns.
//
//  Pure Foundation — no AppKit.
//

import Foundation

/// How far a wildcard `allow` rule is honored.
///
/// **The case order is load-bearing.** `Comparable` is derived from the
/// declaration order, most restrictive first, so a future enterprise or
/// workspace-admin ceiling is `min(user, admin)` and nothing else. A boolean
/// could say "the admin forced it off" but not "the admin set a ceiling and the
/// user may choose anything at or below it".
public enum WildcardRuleLevel: String, Codable, Equatable, Sendable, CaseIterable, Comparable {
    /// Wildcard `allow` rules are dropped in every workspace.
    case never
    /// Wildcard `allow` rules survive only in a trusted workspace.
    case trustedOnly
    /// Wildcard `allow` rules survive wherever they are written.
    case always

    private var rank: Int {
        switch self {
        case .never: return 0
        case .trustedOnly: return 1
        case .always: return 2
        }
    }

    public static func < (lhs: WildcardRuleLevel, rhs: WildcardRuleLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    /// Whether a workspace at this trust level may honor a wildcard `allow`.
    public func honorsWildcards(workspaceIsTrusted: Bool) -> Bool {
        switch self {
        case .never: return false
        case .trustedOnly: return workspaceIsTrusted
        case .always: return true
        }
    }
}

public struct PermissionsSettings: Codable, Equatable, Sendable {
    public var wildcardRules: WildcardRuleLevel
    /// A malformed value disables inheritance until corrected.
    public var inheritWorktreeTrust: Bool

    /// The raw `permissions.wildcardRules` value when it named no level, or
    /// `nil` when the key was absent or valid.
    ///
    /// Two different absences (bc#8378). Falling back to `trustedOnly` is right
    /// either way, but "you did not set this" and "what you set is not a level,
    /// so it was ignored" call for different edits, and only one of them is a
    /// mistake the person wants to hear about. The TUI already tells them:
    /// `crates/burin-tui/app/src/main.rs` names the rejected value in a startup
    /// notice. This surface swallowed it, so the same typo was silent in the
    /// IDE and loud in the terminal.
    ///
    /// Not persisted: `encode(to:)` writes only the level, so round-tripping a
    /// document with a bad value replaces it with the level actually in force
    /// rather than writing the rejected text back.
    public var unrecognizedWildcardRules: String?

    /// Declared rather than synthesized: `unrecognizedWildcardRules` is a
    /// stored property that is deliberately NOT a key in the document.
    private enum CodingKeys: String, CodingKey {
        case wildcardRules
        case inheritWorktreeTrust
    }

    public init(wildcardRules: WildcardRuleLevel = .trustedOnly, inheritWorktreeTrust: Bool = true) {
        self.wildcardRules = wildcardRules
        self.inheritWorktreeTrust = inheritWorktreeTrust
        self.unrecognizedWildcardRules = nil
    }

    /// An unrecognized level decodes as the default rather than failing the
    /// block. Fail safe and fail narrow: a typo in a security setting must not
    /// silently widen it, and must not discard the rest of the block either.
    /// What it must not also do is vanish. See `unrecognizedWildcardRules`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = PermissionsSettings()
        if container.contains(.inheritWorktreeTrust) {
            inheritWorktreeTrust = (try? container.decode(Bool.self, forKey: .inheritWorktreeTrust)) ?? false
        } else {
            inheritWorktreeTrust = fallback.inheritWorktreeTrust
        }
        // `try? container.decodeIfPresent(...)` cannot be used here, and that
        // is the whole bug: Swift flattens its `WildcardRuleLevel??` to one
        // optional, so an absent key and a throwing decode both arrive as
        // `nil`. Asking whether the key is there is what keeps the two absences
        // apart at all.
        guard container.contains(.wildcardRules) else {
            wildcardRules = fallback.wildcardRules
            unrecognizedWildcardRules = nil
            return
        }
        do {
            wildcardRules = try container.decode(WildcardRuleLevel.self, forKey: .wildcardRules)
            unrecognizedWildcardRules = nil
        } catch {
            wildcardRules = fallback.wildcardRules
            // The key is present and is not a level. Keep what it said so the
            // read that acts on it can name it. A value that is not even a
            // string (a number, `null`, an object) leaves this nil rather than
            // reporting text nobody wrote.
            unrecognizedWildcardRules = try? container.decode(String.self, forKey: .wildcardRules)
        }
    }

    /// The level and inheritance choice are persisted. The rejected wildcard
    /// value is a reading of the document, not part of it.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(wildcardRules, forKey: .wildcardRules)
        try container.encode(inheritWorktreeTrust, forKey: .inheritWorktreeTrust)
    }

    /// The startup notice this block earns, or `nil` when it is clean.
    ///
    /// Worded the same way as the TUI's, because it is the same sentence about
    /// the same file and a person may read both.
    public var configNotice: String? {
        guard let bad = unrecognizedWildcardRules else { return nil }
        return "permissions.wildcardRules is \"\(bad)\", which is not one of "
            + "never, trustedOnly, or always. Running with \(wildcardRules.rawValue)."
    }

    // MARK: - Persistence

    private static let rootKey = "permissions"

    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    /// Load the persisted settings, or defaults when the file or block is
    /// absent or unreadable. Never throws.
    public static func load(path: String = configPath()) -> PermissionsSettings {
        (try? BurinConfigFile.read(path: path, keyPath: [rootKey], defaultValue: Self())) ?? Self()
    }

    private static let logger = BurinLogger(subsystem: "com.burin.code", category: "permissions")

    /// The effective wildcard level for this machine.
    ///
    /// Call this rather than reading the key, so the day an admin source exists
    /// it is one function body that changes rather than every call site.
    ///
    /// A value that named no level is reported here, at the read that acts on
    /// it, rather than at the decode: `load` is called for reasons other than
    /// deciding policy, and a warning that fires on all of them teaches the
    /// reader to ignore it.
    public static func wildcardRulePolicy(path: String = configPath()) -> WildcardRuleLevel {
        let settings = load(path: path)
        if let notice = settings.configNotice {
            logger.warning(notice)
        }
        return settings.wildcardRules
    }

    /// Load, mutate, and persist — merging only the `permissions` block back
    /// into the existing root object so sibling keys survive.
    @discardableResult
    public static func update(
        path: String = configPath(),
        _ mutate: (inout PermissionsSettings) -> Void
    ) throws -> PermissionsSettings {
        try BurinConfigFile.update(
            path: path,
            keyPath: [rootKey],
            defaultValue: PermissionsSettings(),
            mutate
        )
    }
}
