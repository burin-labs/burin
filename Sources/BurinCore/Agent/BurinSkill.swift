//
//  BurinSkill.swift
//  BurinCore
//
//  User-invocable skills backed by SKILL.md files. A single type serves
//  every consumer in the IDE — the project-creation wizard reads bundled
//  scaffolding skills from the app Resources, the slash-command
//  autocomplete reads user-authored skills from `.burin/skills/`,
//  `.agents/skills/`, OpenCode, Claude Code, and their user-global
//  equivalents.
//
//  Format matches Anthropic / Claude Code Agent Skills: YAML frontmatter
//  delimited by `---`, followed by a Markdown body. Harn's own SKILL.md
//  loader consumes the same directory layout for skills it surfaces to
//  the agent — see Harn docs/src/skills.md for the authoritative spec.
//
//  Not to be confused with `ContextDigest` (in ContextDigest.swift), a
//  per-directory context digest baked by `ContextDigestGenerator` and
//  stored under `.burin/context-digests/` — different data, different
//  path, different consumer.
//

import Foundation
import Yams

// MARK: - Value types

public enum SkillCategory: String, CaseIterable, Sendable {
    case web = "Web"
    case mobile = "Mobile"
    case cli = "CLI"
    case library = "Library"
    case fullStack = "Full-stack"
    case blank = "Blank"
    case command = "Command"

    public var displayOrder: Int {
        switch self {
        case .web: return 0
        case .fullStack: return 1
        case .mobile: return 2
        case .cli: return 3
        case .library: return 4
        case .blank: return 5
        case .command: return 6
        }
    }
}

public struct SkillPrerequisite: Equatable, Hashable, Sendable {
    public let name: String
    public let checkCommand: String
    public let versionRegex: String?
    public let minVersion: String?
    public let installHint: String?
    public let installCommand: String?
    public let docsURL: String?
    public let optional: Bool

    public init(
        name: String,
        checkCommand: String,
        versionRegex: String? = nil,
        minVersion: String? = nil,
        installHint: String? = nil,
        installCommand: String? = nil,
        docsURL: String? = nil,
        optional: Bool = false
    ) {
        self.name = name
        self.checkCommand = checkCommand
        self.versionRegex = versionRegex
        self.minVersion = minVersion
        self.installHint = installHint
        self.installCommand = installCommand
        self.docsURL = docsURL
        self.optional = optional
    }
}

public struct SkillVersionCheck: Equatable, Sendable {
    public let package: String
    public let registry: String
    public let lastKnownVersion: String
    public let lastUpdated: String
}

/// A skill discovered from a SKILL.md file.
///
/// The `name`, `description`, `whenToUse`, `allowedTools`, `paths`, MCP binding,
/// `disableModelInvocation`, and `userInvocable` fields mirror Harn's
/// recognized frontmatter. The rest are Burin-specific extensions that
/// Harn accepts as unknown fields (warnings under `harn doctor`) but
/// the IDE consumes for wizard UI (icons, category grouping, etc.).
public struct BurinSkill: Identifiable, Sendable, Equatable {
    public let name: String                // Stable kebab-case ID
    public let description: String
    public let whenToUse: String?
    public let body: String                // Markdown body, post-frontmatter
    public let license: String?
    public let compatibility: [String]
    public let metadata: [String: JSONValue]
    public let allowedTools: [String]
    public let paths: [String]
    public let mcp: [String]
    public let requiresMCP: [String]
    public let disableModelInvocation: Bool
    public let userInvocable: Bool

    public let category: SkillCategory
    public let icon: String
    public let estimatedMinutes: Int
    public let tags: [String]
    public let suggestedOpenFile: String?
    public let prerequisites: [SkillPrerequisite]
    public let versionCheck: SkillVersionCheck?

    /// Absolute path to the directory containing this SKILL.md (for
    /// resolving `scripts/setup.sh` and the Harn `${HARN_SKILL_DIR}`
    /// substitution at render time).
    public let skillDirectory: URL?

    public var id: String { name }

    /// Resolve `{{projectName}}` / `{{parentDirectory}}` / `{{projectPath}}`
    /// placeholders and return both the resolved suggested-open-file and
    /// the full project path.
    public func resolvePlaceholders(projectName: String, parentDirectory: String) -> (suggestedOpenFile: String?, projectPath: String) {
        let projectPath = (parentDirectory as NSString).appendingPathComponent(projectName)
        let resolved = suggestedOpenFile.map { template in
            template
                .replacingOccurrences(of: "{{projectName}}", with: projectName)
                .replacingOccurrences(of: "{{parentDirectory}}", with: parentDirectory)
                .replacingOccurrences(of: "{{projectPath}}", with: projectPath)
        }
        return (resolved, projectPath)
    }

