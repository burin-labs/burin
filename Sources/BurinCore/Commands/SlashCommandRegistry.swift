//
//  SlashCommandRegistry.swift
//  BurinCore
//
//  Metadata-first registry for the IDE's slash commands. Each command
//  carries a name, a short description, and a usage hint. Frontends install
//  handler closures for the commands they actually service — the registry
//  itself is UI-free.
//
//  The parity story: command identity lives in the cross-surface catalog
//  (spec/slash-command-catalog.json), which generates this registry's
//  default command set and the Rust TUI's table from one source of truth.
//  Per-surface availability is declared there honestly instead of being
//  re-encoded by hand on every surface.
//

import Foundation

public final class SlashCommandRegistry: @unchecked Sendable {

    public static let shared = SlashCommandRegistry()

    public enum CommandCategory: String, Sendable, Equatable, CaseIterable {
        case model
        case credentials
        case conversation
        case planning
        case feedback
        case project
        case appearance
    }

    public enum CommandDispatchClass: String, Sendable, Equatable {
        case instantRead
        case instantConfig
        case conversationMutating
        case sessionLifecycle
    }

    public struct Command: Sendable, Equatable {
        public let name: String
        public let description: String
        public let usage: String
        public let category: CommandCategory
        public let dispatchClass: CommandDispatchClass

        public init(
            name: String,
            description: String,
            usage: String,
            category: CommandCategory,
            dispatchClass: CommandDispatchClass
        ) {
            self.name = name
            self.description = description
            self.usage = usage
            self.category = category
            self.dispatchClass = dispatchClass
        }
    }

    public typealias Handler = @Sendable (String) async -> Void

    private let lock = NSLock()
    private let flags: FeatureFlags
    private var commandsByName: [String: Command] = [:]
    private var handlersByName: [String: Handler] = [:]

    public init(flags: FeatureFlags = .shared) {
        self.flags = flags
        registerDefaults()
    }

    /// Returns every command sorted by category then name. Deterministic so
    /// `/help` output is stable across surfaces.
    public func commands() -> [Command] {
        lock.lock(); defer { lock.unlock() }
        return commandsByName.values.filter { flags.isCommandVisible($0.name) }.sorted { lhs, rhs in
            if lhs.category.rawValue == rhs.category.rawValue {
                return lhs.name < rhs.name
            }
            return lhs.category.rawValue < rhs.category.rawValue
        }
    }

    public func command(named name: String) -> Command? {
        lock.lock(); defer { lock.unlock() }
        return flags.isCommandVisible(name) ? commandsByName[name] : nil
    }

    /// Return commands matching a slash-input query, ranked for autocomplete.
    /// Query may include or omit the leading `/`; matching prefers command-name
    /// prefixes before broader name/description/usage matches.
    public func suggestedCommands(matching query: String, limit: Int = 16) -> [Command] {
        guard limit > 0 else { return [] }
        var normalizedQuery = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedQuery.hasPrefix("/") {
            normalizedQuery.removeFirst()
        }
        normalizedQuery = normalizedQuery.lowercased()
        let allCommands = commands()
        guard !normalizedQuery.isEmpty else {
            return Array(allCommands.prefix(limit))
        }

        let ranked = allCommands.compactMap { command -> (rank: Int, command: Command)? in
            let bareName = command.name.hasPrefix("/")
                ? String(command.name.dropFirst()).lowercased()
                : command.name.lowercased()
            let fullName = command.name.lowercased()
            if bareName.hasPrefix(normalizedQuery) {
                return (0, command)
            }
            if fullName.contains(normalizedQuery) {
                return (1, command)
            }
            let searchable = [
                command.description,
                command.usage,
                command.category.rawValue
            ].joined(separator: " ").lowercased()
            if searchable.contains(normalizedQuery) {
                return (2, command)
            }
            return nil
        }
        .sorted { lhs, rhs in
            if lhs.rank != rhs.rank {
                return lhs.rank < rhs.rank
            }
            return lhs.command.name < rhs.command.name
        }

        return Array(ranked.prefix(limit).map(\.command))
    }

    public func register(_ command: Command, handler: Handler? = nil) {
        lock.lock()
        commandsByName[command.name] = command
        if let handler {
            handlersByName[command.name] = handler
        }
        lock.unlock()
    }

    /// Install a handler for an already-registered command. Frontends call
    /// this to attach their UI-touching behavior to the shared metadata.
    public func installHandler(for name: String, handler: @escaping Handler) {
        lock.lock()
        handlersByName[name] = handler
        lock.unlock()
    }

    public func handler(for name: String) -> Handler? {
        lock.lock(); defer { lock.unlock() }
        return flags.isCommandVisible(name) ? handlersByName[name] : nil
    }

    @discardableResult
    public func dispatch(_ rawInput: String) async -> Bool {
        let trimmed = rawInput.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/") else { return false }
        let (commandName, args) = Self.splitCommand(trimmed)
        guard let handler = handler(for: commandName) else { return false }
        await handler(args)
        return true
    }

    public static func splitCommand(_ input: String) -> (name: String, args: String) {
        if let spaceIndex = input.firstIndex(of: " ") {
            let name = String(input[..<spaceIndex])
            let args = String(input[input.index(after: spaceIndex)...])
            return (name, args.trimmingCharacters(in: .whitespaces))
        }
        return (input, "")
    }

    // MARK: - Default command set
    //
    // The default command set is generated from the cross-surface catalog at
    // `spec/slash-command-catalog.json` (see CommandCatalog.generated.swift;
    // regen with `pnpm run codegen:commands`). Adding a command means editing
    // the catalog once — every surface picks it up from there.

    private func registerDefaults() {
        lock.lock()
        for command in Self.generatedDefaultCommands {
            commandsByName[command.name] = command
        }
        lock.unlock()
    }

    /// Render the catalog as a multi-line human-readable string, grouped by
    /// category. Used by /help on every surface so the output matches.
    public func renderHelp() -> String {
        let grouped = Dictionary(grouping: commands(), by: { $0.category })
        var lines: [String] = ["Slash commands:"]
        for category in CommandCategory.allCases {
            guard let group = grouped[category], !group.isEmpty else { continue }
            lines.append("")
            lines.append("  \(category.rawValue):")
            for command in group {
                lines.append("    \(command.name.padding(toLength: 10, withPad: " ", startingAt: 0))  \(command.description)")
                lines.append("      usage: \(command.usage)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
