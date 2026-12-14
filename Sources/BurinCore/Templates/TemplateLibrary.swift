//
//  TemplateLibrary.swift
//  BurinCore
//
//  Compile-validated template library for deterministic file creation.
//  Stores reusable file templates and code snippets extracted from the
//  codebase during scan/enrichment. Templates are persisted in
//  .burin/templates/ (committed to repo) and available to all agents.
//

import Foundation

// MARK: - Template model

public struct Template: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public var label: String
    public var description: String
    public var category: String         // "unit-test", "class", "snippet", etc.
    public var language: String         // "go", "typescript", "swift", etc.
    public var scope: TemplateScope
    public var directory: String?       // Directory template was extracted from (nil = project-wide)
    public var sampleFile: String?      // Concrete sample file used to extract the template
    public var relatedPath: String?     // Related source path the template is best suited for
    public var fileName: String         // Filename in templates/files/
    public var placeholders: [String]   // ["testName", "body"]
    public var compilable: Bool         // Whether this template was compile-validated
    public var compiledAt: Date?        // When it was last validated

    public init(
        id: String, label: String, description: String,
        category: String, language: String, scope: TemplateScope,
        directory: String? = nil, sampleFile: String? = nil, relatedPath: String? = nil,
        fileName: String,
        placeholders: [String] = ["testName", "body"],
        compilable: Bool = false, compiledAt: Date? = nil
    ) {
        self.id = id
        self.label = label
        self.description = description
        self.category = category
        self.language = language
        self.scope = scope
        self.directory = directory
        self.sampleFile = sampleFile
        self.relatedPath = relatedPath
        self.fileName = fileName
        self.placeholders = placeholders
        self.compilable = compilable
        self.compiledAt = compiledAt
    }
}

public enum TemplateScope: String, Codable, Sendable, Equatable {
    case file       // Complete compilable file
    case snippet    // Partial pattern (function, block, etc.)
}

// MARK: - Manifest

public struct TemplateManifest: Codable, Sendable {
    public static let currentVersion = 4
    public static let manifestFileName = "manifest.json"
    public static let templatesDirName = "templates"
    public static let filesDirName = "files"

    public var version: Int
    public var templates: [Template]

    public init(version: Int = Self.currentVersion, templates: [Template] = []) {
        self.version = version
        self.templates = templates
    }
}

// MARK: - Template Library

public class TemplateLibrary {
    private let projectRoot: String
    public var manifest: TemplateManifest

    public init(projectRoot: String, manifest: TemplateManifest = TemplateManifest()) {
        self.projectRoot = projectRoot
        self.manifest = manifest
    }

    // MARK: - Query

    /// List all templates, optionally filtered by language and/or category.
    public func list(language: String? = nil, category: String? = nil) -> [Template] {
        manifest.templates.filter { tmpl in
            (language == nil || tmpl.language == language)
            && (category == nil || tmpl.category == category)
        }
    }

    /// Get a template and its content by ID.
    public func get(id: String) -> (template: Template, content: String)? {
        guard let tmpl = manifest.templates.first(where: { $0.id == id }) else { return nil }
        guard let content = readTemplateContent(tmpl) else { return nil }
        return (tmpl, content)
    }

    /// Get a template and its content by label (case-insensitive).
    public func get(byLabel label: String) -> (template: Template, content: String)? {
        let lower = label.lowercased()
        guard let tmpl = manifest.templates.first(where: {
            $0.label.lowercased() == lower
        }) else { return nil }
        guard let content = readTemplateContent(tmpl) else { return nil }
        return (tmpl, content)
    }

    /// Find the best matching template for a language, category, and directory.
    /// Resolution order is score-based: related source path, subject match,
    /// directory proximity, then project-wide/language-wide fallback.
    public func bestMatch(
        language: String,
        category: String,
        directory: String?,
        targetPath: String? = nil,
        sourcePath: String? = nil
    ) -> (template: Template, content: String)? {
        let candidates = manifest.templates.filter {
            $0.language == language && $0.category == category
        }
        guard !candidates.isEmpty else { return nil }

        let normalizedDirectory = Self.normalizeTemplatePath(directory)
        let normalizedTargetPath = Self.normalizeTemplatePath(targetPath)
        let normalizedSourcePath = Self.normalizeTemplatePath(sourcePath)
        let targetSubject = TemplateResolver.deriveTemplateSubject(
            from: targetPath ?? "",
            sourcePath: sourcePath
        )

        let ranked = candidates.sorted { lhs, rhs in
            let lhsScore = candidateScore(
                lhs,
                requestedDirectory: normalizedDirectory,
                targetPath: normalizedTargetPath,
                sourcePath: normalizedSourcePath,
                targetSubject: targetSubject
            )
            let rhsScore = candidateScore(
                rhs,
                requestedDirectory: normalizedDirectory,
                targetPath: normalizedTargetPath,
                sourcePath: normalizedSourcePath,
                targetSubject: targetSubject
            )
            if lhsScore != rhsScore {
                return lhsScore > rhsScore
            }
            let lhsDirLength = lhs.directory?.count ?? 0
            let rhsDirLength = rhs.directory?.count ?? 0
            if lhsDirLength != rhsDirLength {
                return lhsDirLength > rhsDirLength
            }
            return lhs.id < rhs.id
        }

        if let tmpl = ranked.first, let content = readTemplateContent(tmpl) {
            return (tmpl, content)
        }

        return nil
    }

