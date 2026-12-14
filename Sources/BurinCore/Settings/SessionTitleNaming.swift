//
//  SessionTitleNaming.swift
//  BurinCore
//
//  One answer to "has this session been named yet?", and one spelling of the
//  name it carries until something names it.
//
//  Five spellings used to mean unnamed (`New chat`, `New conversation`, `Chat`,
//  `untitled`, `Untitled`), scattered across Swift, Rust, and the Harn
//  pipelines, so the answer depended on which code path happened to ask. The
//  Rust twin is `burin_tui_util::session_title`.
//

import Foundation

/// The vocabulary of "has this session been named yet?", shared by every surface.
///
/// Five spellings used to mean unnamed (`New chat`, `New conversation`, `Chat`,
/// `untitled`, `Untitled`), so the answer depended on which one a given code
/// path happened to compare against. The TUI's twin is
/// `burin_tui_util::session_title`; both write `placeholder` and both still
/// recognize the retired spellings when reading older sessions.
public enum SessionTitleNaming {
    /// The one name a session carries before anything has named it.
    public static let placeholder = "New conversation"

    /// Spellings that used to mean "not named yet", kept only for reading old
    /// sessions. Never write one of these.
    private static let retiredPlaceholders: Set<String> = [
        "new chat", "new conversation", "chat", "untitled"
    ]

    /// Whether `title` is a placeholder rather than a name that means something.
    public static func isPlaceholder(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return retiredPlaceholders.contains(trimmed.lowercased())
    }

    /// Normalize a generated name for storage, or `nil` when nothing usable is
    /// left. Collapses whitespace, strips wrapping quotes and a trailing period,
    /// and caps the length.
    public static func normalize(_ raw: String) -> String? {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (title.hasPrefix("\"") && title.hasSuffix("\"") && title.count > 1)
            || (title.hasPrefix("'") && title.hasSuffix("'") && title.count > 1) {
            title = String(title.dropFirst().dropLast())
        }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.hasSuffix(".") {
            title.removeLast()
        }
        title = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if title.count > maxTitleCharacters {
            title = String(title.prefix(maxTitleCharacters)).trimmingCharacters(in: .whitespaces)
        }
        if title.isEmpty || isPlaceholder(title) { return nil }
        return title
    }

    /// Longest name stored. Matches the TUI's cap so a name generated on one
    /// surface is not truncated differently on the other.
    private static let maxTitleCharacters = 80
}
