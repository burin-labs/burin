//
//  FormatterService.swift
//  burin
//
//  Format-on-save service. Runs external formatters (prettier, black, swiftformat,
//  rustfmt, gofmt, etc.) when files are saved. Stores per-language formatter
//  configuration in UserDefaults with built-in defaults for common languages.
//

import Foundation
import BurinCore
import Combine
import os

private let formatterLogger = Logger(subsystem: "com.burin.code", category: "FormatterService")

// MARK: - Formatter Config

struct FormatterConfig: Codable, Equatable {
    var command: String
    var arguments: [String]
    var isEnabled: Bool

    init(command: String, arguments: [String] = [], isEnabled: Bool = true) {
        self.command = command
        self.arguments = arguments
        self.isEnabled = isEnabled
    }
}

// MARK: - Formatter Error

enum FormatterError: LocalizedError {
    case notConfigured
    case commandNotFound(String)
    case formatFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return String(localized: "No formatter configured for this language.")
        case .commandNotFound(let command):
            return String(localized: "Formatter command not found: \(command)")
        case .formatFailed(let detail):
            return String(localized: "Formatting failed: \(detail)")
        }
    }
}

// MARK: - Formatter Service

@MainActor
final class FormatterService: ObservableObject {
    static let shared = FormatterService()

    /// The UserDefaults instance used for persistence. Tests inject an
    /// isolated suite so parallel runs don't stomp on each other.
    private let userDefaults: UserDefaults

    // MARK: - Published Settings

    @Published var formatOnSave: Bool {
        didSet {
            userDefaults.set(formatOnSave, forKey: Keys.formatOnSave)
        }
    }

    @Published var trimTrailingWhitespace: Bool {
        didSet {
            userDefaults.set(trimTrailingWhitespace, forKey: Keys.trimTrailingWhitespace)
        }
    }

    @Published var useSpacesForTabs: Bool {
        didSet {
            userDefaults.set(useSpacesForTabs, forKey: Keys.useSpacesForTabs)
        }
    }

    @Published var tabSize: Int {
        didSet {
            userDefaults.set(tabSize, forKey: Keys.tabSize)
        }
    }

    /// Whether to auto-detect indentation from the file content (overrides useSpacesForTabs/tabSize per file).
    @Published var autoDetectIndentation: Bool {
        didSet {
            userDefaults.set(autoDetectIndentation, forKey: Keys.autoDetectIndentation)
        }
    }

    @Published var formatterConfigs: [String: FormatterConfig] {
        didSet {
            saveConfigs()
        }
    }

    /// Cache for resolved command paths to avoid blocking the UI with subprocess calls
    private(set) var resolvedCommandCache: [String: String?] = [:]

    /// Returns a cached resolved path for a command, or nil on cache miss.
    /// Does NOT block to resolve — call `prewarmCommandCache()` first.
    func cachedResolvedCommand(_ command: String) -> String? {
        if let cached = resolvedCommandCache[command] {
            return cached
        }
        return nil
    }

    /// Pre-warm the command cache on a background thread so cachedResolvedCommand
    /// never blocks the main actor.
    func prewarmCommandCache() async {
        let configs = availableFormatters()
        let commands = Set(configs.values.map(\.command).filter { !$0.isEmpty })
        let root = WorkspaceSelection.shared.projectRoot

        for command in commands {
            let resolved = await Task.detached {
                CommandResolver.resolve(command, projectRoot: root)
            }.value
            resolvedCommandCache[command] = resolved
        }
        // Also warm common runtime commands
        for cmd in ["node", "npm", "pnpm"] {
            let resolved = await Task.detached {
                CommandResolver.resolve(cmd, projectRoot: root)
            }.value
            resolvedCommandCache[cmd] = resolved
        }
        objectWillChange.send()
    }

    // MARK: - UserDefaults Keys

    private enum Keys {
        static let formatOnSave = "burin_formatter_formatOnSave"
        static let trimTrailingWhitespace = "burin_formatter_trimTrailingWhitespace"
        static let useSpacesForTabs = "burin_formatter_useSpacesForTabs"
        static let tabSize = "burin_formatter_tabSize"
        static let autoDetectIndentation = "burin_formatter_autoDetectIndentation"
        static let formatterConfigs = "burin_formatter_configs"
    }

