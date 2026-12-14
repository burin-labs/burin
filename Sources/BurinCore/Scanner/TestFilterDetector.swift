//
//  TestFilterDetector.swift
//  BurinCore
//
//  Deterministic scanner-time detection of project-specific test filtering.
//

import Foundation

enum TestFilterDetector {
    static func apply(to scanResult: inout ScanResult, projectRoot: String) {
        if scanResult.project.detectedTestFilterTemplate?.isEmpty ?? true {
            let template = detect(
                projectRoot: projectRoot,
                testCommands: scanResult.project.testCommands,
                detectedTestCommand: scanResult.project.detectedTestCommand,
                files: scanResult.files
            )
            scanResult.project.detectedTestFilterTemplate = template
        }

        for index in scanResult.folders.indices where !scanResult.folders[index].context.testCommand.isEmpty {
            if let folderTemplate = detect(
                projectRoot: projectRoot,
                testCommands: [scanResult.folders[index].context.testCommand: "folder test command"],
                detectedTestCommand: scanResult.folders[index].context.testCommand,
                files: scanResult.files
            ) {
                scanResult.folders[index].context.testFilterTemplate = folderTemplate
            }
        }
    }

    static func detect(
        projectRoot: String,
        testCommands: [String: String],
        detectedTestCommand: String?,
        files: [FileRecord]
    ) -> String? {
        let candidates = commandCandidates(from: testCommands, detectedTestCommand: detectedTestCommand)
        for command in candidates {
            if let template = template(forCommand: command) {
                return template
            }
        }

        if let template = detectFromPackageScripts(projectRoot: projectRoot, files: files) {
            return template
        }

        let fileNames = Set(files.map(\.fileName))
        let paths = Set(files.map(\.relativePath))
        if fileNames.contains("Package.swift") { return "--filter {testClass}" }
        if fileNames.contains("go.mod") { return "./{dir}/" }
        if fileNames.contains("build.gradle") || fileNames.contains("build.gradle.kts")
            || fileNames.contains("gradlew") || fileNames.contains("gradlew.bat") {
            return "--tests *{testClass}"
        }
        if fileNames.contains("pyproject.toml") || fileNames.contains("pytest.ini")
            || fileNames.contains("tox.ini") || fileNames.contains("conftest.py") {
            return "{file}"
        }
        if paths.contains(where: { $0.hasSuffix("CMakeLists.txt") }) {
            return "-R {testName}"
        }

        return nil
    }

    private static func commandCandidates(
        from commands: [String: String],
        detectedTestCommand: String?
    ) -> [String] {
        var candidates: [String] = []
        if let detectedTestCommand, !detectedTestCommand.isEmpty {
            candidates.append(detectedTestCommand)
        }
        for (key, value) in commands.sorted(by: { $0.key < $1.key }) {
            if looksLikeShellCommand(key) || template(forCommand: key) != nil {
                candidates.append(key)
            }
            if looksLikeShellCommand(value) || template(forCommand: value) != nil {
                candidates.append(value)
            }
        }
        return candidates
    }

    private static func template(forCommand command: String) -> String? {
        for config in LanguageConfigRegistry.shared.configs {
            guard let template = config.testFilterTemplate, !template.isEmpty else { continue }
            if commandMatches(command, config: config) {
                return template
            }
        }
        return nil
    }

    private static func commandMatches(_ command: String, config: LanguageConfig) -> Bool {
        for alias in commandAliases(for: config) where commandMatchesAlias(command, alias: alias) {
            return true
        }
        return false
    }

    private static func commandAliases(for config: LanguageConfig) -> [String] {
        var aliases: [String] = []
        for (tool, command) in config.testCommands ?? [:] {
            aliases.append(tool)
            aliases.append(command)
        }
        aliases.append(contentsOf: config.testCommandAliases ?? [])
        return aliases
    }

    private static func commandMatchesAlias(_ command: String, alias: String) -> Bool {
        let normalizedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedAlias.isEmpty else { return false }

        let aliasTokens = commandTokenVariants(normalizedAlias)
        let commandTokens = commandTokenVariants(command.lowercased())
        guard !aliasTokens.isEmpty, commandTokens.count >= aliasTokens.count else {
            return false
        }

        if aliasTokens.count == 1 {
            return commandTokens.contains { !$0.isDisjoint(with: aliasTokens[0]) }
        }

        for startIndex in 0...(commandTokens.count - aliasTokens.count) {
            var matched = true
            for offset in aliasTokens.indices
                where commandTokens[startIndex + offset].isDisjoint(with: aliasTokens[offset]) {
                matched = false
                break
            }
            if matched {
                return true
            }
        }
        return false
    }

    private static func commandTokenVariants(_ command: String) -> [Set<String>] {
        let rawTokens = command.components(separatedBy: .whitespacesAndNewlines)
        var tokens: [Set<String>] = []
        for rawToken in rawTokens {
            let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()[]{};,"))
            guard !token.isEmpty else { continue }
            var variants: Set<String> = [token]
            let basename = (token as NSString).lastPathComponent
            if !basename.isEmpty {
                variants.insert(basename)
            }
            tokens.append(variants)
        }
        return tokens
    }

    private static func detectFromPackageScripts(projectRoot: String, files: [FileRecord]) -> String? {
        let packageFiles = files
            .filter { $0.fileName == "package.json" }
            .map(\.relativePath)
            .sorted()
        for relativePath in packageFiles {
            guard let path = safeProjectPath(projectRoot: projectRoot, relativePath: relativePath) else {
                continue
            }
            guard let data = FileManager.default.contents(atPath: path),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let scripts = json["scripts"] as? [String: String] else {
                continue
            }
            let testScriptNames = scripts.keys
                .filter { $0 == "test" || $0.hasPrefix("test:") }
                .sorted()
            for name in testScriptNames {
                if let command = scripts[name], template(forCommand: command) == "-- {file}" {
                    return "-- {file}"
                }
            }
        }
        return nil
    }

    private static func safeProjectPath(projectRoot: String, relativePath: String) -> String? {
        guard !relativePath.hasPrefix("/") else { return nil }
        let parts = relativePath.components(separatedBy: "/")
        guard !parts.contains("..") else { return nil }
        return (projectRoot as NSString).appendingPathComponent(relativePath)
    }

    private static func looksLikeShellCommand(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("./") || trimmed.hasPrefix("cd ") { return true }
        if trimmed.contains(" ") || trimmed.contains("/") { return true }
        return LanguageConfigRegistry.allowedBuildTools.contains(trimmed)
    }
}