    /// Absolute path to `scripts/setup.sh` if it exists.
    public var setupScriptPath: String? {
        guard let dir = skillDirectory else { return nil }
        let path = dir.appendingPathComponent("scripts/setup.sh").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// Absolute path to `scripts/post-setup.sh` if it exists.
    public var postSetupScriptPath: String? {
        guard let dir = skillDirectory else { return nil }
        let path = dir.appendingPathComponent("scripts/post-setup.sh").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }
}

extension BurinSkill {
    init(_ entry: SkillCatalogEntry) {
        let front = entry.frontmatter
        let categoryName = front["category"]?.stringValue ?? "Command"
        let prerequisites = (front["prerequisites"]?.arrayValue ?? []).compactMap { node -> SkillPrerequisite? in
            guard let fields = node.objectValue, let name = fields["name"]?.stringValue else { return nil }
            return SkillPrerequisite(
                name: name, checkCommand: fields["check-command"]?.stringValue ?? "",
                versionRegex: fields["version-regex"]?.stringValue,
                minVersion: fields["min-version"]?.stringValue,
                installHint: fields["install-hint"]?.stringValue,
                installCommand: fields["install-command"]?.stringValue,
                docsURL: fields["docs-url"]?.stringValue,
                optional: fields["optional"]?.boolValue ?? false
            )
        }
        let versionCheck = front["version-check"]?.objectValue.flatMap { fields -> SkillVersionCheck? in
            guard let package = fields["package"]?.stringValue,
                  let registry = fields["registry"]?.stringValue,
                  let version = fields["last-known-version"]?.stringValue,
                  let updated = fields["last-updated"]?.stringValue else { return nil }
            return SkillVersionCheck(package: package, registry: registry, lastKnownVersion: version, lastUpdated: updated)
        }
        self.init(
            name: entry.name, description: entry.description, whenToUse: entry.whenToUse,
            body: entry.body, license: entry.license, compatibility: entry.compatibility,
            metadata: entry.metadata, allowedTools: entry.allowedTools, paths: entry.paths,
            mcp: entry.mcp, requiresMCP: entry.requiresMCP,
            disableModelInvocation: entry.disableModelInvocation, userInvocable: entry.userInvocable,
            category: SkillCategory(rawValue: categoryName)
                ?? (categoryName.caseInsensitiveCompare("command") == .orderedSame ? .command : .library),
            icon: front["icon"]?.stringValue ?? "sparkles",
            estimatedMinutes: front["estimated-minutes"]?.int64Value.flatMap(Int.init(exactly:)) ?? 2,
            tags: front["tags"]?.stringArray ?? [],
            suggestedOpenFile: front["suggested-open-file"]?.stringValue,
            prerequisites: prerequisites, versionCheck: versionCheck,
            skillDirectory: entry.absolutePath.deletingLastPathComponent()
        )
    }
}

// MARK: - YAML frontmatter

public enum SkillParseError: Error, Equatable {
    case missingFrontmatter
    case invalidFrontmatter(String)
    case missingName
}

typealias YAMLNode = Yams.Node

extension YAMLNode {
    var stringValue: String? { string }
    var boolValue: Bool? { bool }
    var intValue: Int? { int }
    var listValue: [YAMLNode]? { sequence.map(Array.init) }
    var mappingValue: [String: YAMLNode]? {
        guard let mapping else { return nil }
        var result: [String: YAMLNode] = [:]
        for pair in mapping {
            guard let key = pair.key.string, result[key] == nil else { return nil }
            result[key] = pair.value
        }
        return result
    }
    var stringListValue: [String]? { listValue?.compactMap { $0.stringValue } }
    var scalarOrStringListValue: [String]? {
        if let list = stringListValue {
            return list
        }
        if let value = stringValue, !value.isEmpty {
            return [value]
        }
        return nil
    }