    /// What Tab, Return and Indent add in this file. Never empty. Some kinds of
    /// file need tab characters, whatever is in them.
    func indent(of content: String, at path: String?) -> String {
        let name = (path as NSString?)?.lastPathComponent.lowercased() ?? ""
        return ["makefile", ".mk", ".tsv", ".go"].contains(where: name.hasSuffix) ? "\t" : usualIndent(of: content)
    }

    /// The indent the text itself uses, or else the one from Settings.
    func usualIndent(of content: String) -> String {
        let (usesSpaces, size) = autoDetectIndentation
            ? detectIndentation(in: content, fallbackTabSize: tabSize)
            : (useSpacesForTabs, tabSize)
        return usesSpaces ? String(repeating: " ", count: max(1, size)) : "\t"
    }

    /// Detect indentation style from file content. Returns (usesSpaces, size).
    nonisolated func detectIndentation(in content: String, fallbackTabSize: Int = 4) -> (usesSpaces: Bool, size: Int) {
        var spaceLines = 0
        var tabLines = 0
        var indentWidths: [Int] = []

        var prevIndent = 0
        for line in content.utf8.split(separator: 0x0A, maxSplits: 200).prefix(200) {
            guard let first = line.first, first == 0x20 || first == 0x09 else {
                prevIndent = 0
                continue
            }
            if first == 0x09 {
                tabLines += 1
                prevIndent = 0
            } else {
                let spaceCount = line.prefix(while: { $0 == 0x20 }).count
                spaceLines += 1
                let diff = abs(spaceCount - prevIndent)
                if diff > 0 && diff <= 8 {
                    indentWidths.append(diff)
                }
                prevIndent = spaceCount
            }
        }

        if tabLines > spaceLines {
            return (false, fallbackTabSize)
        }

        // Find most common indent width difference
        var widthCounts: [Int: Int] = [:]
        for w in indentWidths { widthCounts[w, default: 0] += 1 }
        let detectedSize = widthCounts.max(by: { $0.value < $1.value })?.key ?? fallbackTabSize
        return (true, detectedSize)
    }

    // MARK: - Built-in Defaults

    private static let builtInDefaults: [String: FormatterConfig] = {
        /// Only enable a formatter by default if the tool is installed
        func config(_ command: String, args: [String] = []) -> FormatterConfig {
            let found = ExecutableResolver.resolve(command) != nil
            return FormatterConfig(command: command, arguments: args, isEnabled: found)
        }

        let harnFound = HarnVMBridge.findBundledBinary(named: "harn") != nil
            || ExecutableResolver.resolve("harn") != nil
        let harnConfig = FormatterConfig(command: "harn", arguments: ["fmt"], isEnabled: harnFound)

        let prettierWrite = config("prettier", args: ["--write"])
        return [
            "typescript": prettierWrite,
            "javascript": prettierWrite,
            "typescriptreact": prettierWrite,
            "javascriptreact": prettierWrite,
            "css": prettierWrite,
            "scss": prettierWrite,
            "json": prettierWrite,
            "html": prettierWrite,
            "python": config("black", args: ["--quiet"]),
            "swift": config("swiftformat"),
            "rust": config("rustfmt"),
            "go": config("gofmt"),
            "harn": harnConfig
        ]
    }()

    // MARK: - Init

    init(defaults: UserDefaults = .standard) {
        self.userDefaults = defaults
        self.formatOnSave = defaults.bool(forKey: Keys.formatOnSave)
        // Default to true if the key hasn't been set yet
        if defaults.object(forKey: Keys.trimTrailingWhitespace) == nil {
            self.trimTrailingWhitespace = true
        } else {
            self.trimTrailingWhitespace = defaults.bool(forKey: Keys.trimTrailingWhitespace)
        }
        if defaults.object(forKey: Keys.useSpacesForTabs) == nil {
            self.useSpacesForTabs = true
        } else {
            self.useSpacesForTabs = defaults.bool(forKey: Keys.useSpacesForTabs)
        }
        let savedTabSize = defaults.integer(forKey: Keys.tabSize)
        self.tabSize = savedTabSize > 0 ? savedTabSize : 4
        if defaults.object(forKey: Keys.autoDetectIndentation) == nil {
            self.autoDetectIndentation = true
        } else {
            self.autoDetectIndentation = defaults.bool(forKey: Keys.autoDetectIndentation)
        }

        if let data = defaults.data(forKey: Keys.formatterConfigs) {
            do {
                self.formatterConfigs = try JSONDecoder().decode([String: FormatterConfig].self, from: data)
            } catch {
                formatterLogger.error("Failed to decode formatter configs: \(error.localizedDescription)")
                self.formatterConfigs = [:]
            }
        } else {
            self.formatterConfigs = [:]
        }
    }

