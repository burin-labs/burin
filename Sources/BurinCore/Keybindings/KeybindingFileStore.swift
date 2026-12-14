//
//  KeybindingFileStore.swift
//  BurinCore
//
//  Read/write `keybindings.json` in a VS Code-compatible format.
//
//  File semantics — defaults are baked into the application; the file holds
//  user overrides applied on top. Each entry is `{ key, command, when? }`.
//  A `command` prefixed with `-` removes the matching default binding.
//  KeybindingCustomization owns interpretation and edits of the shared file.
//

import Foundation

/// A single entry in `keybindings.json`. Mirrors VS Code's schema so users
/// can paste a VS Code file and have it work without edits.
public struct KeybindingEntry: Codable, Equatable, Sendable {
    public var key: String
    public var command: String
    public var when: String?
    private var extraFields: [String: HarnACPValue] = [:]

    public init(key: String, command: String, when: String? = nil) {
        self.key = key
        self.command = command
        self.when = when
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        var fields = try container.decode([String: HarnACPValue].self)
        guard let key = fields.removeValue(forKey: "key")?.stringValue,
              let command = fields.removeValue(forKey: "command")?.stringValue else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected key and command strings")
        }
        let condition = fields.removeValue(forKey: "when")
        guard condition == nil || condition == .null || condition?.stringValue != nil else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected a when string")
        }
        self.key = key
        self.command = command
        self.when = condition?.stringValue
        self.extraFields = fields
    }

    public func encode(to encoder: Encoder) throws {
        var fields = extraFields
        fields["key"] = .string(key)
        fields["command"] = .string(command)
        fields["when"] = when.map(HarnACPValue.string)
        var container = encoder.singleValueContainer()
        try container.encode(fields)
    }

    var isUnconditional: Bool {
        when?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
    }

    /// Returns the command ID without the leading "-" used to mark removals.
    public var targetCommand: String {
        command.hasPrefix("-") ? String(command.dropFirst()) : command
    }

    public var isRemoval: Bool {
        command.hasPrefix("-")
    }
}

public enum KeybindingFileError: LocalizedError, Equatable {
    case invalidAssignment
    case readFailed(String)
    case decodeFailed(String)
    case writeFailed(String)
    case encodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAssignment: return "Could not apply shortcut: unsupported command or key"
        case .readFailed(let detail): return "Could not read keybindings file: \(detail)"
        case .decodeFailed(let detail): return "keybindings.json is not valid JSON: \(detail)"
        case .writeFailed(let detail): return "Could not write keybindings file: \(detail)"
        case .encodeFailed(let detail): return "Could not encode keybindings: \(detail)"
        }
    }
}

/// Cross-platform persistence for the user's keybindings.json file.
public struct KeybindingFileStore: Sendable {
    public let filePath: String

    /// `filePath` defaults to `~/.burin/keybindings.json` so it matches the
    /// existing themes directory layout. Tests inject a temp path.
    public init(filePath: String? = nil) {
        self.filePath = filePath ?? BurinPlatformPaths.burinFile("keybindings.json")
    }

    public func exists() -> Bool {
        FileManager.default.fileExists(atPath: filePath)
    }

    public func load() throws -> [KeybindingEntry] {
        guard exists() else { return [] }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: filePath))
        } catch {
            throw KeybindingFileError.readFailed(error.localizedDescription)
        }
        if data.isEmpty { return [] }
        do {
            return try JSONDecoder().decode([KeybindingEntry].self, from: data)
        } catch {
            throw KeybindingFileError.decodeFailed(error.localizedDescription)
        }
    }

    public func save(_ entries: [KeybindingEntry]) throws {
        let directory = (filePath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true
            )
        } catch {
            throw KeybindingFileError.writeFailed(error.localizedDescription)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(entries)
        } catch {
            throw KeybindingFileError.encodeFailed(error.localizedDescription)
        }
        do {
            try data.write(to: URL(fileURLWithPath: filePath), options: .atomic)
        } catch {
            throw KeybindingFileError.writeFailed(error.localizedDescription)
        }
    }

    public func deleteFile() throws {
        guard exists() else { return }
        do {
            try FileManager.default.removeItem(atPath: filePath)
        } catch {
            throw KeybindingFileError.writeFailed(error.localizedDescription)
        }
    }
}
