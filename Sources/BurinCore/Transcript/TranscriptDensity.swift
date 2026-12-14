//
//  TranscriptDensity.swift
//  BurinCore
//
//  The IDE half of the transcript density contract
//  (docs/design/transcript-density.md). Three levels over one transcript,
//  the same three the TUI ships, off the same `tui.transcriptDensity` leaf in
//  `~/.burin/config.json`, so a person who sets density in one surface finds
//  it set in the other.
//
//  Nothing here is re-derived. The notice-code classes and the exploration
//  tool table arrive from `spec/transcript-density.json` through
//  `TranscriptDensity.generated.swift`; the grouping rule is a port of
//  `burin_tui_state::transcript_projection` and says so at each step.
//

import Foundation

/// How much of the transcript is on screen before the reader expands it.
///
/// The raw values are the wire contract shared with the Rust twin and with any
/// config file a person hand-edits. Ordered so "at least standard" is a
/// comparison, not a table.
public enum TranscriptDensity: String, CaseIterable, Comparable, Codable, Sendable {
    /// Bursts fold by tool name; informational notices are hidden.
    case minimal
    /// The shipped rendering: exploration folds into one row, real work keeps
    /// its own row, informational notices show.
    case standard
    /// An audit view. Every call is its own row and nothing is discarded.
    case full

    public static let `default`: TranscriptDensity = .standard

    private var rank: Int {
        switch self {
        case .minimal: return 0
        case .standard: return 1
        case .full: return 2
        }
    }

    public static func < (lhs: TranscriptDensity, rhs: TranscriptDensity) -> Bool {
        lhs.rank < rhs.rank
    }

    /// The level after this one, wrapping, so one shortcut cycles all three.
    public var next: TranscriptDensity {
        switch self {
        case .minimal: return .standard
        case .standard: return .full
        case .full: return .minimal
        }
    }

    /// True when every tool call renders its verbose block regardless of size.
    public var forcesToolDetail: Bool { self == .full }
}

// MARK: - Notices

/// Presentation severity of a notice. Mirrors the TUI's `NoticeLevel`.
public enum TranscriptNoticeLevel: String, Sendable, Equatable {
    case info, warn, error

    /// The level of a Harn pipeline log line that earns a transcript row, or
    /// `nil` for the debug/info chatter that stays in stderr. Mirrors the TUI's
    /// `pipeline_log_needs_attention`, spelling variants included.
    public static func needingAttention(_ rawLevel: String) -> TranscriptNoticeLevel? {
        switch rawLevel.trimmingCharacters(in: .whitespaces).lowercased() {
        case "warn", "warning": return .warn
        case "error": return .error
        default: return nil
        }
    }
}

/// One thing Burin or Harn said about the run, as opposed to the model
/// answering. Carries the emitting diagnostic's structured `code` so it can be
/// classified by type rather than by matching prose Harn is free to reword.
public struct TranscriptNotice: Sendable, Equatable {
    public var text: String
    public var level: TranscriptNoticeLevel
    /// The diagnostic code, when the emitter had one (Harn pipeline logs carry
    /// `fields.code`, e.g. `HARN-CAP-008`).
    public var code: String?
    /// The row belongs beside the reply, not folded into the run's activity:
    /// it tells the reader something about the outcome they would otherwise
    /// miss once the run collapses.
    public var staysInConversation: Bool
    /// The remedy is in the provider key settings, so the row offers a way there.
    public var opensKeySettings: Bool

    public init(
        text: String,
        level: TranscriptNoticeLevel,
        code: String? = nil,
        staysInConversation: Bool = false,
        opensKeySettings: Bool = false
    ) {
        self.text = text
        self.level = level
        self.code = code
        self.staysInConversation = staysInConversation
        self.opensKeySettings = opensKeySettings
    }
}

public extension TranscriptNoticeClass {
    /// Classify one notice.
    ///
    /// Order matters. A hard failure is actionable whatever its code says, so a
    /// registry row can never hide a real error by accident. A promotion is
    /// honoured only for a code carrying the Burin prefix, so a promotion that
    /// is not Burin's to make is inert rather than merely discouraged. A code
    /// nobody has classified renders: absence must never read as "safe to
    /// hide".
    static func classify(_ notice: TranscriptNotice) -> TranscriptNoticeClass {
        if notice.level == .error {
            return .actionable
        }
        guard let code = notice.code else {
            return .informational
        }
        if code.hasPrefix(TranscriptNoticeClassRegistry.promotablePrefix),
           let promoted = TranscriptNoticeClassRegistry.promoted.first(where: { $0.code == code }) {
            return promoted.noticeClass
        }
        return TranscriptNoticeClassRegistry.demoted.first(where: { $0.code == code })?.noticeClass
            ?? .informational
    }

    /// True when a notice of this class earns a transcript row at `density`.
    func isVisible(at density: TranscriptDensity) -> Bool {
        switch self {
        case .actionable: return true
        case .informational: return density > .minimal
        case .diagnostic: return density >= .full
        }
    }
}

public extension TranscriptNotice {
    /// True when this notice earns a transcript row at `density`.
    func isVisible(at density: TranscriptDensity) -> Bool {
        TranscriptNoticeClass.classify(self).isVisible(at: density)
    }
}

public extension TranscriptExplorationTools {
    /// True when consecutive rows of this tool collapse into one exploration
    /// line at standard density. A name matches when it equals one of the
    /// registered names case-insensitively, or when any run of ASCII letters
    /// and digits in it equals a registered segment.
    static func isExplorationTool(_ name: String) -> Bool {
        let lower = name.lowercased()
        if names.contains(lower) {
            return true
        }
        return lower
            .split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
            .contains { segments.contains(String($0)) }
    }
}

// MARK: - Persistence

/// Reader/writer for the `tui.transcriptDensity` leaf. The Swift twin of the
/// TUI's `tui_preference`: both surfaces read and write the same
/// machine-global file through the same locked, delta-shaped subtree update, so
/// neither can drop the other's keys.
///
/// Density is a display preference. It sits as a bare `tui.*` leaf beside
/// `tui.accessibilityMode`, never inside `tui.session`, which is injected into
/// pipelines as typed input.
public enum TranscriptDensitySettings {
    static let keyPath = ["tui", "transcriptDensity"]

    /// Absolute path to the shared machine-global config file.
    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    /// Read the persisted density, defaulting to `.standard`.
    ///
    /// Every failure resolves to the default rather than to an error: a
    /// missing file, an unreadable one, malformed JSON, or an unrecognised
    /// spelling. A person whose config has a typo gets the shipped rendering.
    public static func load(path: String = configPath()) -> TranscriptDensity {
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let tui = root[keyPath[0]] as? [String: Any],
              let raw = tui[keyPath[1]] as? String else {
            return .default
        }
        return TranscriptDensity(rawValue: raw) ?? .default
    }

    /// Persist `density` without disturbing unrelated config keys.
    public static func persist(_ density: TranscriptDensity, path: String = configPath()) throws {
        _ = try BurinConfigFile.update(
            path: path,
            keyPath: keyPath,
            defaultValue: TranscriptDensity.default.rawValue
        ) { (value: inout String) in
            value = density.rawValue
        }
    }
}

public extension TranscriptRoutineTools {
    /// True when a call is routine work (a command, a state check, a plan)
    /// that folds into the activity row beside exploration at standard
    /// density. Exact names only, case-insensitive.
    static func isRoutineTool(_ name: String) -> Bool {
        names.contains(name.lowercased())
    }
}