    /// Strips trailing whitespace from every line in the given string.
    func trimTrailingWhitespaceFromLines(_ content: String) -> String {
        content
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                var s = line
                while s.last?.isWhitespace == true { s = s.dropLast() }
                return String(s)
            }
            .joined(separator: "\n")
    }

    // MARK: - Public API

    /// Returns the effective formatter configs (built-in defaults merged with user overrides).
    func availableFormatters() -> [String: FormatterConfig] {
        var merged = Self.builtInDefaults
        for (lang, config) in formatterConfigs {
            merged[lang] = config
        }
        return merged
    }

    /// Format a file on disk using the configured formatter for the given language.
    ///
    /// - Parameters:
    ///   - filePath: Absolute path to the file to format.
    ///   - languageId: Language identifier (e.g. "typescript", "python", "swift").
    /// - Returns: The formatted file content, or nil if formatting is disabled for this language.
    /// - Throws: `FormatterError` if the formatter fails.
    func format(filePath: String, languageId: String) async throws -> String? {
        // A formatter loads the project's plugins and configuration.
        let root = WorkspaceSelection.shared.projectRoot
        if let root, !WorkspaceTrustStore.shared.allowsProjectPrograms(in: root) { return nil }
        let configs = availableFormatters()

        guard let config = configs[languageId] else {
            return nil
        }

        guard config.isEnabled else {
            return nil
        }

        guard let resolvedCommand = resolveCommand(config.command) else {
            throw FormatterError.commandNotFound(config.command)
        }

        let isStdoutFormatter = config.command == "gofmt"

        return try await runFormatter(
            command: resolvedCommand,
            arguments: config.arguments,
            filePath: filePath,
            captureStdout: isStdoutFormatter,
            fromProject: root
        )
    }

    /// Check if a command exists on the system PATH, in node_modules/.bin, or in common tool locations.
    ///
    /// - Parameter command: The command name (e.g. "prettier").
    /// - Returns: The full path to the command, or nil if not found.
    func resolveCommand(_ command: String) -> String? {
        CommandResolver.resolve(command, projectRoot: WorkspaceSelection.shared.projectRoot)
    }

    // MARK: - Private

    private func runFormatter(
        command: String,
        arguments: [String],
        filePath: String,
        captureStdout: Bool,
        fromProject folder: String?
    ) async throws -> String {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                Self.executeFormatter(
                    command: command, arguments: arguments, filePath: filePath,
                    captureStdout: captureStdout, fromProject: folder, continuation: continuation
                )
            }
        }
    }

    // swiftlint:disable:next function_parameter_count
    private nonisolated static func executeFormatter(
        command: String, arguments: [String], filePath: String,
        captureStdout: Bool, fromProject folder: String?, continuation: CheckedContinuation<String, any Error>
    ) {
        let result: SubprocessDrainResult
        do {
            result = try SubprocessDrain.run(
                executable: command,
                arguments: arguments + [filePath],
                currentDirectory: nil,
                environment: nil,
                timeout: nil,
                fromProject: folder,
                // It may be halfway through writing the person's file.
                timeToFinish: 5
            )
        } catch {
            continuation.resume(throwing: FormatterError.formatFailed("Failed to run \(command): \(error.localizedDescription)"))
            return
        }

        guard result.exitCode == 0 else {
            continuation.resume(throwing: FormatterError.formatFailed("\(command) exited with code \(result.exitCode): \(result.stderr)"))
            return
        }

        if captureStdout {
            if let formatted = String(data: result.stdoutData, encoding: .utf8) {
                continuation.resume(returning: formatted)
            } else {
                continuation.resume(throwing: FormatterError.formatFailed("Could not decode formatter output as UTF-8."))
            }
        } else {
            do {
                let formatted = try String(contentsOfFile: filePath, encoding: .utf8)
                continuation.resume(returning: formatted)
            } catch {
                continuation.resume(throwing: FormatterError.formatFailed("Failed to read formatted file: \(error.localizedDescription)"))
            }
        }
    }

    private func saveConfigs() {
        do {
            let data = try JSONEncoder().encode(formatterConfigs)
            userDefaults.set(data, forKey: Keys.formatterConfigs)
        } catch {
            formatterLogger.error("Failed to encode formatter configs: \(error.localizedDescription)")
        }
    }
}
