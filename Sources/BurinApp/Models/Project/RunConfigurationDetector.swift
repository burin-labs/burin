//
//  RunConfigurationDetector.swift
//  burin
//
//  Manifest-backed run/debug/test profile detection for the IDE launcher.
//

import Foundation
import BurinCore
import os

private let runConfigurationDetectorLogger = Logger(
    subsystem: "com.burin.code",
    category: "RunConfigurationDetector"
)

/// Detection walks the project tree and reads manifests, so it runs off the
/// main actor. Holding no stored state keeps the type `Sendable` and lets the
/// shared `FileManager` be referenced inside the detached walk rather than
/// captured across it.
struct RunConfigurationDetector: Sendable {
    private var fileManager: FileManager { .default }

    func detect(in projectPath: String) -> [RunConfiguration] {
        let root = (projectPath as NSString).standardizingPath
        let projectDirectories = detectedProjectDirectories(root: root)
        var configurations: [RunConfiguration] = []

        for directory in projectDirectories {
            configurations.append(contentsOf: detectPackageScripts(in: directory, root: root))
            configurations.append(contentsOf: detectMakefileTargets(in: directory, root: root))
            configurations.append(contentsOf: detectCargoCommands(in: directory, root: root))
            configurations.append(contentsOf: detectSwiftCommands(in: directory, root: root))
            configurations.append(contentsOf: detectGoCommands(in: directory, root: root))
            configurations.append(contentsOf: detectGradleCommands(in: directory, root: root))
        }

        configurations.append(contentsOf: detectEnvironmentProfileCommands(root: root))
        return stableUnique(configurations, root: root)
    }

    private func detectedProjectDirectories(root: String) -> [String] {
        var directories = Set([root])
        for subproject in SubProjectDetector().detect(root: root, maxDepth: 2) {
            directories.insert((subproject.path as NSString).standardizingPath)
        }
        return directories.sorted()
    }

