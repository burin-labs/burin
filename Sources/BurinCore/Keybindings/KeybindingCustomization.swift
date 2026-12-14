import Foundation

/// A resolved assignment. Several keystrokes may invoke the same command.
public struct EffectiveBinding: Equatable, Sendable {
    public let key: CommandKey
    public let commandId: String
    public let source: Source

    public enum Source: Sendable, Equatable {
        case `default`
        case user
    }

    public init(key: CommandKey, commandId: String, source: Source) {
        self.key = key
        self.commandId = commandId
        self.source = source
    }
}

/// Owns the desktop projection of the shared override document. An edit reads
/// the latest document and commits it before changing the active assignments.
/// File errors leave the last successful snapshot intact.
public struct KeybindingCustomization {
    public enum Edit {
        case remap([EffectiveBinding])
        case reset
        case ensureFile
    }

    public enum InactiveReason: Equatable, Sendable {
        case invalidKey
        case unsupportedCondition
    }

    public struct InactiveEntry: Equatable, Sendable {
        public let entry: KeybindingEntry
        public let reason: InactiveReason
    }

    public private(set) var entries: [KeybindingEntry] = []
    public private(set) var bindings: [EffectiveBinding]
    public private(set) var inactiveEntries: [InactiveEntry] = []
    public var filePath: String { store.filePath }

    private let store: KeybindingFileStore
    private let defaults: [EffectiveBinding]
    private let resolveCommand: (String) -> String?

    /// The resolver recognizes this host's commands and maps aliases to their
    /// canonical IDs. Unknown commands never participate in resolution or edits.
    public init(
        store: KeybindingFileStore,
        defaults: [EffectiveBinding],
        resolveCommand: @escaping (String) -> String?
    ) {
        self.store = store
        self.defaults = defaults
        self.bindings = defaults
        self.resolveCommand = resolveCommand
    }

    public mutating func reload() throws {
        publish(try store.load())
    }

    public mutating func apply(_ edit: Edit) throws {
        // A malformed existing file must remain openable for repair.
        if case .ensureFile = edit, store.exists() { return }
        var latest = try store.load()
        switch edit {
        case .remap(let assignments):
            for assignment in assignments {
                guard let command = resolveCommand(assignment.commandId) else {
                    throw KeybindingFileError.invalidAssignment
                }
                latest.removeAll { entry in
                    guard entry.isUnconditional,
                          let existing = resolveCommand(entry.targetCommand) else { return false }
                    return existing == command || (!entry.isRemoval && CommandKey.parse(entry.key) == assignment.key)
                }
                latest.append(KeybindingEntry(key: "", command: "-" + command))
                latest.append(KeybindingEntry(key: assignment.key.formatted(), command: command))
            }
            try store.save(latest)
        case .reset:
            latest.removeAll { resolveCommand($0.targetCommand) != nil }
            if latest.isEmpty { try store.deleteFile() } else { try store.save(latest) }
        case .ensureFile:
            if !store.exists() { try store.save(latest) }
        }
        publish(latest)
    }

    private struct ApplicableEntry {
        let entry: KeybindingEntry
        let command: String
        let key: CommandKey?
    }

    private mutating func publish(_ entries: [KeybindingEntry]) {
        var applicable: [ApplicableEntry] = []
        var inactive: [InactiveEntry] = []
        for entry in entries {
            guard let command = resolveCommand(entry.targetCommand) else { continue }
            guard entry.isUnconditional else {
                inactive.append(InactiveEntry(entry: entry, reason: .unsupportedCondition))
                continue
            }
            let key = CommandKey.parse(entry.key)
            guard key != nil || (entry.isRemoval && entry.key.isEmpty) else {
                inactive.append(InactiveEntry(entry: entry, reason: .invalidKey))
                continue
            }
            applicable.append(ApplicableEntry(entry: entry, command: command, key: key))
        }
        let removals = applicable.filter { $0.entry.isRemoval }
        var resolved = defaults.filter { binding in
            !removals.contains { $0.command == binding.commandId && ($0.key == nil || $0.key == binding.key) }
        }
        for addition in applicable where !addition.entry.isRemoval {
            guard let key = addition.key else { continue }
            resolved.removeAll { $0.key == key }
            resolved.append(EffectiveBinding(key: key, commandId: addition.command, source: .user))
        }
        self.entries = entries
        self.bindings = resolved
        self.inactiveEntries = inactive
    }
}
