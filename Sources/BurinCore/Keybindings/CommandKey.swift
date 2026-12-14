//
//  CommandKey.swift
//  BurinCore
//
//  VS Code-format keystroke parser/serializer. Accepts strings like
//  "cmd+shift+f", "ctrl+alt+f12", "f2" and produces a canonical
//  representation that round-trips through `formatted()`.
//
//  Cross-platform: `cmd` and `meta` are aliases. Tokens are case-insensitive
//  and order-independent for modifiers. The base key is normalised to
//  lowercase, with VS Code's named keys (`f1`-`f24`, `escape`, `enter`,
//  `space`, `tab`, `backspace`, `delete`, `up`/`down`/`left`/`right`,
//  `home`/`end`, `pageup`/`pagedown`, `insert`) preserved as-is.
//

import Foundation

public struct CommandKey: Equatable, Hashable, Sendable, Codable {
    public enum Modifier: String, Sendable, CaseIterable, Codable {
        case ctrl
        case shift
        case alt
        case cmd
    }

    public let modifiers: Set<Modifier>
    public let key: String

    public init?(modifiers: Set<Modifier> = [], key: String) {
        let normalized = Self.normalizeKey(key.lowercased())
        guard Self.namedKeys.contains(normalized) || (normalized.count == 1 && normalized.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        }) else { return nil }
        self.modifiers = modifiers
        self.key = normalized
    }

    private enum CodingKeys: String, CodingKey { case modifiers, key }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let modifiers = try values.decode(Set<Modifier>.self, forKey: .modifiers)
        let key = try values.decode(String.self, forKey: .key)
        guard let decoded = Self(modifiers: modifiers, key: key) else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: values, debugDescription: "Unsupported keystroke")
        }
        self = decoded
    }

    /// Parse a VS Code-style key string. Returns nil for empty or malformed input.
    public static func parse(_ raw: String) -> CommandKey? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let tokens = trimmed.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard let baseToken = tokens.last else { return nil }

        var mods: Set<Modifier> = []
        for token in tokens.dropLast() {
            switch token {
            case "ctrl", "control": mods.insert(.ctrl)
            case "shift": mods.insert(.shift)
            case "alt", "option", "opt": mods.insert(.alt)
            case "cmd", "command", "meta", "super", "win": mods.insert(.cmd)
            default: return nil
            }
        }
        return CommandKey(modifiers: mods, key: baseToken)
    }

    /// Canonical "ctrl+shift+f" form. Modifier order: ctrl, shift, alt, cmd
    /// (matches VS Code's emitted output for cross-paste fidelity).
    public func formatted() -> String {
        var parts: [String] = []
        for mod in Self.canonicalModifierOrder where modifiers.contains(mod) {
            parts.append(mod.rawValue)
        }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    private static let canonicalModifierOrder: [Modifier] = [.ctrl, .shift, .alt, .cmd]
    private static let namedKeys: Set<String> = Set([
        "escape", "enter", "space", "tab", "backspace", "delete", "up", "down", "left", "right",
        "home", "end", "pageup", "pagedown", "insert", "plus"
    ] + (1...24).map { "f\($0)" })

    private static func normalizeKey(_ raw: String) -> String {
        switch raw {
        case " ": return "space"
        case "+": return "plus"
        case "return": return "enter"
        case "esc": return "escape"
        case "del": return "delete"
        case "ins": return "insert"
        case "page_up", "pgup": return "pageup"
        case "page_down", "pgdn": return "pagedown"
        default: return raw
        }
    }
}