    private func detectPackageScripts(in directory: String, root: String) -> [RunConfiguration] {
        let packagePath = (directory as NSString).appendingPathComponent("package.json")
        guard fileManager.fileExists(atPath: packagePath) else { return [] }
        guard let data = fileManager.contents(atPath: packagePath) else { return [] }

        let object: [String: Any]
        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return []
            }
            object = json
        } catch {
            runConfigurationDetectorLogger.error(
                "Failed to parse package.json at \(packagePath, privacy: .private(mask: .hash)): \(error.localizedDescription)"
            )
            return []
        }

        guard let scripts = object["scripts"] as? [String: Any] else { return [] }
        let manager = nodePackageManager(in: directory)
        return scripts.keys
            .sorted(by: scriptSort)
            .prefix(20)
            .map { script in
                RunConfiguration(
                    name: scopedName("npm: \(script)", directory: directory, root: root),
                    command: nodeScriptCommand(manager: manager, script: script),
                    workingDirectory: directory,
                    type: inferConfigType(from: script),
                    isAutoDetected: true
                )
            }
    }

    private func detectMakefileTargets(in directory: String, root: String) -> [RunConfiguration] {
        let makefilePath = (directory as NSString).appendingPathComponent("Makefile")
        guard fileManager.fileExists(atPath: makefilePath) else { return [] }
        let content: String
        do {
            content = try String(contentsOfFile: makefilePath, encoding: .utf8)
        } catch {
            runConfigurationDetectorLogger.error(
                "Failed to read Makefile at \(makefilePath, privacy: .private(mask: .hash)): \(error.localizedDescription)"
            )
            return []
        }

        var targets: [String] = []
        for line in content.components(separatedBy: .newlines) {
            if let match = line.range(
                of: #"^([a-zA-Z_][a-zA-Z0-9_-]*):"#,
                options: .regularExpression
            ) {
                let target = String(line[match]).dropLast()
                if !target.hasPrefix(".") {
                    targets.append(String(target))
                }
            }
        }

        return targets.prefix(20).map { target in
            RunConfiguration(
                name: scopedName("make: \(target)", directory: directory, root: root),
                command: "make \(target)",
                workingDirectory: directory,
                type: inferConfigType(from: target),
                isAutoDetected: true
            )
        }
    }

    private func detectCargoCommands(in directory: String, root: String) -> [RunConfiguration] {
        guard fileManager.fileExists(atPath: (directory as NSString).appendingPathComponent("Cargo.toml")) else {
            return []
        }
        return [
            runConfig("cargo: run", command: "cargo run", directory: directory, root: root, type: .run),
            runConfig("cargo: test", command: "cargo test", directory: directory, root: root, type: .test),
            runConfig("cargo: build", command: "cargo build", directory: directory, root: root, type: .run)
        ]
    }

    private func detectSwiftCommands(in directory: String, root: String) -> [RunConfiguration] {
        guard fileManager.fileExists(atPath: (directory as NSString).appendingPathComponent("Package.swift")) else {
            return []
        }
        return [
            runConfig("swift: run", command: "swift run", directory: directory, root: root, type: .run),
            runConfig("swift: test", command: "swift test", directory: directory, root: root, type: .test),
            runConfig("swift: build", command: "swift build", directory: directory, root: root, type: .run)
        ]
    }

    private func detectGoCommands(in directory: String, root: String) -> [RunConfiguration] {
        guard fileManager.fileExists(atPath: (directory as NSString).appendingPathComponent("go.mod")) else {
            return []
        }
        return [
            runConfig("go: run", command: "go run .", directory: directory, root: root, type: .run),
            runConfig("go: test", command: "go test ./...", directory: directory, root: root, type: .test)
        ]
    }

    private func detectGradleCommands(in directory: String, root: String) -> [RunConfiguration] {
        let hasGradle = [
            "build.gradle",
            "build.gradle.kts",
            "settings.gradle",
            "settings.gradle.kts"
        ].contains { fileManager.fileExists(atPath: (directory as NSString).appendingPathComponent($0)) }
        guard hasGradle else { return [] }
        let gradle = fileManager.fileExists(atPath: (directory as NSString).appendingPathComponent("gradlew"))
            ? "./gradlew"
            : "gradle"
        return [
            runConfig("gradle: run", command: "\(gradle) run", directory: directory, root: root, type: .run),
            runConfig("gradle: test", command: "\(gradle) test", directory: directory, root: root, type: .test),
            runConfig("gradle: build", command: "\(gradle) build", directory: directory, root: root, type: .run)
        ]
    }

    private func detectEnvironmentProfileCommands(root: String) -> [RunConfiguration] {
        let profile = (try? RepoEnvironmentProfile.load(projectRoot: root, fileManager: fileManager))
            ?? EnvironmentPipeline.deriveProfile(projectRoot: root)
            ?? RepoEnvironmentProfile()
        let serviceConfigs = profile.serviceCommands.map {
            config(from: $0, root: root, type: .run)
        }
        let testConfigs = profile.testCommands.map {
            config(from: $0, root: root, type: .test)
        }
        return serviceConfigs + testConfigs
    }

    private func config(
        from command: RepoEnvironmentCommand,
        root: String,
        type: RunConfigType
    ) -> RunConfiguration {
        let directory = absoluteDirectory(command.workingDirectory, root: root)
        return RunConfiguration(
            name: scopedName(command.command, directory: directory, root: root),
            command: command.command,
            workingDirectory: directory,
            environmentVariables: command.environment,
            type: type,
            isAutoDetected: true
        )
    }

    private func runConfig(
        _ name: String,
        command: String,
        directory: String,
        root: String,
        type: RunConfigType
    ) -> RunConfiguration {
        RunConfiguration(
            name: scopedName(name, directory: directory, root: root),
            command: command,
            workingDirectory: directory,
            type: type,
            isAutoDetected: true
        )
    }

    private func scopedName(_ base: String, directory: String, root: String) -> String {
        let relative = relativePath(directory, root: root)
        guard relative != "." else { return base }
        return "\(relative): \(base)"
    }

    private func nodePackageManager(in directory: String) -> String {
        if fileManager.fileExists(atPath: (directory as NSString).appendingPathComponent("pnpm-lock.yaml")) {
            return "pnpm"
        }
        if fileManager.fileExists(atPath: (directory as NSString).appendingPathComponent("yarn.lock")) {
            return "yarn"
        }
        return "npm"
    }

    private func nodeScriptCommand(manager: String, script: String) -> String {
        switch manager {
        case "npm":
            if script == "start" { return "npm start" }
            if script == "test" { return "npm test" }
            return "npm run \(script)"
        default:
            return "\(manager) \(script)"
        }
    }

    private func inferConfigType(from name: String) -> RunConfigType {
        let lower = name.lowercased()
        if lower.contains("test") || lower.contains("lint") || lower.contains("check") {
            return .test
        }
        if lower.contains("debug") { return .debug }
        return .run
    }

    private func scriptSort(_ lhs: String, _ rhs: String) -> Bool {
        let left = scriptPriority(lhs)
        let right = scriptPriority(rhs)
        if left == right { return lhs < rhs }
        return left < right
    }

    private func scriptPriority(_ script: String) -> Int {
        switch script.lowercased() {
        case "dev": return 0
        case "start": return 1
        case "run": return 2
        case "serve": return 3
        case "test": return 4
        case "build": return 5
        default: return 20
        }
    }

    private func stableUnique(_ configs: [RunConfiguration], root: String) -> [RunConfiguration] {
        var seen: Set<String> = []
        return configs
            .sorted {
                let leftDirectory = $0.resolvedWorkingDirectory(projectRoot: root)
                let rightDirectory = $1.resolvedWorkingDirectory(projectRoot: root)
                if leftDirectory == rightDirectory {
                    return scriptPriority($0.name) < scriptPriority($1.name)
                }
                return leftDirectory < rightDirectory
            }
            .filter { config in
                let key = [
                    config.resolvedWorkingDirectory(projectRoot: root),
                    config.launchCommand,
                    config.type.rawValue
                ].joined(separator: "\u{0}")
                guard !seen.contains(key) else { return false }
                seen.insert(key)
                return true
            }
    }

    private func absoluteDirectory(_ directory: String, root: String) -> String {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "." else { return root }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return (expanded as NSString).standardizingPath
        }
        return ((root as NSString).appendingPathComponent(expanded) as NSString).standardizingPath
    }

    private func relativePath(_ path: String, root: String) -> String {
        let standardized = (path as NSString).standardizingPath
        guard standardized != root else { return "." }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard standardized.hasPrefix(prefix) else { return standardized }
        return String(standardized.dropFirst(prefix.count))
    }
}