    private func candidateScore(
        _ template: Template,
        requestedDirectory: String?,
        targetPath: String?,
        sourcePath: String?,
        targetSubject: String
    ) -> Int {
        var score = 0
        let templateDirectory = Self.normalizeTemplatePath(template.directory)
        let templateRelatedPath = Self.normalizeTemplatePath(template.relatedPath)

        if let sourcePath, let templateRelatedPath, templateRelatedPath == sourcePath {
            score += 400
        } else if let targetPath, let templateRelatedPath, templateRelatedPath == targetPath {
            score += 250
        }

        let sampleSubject = TemplateResolver.deriveTemplateSubject(
            from: template.sampleFile ?? template.relatedPath ?? "",
            sourcePath: template.relatedPath
        )
        if !targetSubject.isEmpty && sampleSubject == targetSubject {
            score += 120
        }

        if let requestedDirectory {
            if templateDirectory == requestedDirectory {
                score += 80
            } else if let templateDirectory, requestedDirectory.hasPrefix(templateDirectory + "/") {
                score += 50
            } else if templateDirectory == nil || templateDirectory == "." {
                score += 20
            }
        } else if templateDirectory == nil || templateDirectory == "." {
            score += 10
        }

        if template.compilable {
            score += 5
        }

        return score
    }

    private static func normalizeTemplatePath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let standardized = (path as NSString)
            .standardizingPath
            .replacingOccurrences(of: "\\", with: "/")
        if standardized == "." || standardized == "/" {
            return "."
        }
        return standardized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // MARK: - Mutation

    /// Add a new template to the library.
    public func add(template: Template, content: String) throws {
        guard !manifest.templates.contains(where: { $0.id == template.id }) else {
            throw TemplateError.duplicateId(template.id)
        }
        try writeTemplateContent(template, content: content)
        manifest.templates.append(template)
    }

    /// Update an existing template's metadata and/or content.
    public func update(
        id: String, label: String? = nil, description: String? = nil, content: String? = nil
    ) throws {
        guard let idx = manifest.templates.firstIndex(where: { $0.id == id }) else {
            throw TemplateError.notFound(id)
        }
        if let label { manifest.templates[idx].label = label }
        if let description { manifest.templates[idx].description = description }
        if let content { try writeTemplateContent(manifest.templates[idx], content: content) }
    }

    /// Delete a template and its file.
    public func delete(id: String) throws {
        guard let idx = manifest.templates.firstIndex(where: { $0.id == id }) else {
            throw TemplateError.notFound(id)
        }
        let tmpl = manifest.templates[idx]
        let filePath = templateFilePath(tmpl)
        try? FileManager.default.removeItem(atPath: filePath)
        manifest.templates.remove(at: idx)
    }

    // MARK: - Rendering

    /// Render a template by replacing {placeholder} tokens with values.
    public static func render(_ content: String, replacements: [String: String]) -> String {
        var result = content
        for (key, value) in replacements {
            result = result.replacingOccurrences(of: "{\(key)}", with: value)
        }
        return result
    }

    // MARK: - Persistence

    /// Save the manifest to .burin/templates/manifest.json.
    public func save() throws {
        let templatesDir = burinTemplatesDir()
        let filesDir = (templatesDir as NSString).appendingPathComponent(
            TemplateManifest.filesDirName
        )
        let fm = FileManager.default
        try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
        try fm.createDirectory(atPath: filesDir, withIntermediateDirectories: true)

        let manifestPath = (templatesDir as NSString).appendingPathComponent(
            TemplateManifest.manifestFileName
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try data.write(to: URL(fileURLWithPath: manifestPath), options: .atomic)

        Self.ensureBurinGitignore(projectRoot: projectRoot)
    }

    /// Create .burin/.gitignore if it doesn't exist.
    /// Ignores ephemeral/generated artifacts but keeps committed config and templates.
    static func ensureBurinGitignore(projectRoot: String) {
        try? BurinGitignoreManager.appendPatterns(projectRoot: projectRoot)
    }

    /// Load from .burin/templates/manifest.json if it exists.
    public static func load(from projectRoot: String) -> TemplateLibrary {
        let templatesDir = (projectRoot as NSString)
            .appendingPathComponent(".burin/\(TemplateManifest.templatesDirName)")
        let manifestPath = (templatesDir as NSString)
            .appendingPathComponent(TemplateManifest.manifestFileName)

        guard let data = FileManager.default.contents(atPath: manifestPath) else {
            return TemplateLibrary(projectRoot: projectRoot)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let manifest = try? decoder.decode(TemplateManifest.self, from: data) {
            return TemplateLibrary(projectRoot: projectRoot, manifest: manifest)
        }
        return TemplateLibrary(projectRoot: projectRoot)
    }

    // MARK: - File I/O helpers

    private func burinTemplatesDir() -> String {
        (projectRoot as NSString).appendingPathComponent(
            ".burin/\(TemplateManifest.templatesDirName)"
        )
    }

    private func templateFilePath(_ template: Template) -> String {
        let filesDir = (burinTemplatesDir() as NSString).appendingPathComponent(
            TemplateManifest.filesDirName
        )
        return (filesDir as NSString).appendingPathComponent(template.fileName)
    }

    private func readTemplateContent(_ template: Template) -> String? {
        let path = templateFilePath(template)
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    private func writeTemplateContent(_ template: Template, content: String) throws {
        let path = templateFilePath(template)
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true
        )
        try content.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

// MARK: - Errors

public enum TemplateError: Error, LocalizedError {
    case duplicateId(String)
    case notFound(String)
    case compilationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .duplicateId(let id): return "Template '\(id)' already exists"
        case .notFound(let id): return "Template '\(id)' not found"
        case .compilationFailed(let err): return "Template compilation failed: \(err)"
        }
    }
}
