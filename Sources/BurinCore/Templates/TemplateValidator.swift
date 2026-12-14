//
//  TemplateValidator.swift
//  BurinCore
//
//  Compile-validates file-scope templates by writing a temp file,
//  running the language's fastCheck command, and cleaning up.
//  Only file-scope templates are validated; snippets are not standalone-compilable.
//

import Foundation

public struct TemplateValidator {
    public let projectRoot: String

    /// Prefix every fast-check temp file shares, used both for writing and
    /// for sweep-cleanup so nothing from a crashed earlier run sticks around.
    /// Keep this hidden so source scanners such as SwiftPM do not cache the
    /// short-lived file as a package input while validation is running.
    public static let tempFilePrefix = ".burin_template_check_generated"
    private static let legacyTempFilePrefix = "burin_template_check_generated"
    private static let templateCheckArtifactsSubdir = ".burin/template-checks"

    /// How long the validator will wait for the fast-check command to
    /// complete before giving up. Kept in production code as a constant
    /// so the default runner and any injected runner agree on the
    /// contract.
    public static let defaultCheckTimeoutSeconds: TimeInterval = 20

    /// Injection point for the actual subprocess invocation. Tests
    /// supply a mock that asserts on the rendered command shape
    /// (executable, arguments, working directory) without paying the
    /// cost of a real compiler/shell launch — that's both faster and
    /// removes a class of timing-sensitive flakes on slower CI runners.
    public typealias CommandRunner = @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ currentDirectory: String
    ) throws -> SubprocessDrainResult

    private let runner: CommandRunner

    public init(projectRoot: String, runner: CommandRunner? = nil) {
        self.projectRoot = projectRoot
        self.runner = runner ?? Self.defaultRunner
        Self.sweepLeftovers(projectRoot: projectRoot)
    }

    private static let defaultRunner: CommandRunner = { executable, arguments, cwd in
        try SubprocessDrain.run(
            executable: executable,
            arguments: arguments,
            currentDirectory: cwd,
            environment: ProcessInfo.processInfo.environment,
            timeout: TemplateValidator.defaultCheckTimeoutSeconds,
            drainQueueLabel: "burin.template-validator.drain"
        )
    }

    private static func tempArtifactsDir(for projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent(templateCheckArtifactsSubdir)
    }

    /// Walk the project and delete any `burin_template_check_generated.*`
    /// files. Called at init time so a crashed validation from a prior
    /// process doesn't leave stale scratch files that break the next compile.
    /// We keep this narrow to known locations so concurrent check runs can
    /// safely proceed without deleting each other’s active files.
    private static func sweepLeftovers(projectRoot: String) {
        let fm = FileManager.default

        if let rootContents = try? fm.contentsOfDirectory(atPath: projectRoot) {
            for entry in rootContents where entry.hasPrefix(tempFilePrefix) || entry.hasPrefix(legacyTempFilePrefix) {
                try? fm.removeItem(atPath: (projectRoot as NSString).appendingPathComponent(entry))
            }
        }

        let artifactDir = tempArtifactsDir(for: projectRoot)
        guard let artifactEnumerator = fm.enumerator(atPath: artifactDir) else { return }
        for case let entry as String in artifactEnumerator {
            if entry.hasPrefix(tempFilePrefix) || entry.hasPrefix(legacyTempFilePrefix) {
                try? fm.removeItem(atPath: (artifactDir as NSString).appendingPathComponent(entry))
            }
        }
    }

    public struct ValidationResult: Sendable {
        public let passed: Bool
        public let error: String?

        public static let success = ValidationResult(passed: true, error: nil)
    }

    /// Validate that a file-scope template compiles when placeholders are replaced
    /// with safe default values. Writes a temp file in the template's target directory,
    /// runs fastCheck, then deletes the temp file.
    public func validate(
        template: Template,
        content: String,
        langConfig: LanguageConfig?
    ) -> ValidationResult {
        guard template.scope == .file else { return .success } // Snippets aren't validated
        guard let fastCheck = langConfig?.fastCheck else { return .success }

        let stubBody = langConfig?.scaffoldStub ?? "{ }"
        var replacements: [String: String] = [
            "testName": "BurinTemplateValidation",
            "name": "BurinTemplateValidation",
            "body": stubBody,
            "description": "Template validation"
        ]
        // Resolve {package} for languages with namespace declarations
        if let dir = template.directory {
            if let ns = TemplateResolver.deriveNamespace(directory: dir, langConfig: langConfig) {
                replacements["package"] = ns
            }
        }
        let rendered = TemplateLibrary.render(content, replacements: replacements)

        // Write to a checked-in scratch path that is isolated from source
        // files and fast to scan; this avoids polluting project directories.
        let targetDir: String
        let defaultDir = Self.tempArtifactsDir(for: projectRoot)
        if let dir = template.directory, !dir.isEmpty, dir != "." {
            targetDir = (defaultDir as NSString).appendingPathComponent(dir)
        } else {
            targetDir = defaultDir
        }

        let ext = extensionForLanguage(template.language)
        let tempFileName = "\(Self.tempFilePrefix)-\(UUID().uuidString).\(ext)"
        let tempFilePath = (targetDir as NSString).appendingPathComponent(tempFileName)

        // Ensure directory exists and any leftover from a crashed prior run
        // gets cleared before we write — so a stale file from the same path
        // can't be mistaken for the current check's input.
        try? FileManager.default.createDirectory(
            atPath: targetDir, withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(atPath: tempFilePath)

        let renderedWithTrailingNewline = rendered.hasSuffix("\n") ? rendered : "\(rendered)\n"
        guard (try? renderedWithTrailingNewline.write(toFile: tempFilePath, atomically: true, encoding: .utf8))
            != nil
        else {
            return ValidationResult(passed: false, error: "Failed to write temp file")
        }

        defer {
            try? FileManager.default.removeItem(atPath: tempFilePath)
        }

        // Scope the check command to the specific directory.
        let scopedCheck = scopeFastCheck(fastCheck, directory: targetDir)
        let checkCommand = renderedFastCheckCommand(scopedCheck, filePath: tempFilePath)

        let invocation = ShellPathResolver.invocation(for: checkCommand)
        let result: SubprocessDrainResult
        do {
            result = try runner(
                invocation.executablePath,
                invocation.arguments,
                projectRoot
            )
        } catch {
            return ValidationResult(passed: false, error: "Failed to run check: \(error)")
        }

        if result.exitCode == 0 {
            return .success
        }

        let combined = result.combinedOutput
            .replacingOccurrences(of: tempFilePath, with: "<template>")
            .replacingOccurrences(of: tempFileName, with: "<template>")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ValidationResult(passed: false, error: String(combined.prefix(1000)))
    }

    // MARK: - Helpers

    private func renderedFastCheckCommand(_ command: String, filePath: String) -> String {
        let escapedFilePath = Self.shellEscape(filePath)
        if command.contains("$FILE") || command.contains("{file}") {
            return command
                .replacingOccurrences(of: "$FILE", with: escapedFilePath)
                .replacingOccurrences(of: "{file}", with: escapedFilePath)
        }
        guard fastCheckCommandAcceptsFilePath(command) else {
            return command
        }
        return "\(command) \(escapedFilePath)"
    }

    /// Shell-escape a string value using single quotes.
    /// Internal single quotes are escaped as `'\''`.
    static func shellEscape(_ value: String) -> String {
        // Empty string → ''
        if value.isEmpty { return "''" }

        // If the value is safe (only alphanumeric, dots, slashes, hyphens, underscores), return as-is
        if value.range(of: #"^[a-zA-Z0-9._/\-]+$"#, options: .regularExpression) != nil {
            return value
        }

        // Single-quote wrap, escaping internal single quotes
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    public func extensionForLanguage(_ language: String) -> String {
        let map: [String: String] = [
            "go": "go", "typescript": "ts", "javascript": "js",
            "swift": "swift", "python": "py", "rust": "rs",
            "ruby": "rb", "java": "java", "kotlin": "kt",
            "cpp": "cpp", "c": "c", "csharp": "cs",
            "php": "php", "scala": "scala", "dart": "dart"
        ]
        return map[language] ?? language
    }

    private func scopeFastCheck(_ command: String, directory: String) -> String {
        // Go: scope ./... to the specific directory
        if command.contains("./...") {
            var relDir = directory
            if relDir.hasPrefix(projectRoot) {
                relDir = String(relDir.dropFirst(projectRoot.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            if !relDir.isEmpty && relDir != "." {
                return command.replacingOccurrences(of: "./...", with: "./\(relDir)/...")
            }
        }
        return command
    }

    private func fastCheckCommandAcceptsFilePath(_ command: String) -> Bool {
        let filePathPrefixes = [
            "ruby -c", "python -m py_compile", "php -l",
            "luac -p", "swiftc -typecheck", "bash -n"
        ]
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return filePathPrefixes.contains { prefix in
            trimmed == prefix || trimmed.hasPrefix("\(prefix) ")
        }
    }
}