    var jsonValue: JSONValue {
        if null != nil {
            return .null
        }
        if let mapping = mappingValue {
            return .object(mapping.mapValues { $0.jsonValue })
        }
        if let list = listValue {
            return .array(list.map(\.jsonValue))
        }
        if let bool = boolValue {
            return .bool(bool)
        }
        if let int = intValue {
            return .number(Double(int))
        }
        if let double = float {
            return .number(double)
        }
        return .string(stringValue ?? "")
    }
}

enum SkillFrontmatter {
    static func parse(_ source: String) throws -> (front: [String: YAMLNode], body: String) {
        guard source.hasPrefix("---\n") || source.hasPrefix("---\r\n") else {
            throw SkillParseError.missingFrontmatter
        }
        let withoutOpening = String(source.dropFirst(source.hasPrefix("---\r\n") ? 5 : 4))
        guard let endRange = withoutOpening.range(of: "\n---\n") ?? withoutOpening.range(of: "\n---\r\n") else {
            throw SkillParseError.invalidFrontmatter("missing closing `---`")
        }
        let frontText = String(withoutOpening[..<endRange.lowerBound])
        let body = String(withoutOpening[endRange.upperBound...])
        let root: YAMLNode
        do {
            guard let parsed = try Yams.compose(yaml: frontText) else {
                throw SkillParseError.invalidFrontmatter("frontmatter is empty")
            }
            root = parsed
        } catch let error as SkillParseError {
            throw error
        } catch {
            throw SkillParseError.invalidFrontmatter(String(describing: error))
        }
        guard let front = root.mappingValue else {
            throw SkillParseError.invalidFrontmatter("frontmatter must be a mapping with unique string keys")
        }
        return (front, body)
    }
}

// MARK: - Catalog

/// Read-through catalog of skills resolved from bundled, user-global, and
/// project-local SKILL.md roots. Project-local roots are loaded only when the
/// workspace is trusted. Precedence matches the Rust TUI host: project roots
/// shadow user roots, which shadow bundled roots; within a tier, the first
/// scanned source wins for a given `name`.
public final class SkillCatalog: @unchecked Sendable {
    public static let shared = SkillCatalog()

    private let lock = NSLock()
    private var cached: [BurinSkill] = []
    private let service: SkillCatalogService?

    init(service: SkillCatalogService? = nil) { self.service = service }

    /// Re-scan bundle + global + project skill directories. Safe to call
    /// repeatedly; each call rebuilds from disk.
    public func refresh(
        bundle: Bundle? = nil,
        projectRoot: String? = nil,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }

        cached = resolvedSkills(
            bundle: bundle,
            projectRoot: projectRoot,
            workspaceTrust: workspaceTrust,
            includeBody: true
        )
    }

    /// Return a freshly scanned catalog without replacing the shared cache.
    /// Use this for diagnostic paths that need metadata only; the full cached
    /// catalog remains available for explicit skill loading and display.
    public func snapshot(
        bundle: Bundle? = nil,
        projectRoot: String? = nil,
        workspaceTrust: WorkspaceTrustLevel? = nil,
        includeBody: Bool = true
    ) -> [BurinSkill] {
        resolvedSkills(
            bundle: bundle,
            projectRoot: projectRoot,
            workspaceTrust: workspaceTrust,
            includeBody: includeBody
        )
    }

    private func resolvedSkills(
        bundle: Bundle?,
        projectRoot: String?,
        workspaceTrust: WorkspaceTrustLevel?,
        includeBody: Bool
    ) -> [BurinSkill] {
        let sourceBundle = bundle ?? BurinCoreResources.bundle
        let discovery = service ?? SkillCatalogService(
            projectRoot: { URL(fileURLWithPath: projectRoot ?? FileManager.default.currentDirectoryPath) },
            userHome: { URL(fileURLWithPath: BurinPlatformPaths.homeDirectory, isDirectory: true) },
            bundledRoot: { sourceBundle.url(forResource: "skills", withExtension: nil) }
        )
        let trustLevel = projectRoot.map {
            WorkspaceTrustStore.effectiveTrustLevel(projectRoot: $0, explicitTrust: workspaceTrust)
        } ?? .untrusted
        return discovery.skills(
            includeBody: includeBody,
            includeProjectSources: projectRoot?.isEmpty == false && trustLevel.allowsProjectCapabilities
        ).sorted {
            if $0.category.displayOrder != $1.category.displayOrder {
                return $0.category.displayOrder < $1.category.displayOrder
            }
            return $0.name < $1.name
        }
    }

    public func all() -> [BurinSkill] {
        lock.lock(); defer { lock.unlock() }
        return cached
    }

    public func projectSkills() -> [BurinSkill] {
        all().filter { $0.category != .command }
    }

    public func projectSkills(forCategory category: SkillCategory) -> [BurinSkill] {
        all().filter { $0.category == category }
    }

    public func commandSkills() -> [BurinSkill] {
        all().filter { $0.category == .command }
    }

    public func skill(named name: String) -> BurinSkill? {
        all().first { $0.name == name }
    }

    public func search(query: String) -> [BurinSkill] {
        let q = query.lowercased()
        guard !q.isEmpty else { return all() }
        return all().filter { s in
            s.name.lowercased().contains(q) ||
            s.description.lowercased().contains(q) ||
            s.tags.contains { $0.lowercased().contains(q) }
        }
    }

}
