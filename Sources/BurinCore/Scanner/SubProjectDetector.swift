//
//  SubProjectDetector.swift
//  BurinCore
//
//  Detects sub-projects within a directory by scanning for language-specific
//  project markers (package.json, Cargo.toml, go.mod, etc.). Scans up to 2
//  levels deep and skips known non-project directories.
//

import Foundation

/// A detected sub-project within a larger repository.
public struct SubProject: Equatable, Codable, Sendable {
    /// Absolute path to the sub-project root directory.
    public let path: String

    /// Human-readable name (derived from directory name or project manifest).
    public let name: String

    /// Primary language of the sub-project.
    public let language: String

    /// The project marker file that identified this sub-project (e.g. "package.json").
    public let projectMarker: String

    /// Dependency identifiers declared in this sub-project's package manifests.
    /// Populated by the Harn scanner; empty for results from the local
    /// `SubProjectDetector`, which only resolves topology.
    public var dependencies: [String]

    public init(
        path: String, name: String, language: String, projectMarker: String,
        dependencies: [String] = []
    ) {
        self.path = path
        self.name = name
        self.language = language
        self.projectMarker = projectMarker
        self.dependencies = dependencies
    }
}

/// Describes a project marker file and its associated language.
struct ProjectMarkerDefinition {
    let fileName: String
    let language: String
}

/// Scans a directory tree (up to 2 levels) for sub-project markers.
public class SubProjectDetector {

    /// Directories that are never sub-projects (build artifacts, dependencies, caches).
    /// Note: hidden directories (dot-prefixed) are already skipped by the scanner,
    /// so this set only needs non-hidden exclusions.
    public static let excludedDirs: Set<String> = [
        "node_modules", "dist", "build", "__pycache__", "venv", "target",
        "Pods", "DerivedData", "vendor", "coverage", "egg-info"
    ]

    /// Project marker files and their associated languages.
    static let markers: [ProjectMarkerDefinition] = [
        ProjectMarkerDefinition(fileName: "package.json", language: "typescript"),
        ProjectMarkerDefinition(fileName: "Cargo.toml", language: "rust"),
        ProjectMarkerDefinition(fileName: "go.mod", language: "go"),
        ProjectMarkerDefinition(fileName: "Package.swift", language: "swift"),
        ProjectMarkerDefinition(fileName: "pyproject.toml", language: "python"),
        ProjectMarkerDefinition(fileName: "setup.py", language: "python"),
        ProjectMarkerDefinition(fileName: "build.gradle.kts", language: "java"),
        ProjectMarkerDefinition(fileName: "pom.xml", language: "java"),
        ProjectMarkerDefinition(fileName: "CMakeLists.txt", language: "c"),
        ProjectMarkerDefinition(fileName: "Gemfile", language: "ruby"),
        ProjectMarkerDefinition(fileName: "composer.json", language: "php"),
        ProjectMarkerDefinition(fileName: "pubspec.yaml", language: "dart"),
        ProjectMarkerDefinition(fileName: "build.sbt", language: "scala")
    ]

    private let fm = FileManager.default

    public init() {}

    // MARK: - Public API

    /// Detect sub-projects under `root`, scanning up to `maxDepth` levels deep.
    /// Returns sub-projects sorted by path. The root directory itself is included
    /// if it contains a project marker.
    public func detect(root: String, maxDepth: Int = 2) -> [SubProject] {
        let resolvedRoot = (root as NSString).standardizingPath
        var results: [SubProject] = []
        scanDirectory(resolvedRoot, root: resolvedRoot, depth: 0, maxDepth: maxDepth, results: &results)
        return results.sorted { $0.path < $1.path }
    }

    // MARK: - Private

    private func scanDirectory(
        _ dir: String,
        root: String,
        depth: Int,
        maxDepth: Int,
        results: inout [SubProject]
    ) {
        // Check for project markers in this directory
        for marker in Self.markers {
            let markerPath = (dir as NSString).appendingPathComponent(marker.fileName)
            if fm.fileExists(atPath: markerPath) {
                let name = extractProjectName(dir: dir, markerPath: markerPath, marker: marker)
                let project = SubProject(
                    path: dir,
                    name: name,
                    language: marker.language,
                    projectMarker: marker.fileName
                )
                // Avoid duplicate paths (e.g. pyproject.toml + setup.py in same dir)
                if !results.contains(where: { $0.path == dir }) {
                    results.append(project)
                }
            }
        }

        // Stop recursing if we've hit the depth limit
        guard depth < maxDepth else { return }

        // Scan child directories
        guard let children = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for child in children {
            // Skip hidden directories and known non-project directories
            if child.hasPrefix(".") || Self.excludedDirs.contains(child) {
                continue
            }
            let childPath = (dir as NSString).appendingPathComponent(child)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: childPath, isDirectory: &isDir), isDir.boolValue {
                scanDirectory(childPath, root: root, depth: depth + 1, maxDepth: maxDepth, results: &results)
            }
        }
    }

    /// Extract a human-readable project name from the marker file or directory name.
    private func extractProjectName(dir: String, markerPath: String, marker: ProjectMarkerDefinition) -> String {
        let dirName = (dir as NSString).lastPathComponent

        // Try to extract name from JSON-based manifests
        if marker.fileName == "package.json" || marker.fileName == "composer.json" {
            if let name = extractJSONName(atPath: markerPath) { return name }
        }

        // Language-specific manifest extraction
        if let name = extractManifestName(markerPath: markerPath, marker: marker) {
            return name
        }

        return dirName
    }

    private func extractJSONName(atPath path: String) -> String? {
        guard let data = fm.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = json["name"] as? String, !name.isEmpty else { return nil }
        return name
    }

    private func extractManifestName(markerPath: String, marker: ProjectMarkerDefinition) -> String? {
        guard let content = try? String(contentsOfFile: markerPath, encoding: .utf8) else { return nil }

        switch marker.fileName {
        case "Cargo.toml":
            return extractTomlValue(content: content, key: "name")
        case "pubspec.yaml":
            return extractYAMLValue(content: content, key: "name")
        case "build.sbt":
            return extractSbtName(content: content)
        case "go.mod":
            return extractGoModule(content: content)
        default:
            return nil
        }
    }

    private func extractYAMLValue(content: String, key: String) -> String? {
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("\(key):") {
                let value = String(trimmed.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private func extractSbtName(content: String) -> String? {
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("name :=") || trimmed.hasPrefix("name:=") else { continue }
            var value = String(trimmed.drop(while: { $0 != "\"" }))
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            value = value.trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return nil
    }

    private func extractGoModule(content: String) -> String? {
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("module ") {
                let modulePath = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                if !modulePath.isEmpty { return modulePath }
            }
        }
        return nil
    }

    /// Simple TOML value extraction for `name = "value"` under `[package]`.
    private func extractTomlValue(content: String, key: String) -> String? {
        let lines = content.components(separatedBy: .newlines)
        var inPackageSection = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                inPackageSection = trimmed == "[package]"
                continue
            }
            if inPackageSection,
               trimmed.hasPrefix("\(key) ") || trimmed.hasPrefix("\(key)=") {
                if let eqIdx = trimmed.firstIndex(of: "=") {
                    var value = String(trimmed[trimmed.index(after: eqIdx)...])
                        .trimmingCharacters(in: .whitespaces)
                    // Strip quotes
                    if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                        value = String(value.dropFirst().dropLast())
                    }
                    return value
                }
            }
        }
        return nil
    }
}
