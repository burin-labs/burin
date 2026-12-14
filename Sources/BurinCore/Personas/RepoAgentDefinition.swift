//
//  RepoAgentDefinition.swift
//  BurinCore
//
//  Lightweight repo-checked-in agent definitions loaded from
//  `.burin/agents/*.md`. These are intentionally simpler than durable
//  PersonaManifest JSON files: Markdown frontmatter supplies picker metadata
//  and the body is injected as additional agent instructions for `mode/auto`.
//

import Foundation

public enum RepoAgentSource: String, Sendable, Codable {
    case burin
    case claude
    case github
}

public enum RepoAgentTier: String, Sendable, Codable, CaseIterable {
    case read
    case suggest
    case edit
    case delete

    var autonomy: PersonaAutonomy {
        switch self {
        case .read: return .read
        case .suggest: return .suggest
        case .edit: return .edit
        case .delete: return .delete
        }
    }
}

public enum RepoAgentIsolation: String, Sendable, Codable, CaseIterable {
    case workspace
    case subdirectory
    case none
}

public struct RepoAgentDefinition: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let description: String
    public let model: String?
    public let tools: [String]
    public let tier: RepoAgentTier
    public let memory: String?
    public let isolation: RepoAgentIsolation
    public let maxTurns: Int?
    public let body: String
    public let path: String
    public let scopeRoot: String
    public let source: RepoAgentSource

    public init(
        id: String,
        name: String,
        description: String,
        model: String?,
        tools: [String],
        tier: RepoAgentTier,
        memory: String?,
        isolation: RepoAgentIsolation,
        maxTurns: Int?,
        body: String,
        path: String,
        scopeRoot: String,
        source: RepoAgentSource
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.model = model
        self.tools = tools
        self.tier = tier
        self.memory = memory
        self.isolation = isolation
        self.maxTurns = maxTurns
        self.body = body
        self.path = path
        self.scopeRoot = scopeRoot
        self.source = source
    }

    public var relativeScopePath: String {
        let url = URL(fileURLWithPath: scopeRoot)
        return url.lastPathComponent.isEmpty ? "." : url.lastPathComponent
    }

    public func isScoped(to activePath: String?, projectRoot: String) -> Bool {
        let normalizedProject = URL(fileURLWithPath: projectRoot).standardizedFileURL.path
        let normalizedScope = URL(fileURLWithPath: scopeRoot).standardizedFileURL.path
        guard let activePath, !activePath.isEmpty else {
            return normalizedScope == normalizedProject
        }
        let normalizedActive = URL(fileURLWithPath: activePath).standardizedFileURL.path
        return normalizedActive == normalizedScope
            || normalizedActive.hasPrefix(normalizedScope.hasSuffix("/") ? normalizedScope : normalizedScope + "/")
    }

    public func asPersonaManifest() -> PersonaManifest {
        let payload = personaPayload()
        return PersonaManifest(
            id: id,
            name: name,
            description: description,
            version: "0.1.0",
            iconName: "person.crop.square.badge.gearshape",
            pipeline: "mode/auto",
            autonomy: tier.autonomy,
            sideEffect: tier.autonomy.privilegeRank >= PersonaAutonomy.edit.privilegeRank ? .repoLocal : .none,
            riskyCapabilities: [],
            triggers: [PersonaTrigger(kind: .manual, label: "Run from sidebar")],
            tools: tools,
            budgets: PersonaBudgets(maxTurns: maxTurns),
            modelPolicy: PersonaModelPolicy(preferred: model ?? "selected", allowOverride: model == nil),
            handoffs: [],
            contextPacks: [],
            evals: [],
            receipts: PersonaReceiptPolicy(required: false),
            fixtures: [
                PersonaFixture(
                    name: RepoAgentDefinition.fixtureName,
                    description: "Repo-local Markdown agent definition.",
                    payload: .dict(payload)
                )
            ],
            source: .repo
        )
    }

    public static let fixtureName = "__repo_agent_definition"

    private func personaPayload() -> [String: HarnValue] {
        var agent: [String: HarnValue] = [
            "id": .string(id),
            "name": .string(name),
            "description": .string(description),
            "instructions": .string(body),
            "path": .string(path),
            "scope_root": .string(scopeRoot),
            "source": .string(source.rawValue),
            "tier": .string(tier.rawValue),
            "isolation": .string(isolation.rawValue),
            "tools": .list(tools.map { .string($0) })
        ]
        if let memory, !memory.isEmpty {
            agent["memory"] = .string(memory)
        }
        if let maxTurns {
            agent["max_turns"] = .int(maxTurns)
        }

        var payload: [String: HarnValue] = ["repo_agent": .dict(agent)]
        if let model, !model.isEmpty {
            payload["selected_model"] = .string(model)
        }
        return payload
    }
}

public struct RepoAgentValidationIssue: Sendable, Equatable {
    public let path: String
    public let line: Int
    public let startCharacter: Int
    public let endCharacter: Int
    public let message: String

    public init(
        path: String,
        line: Int,
        startCharacter: Int,
        endCharacter: Int,
        message: String
    ) {
        self.path = path
        self.line = line
        self.startCharacter = startCharacter
        self.endCharacter = endCharacter
        self.message = message
    }
}

public struct RepoAgentCatalogSnapshot: Sendable, Equatable {
    public let definitions: [RepoAgentDefinition]
    public let validationIssues: [RepoAgentValidationIssue]

    public init(definitions: [RepoAgentDefinition], validationIssues: [RepoAgentValidationIssue]) {
        self.definitions = definitions
        self.validationIssues = validationIssues
    }
}

public struct RepoAgentImportResult: Sendable, Equatable {
    public let writtenPaths: [String]
    public let skippedPaths: [String]
    public let issues: [RepoAgentValidationIssue]
}

public final class RepoAgentCatalog: @unchecked Sendable {
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func load(
        projectRoot: String,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> RepoAgentCatalogSnapshot {
        let root = URL(fileURLWithPath: projectRoot).standardizedFileURL
        guard !root.path.isEmpty else {
            return RepoAgentCatalogSnapshot(definitions: [], validationIssues: [])
        }
        guard WorkspaceTrustStore.effectiveTrustLevel(
            projectRoot: root.path,
            explicitTrust: workspaceTrust
        ).allowsProjectCapabilities else {
            return RepoAgentCatalogSnapshot(definitions: [], validationIssues: [])
        }

        var definitions: [RepoAgentDefinition] = []
        var issues: [RepoAgentValidationIssue] = []
        for directory in agentDirectories(under: root) {
            let result = loadDirectory(directory, projectRoot: root)
            definitions.append(contentsOf: result.definitions)
            issues.append(contentsOf: result.validationIssues)
        }
        definitions.sort {
            if $0.scopeRoot != $1.scopeRoot { return $0.scopeRoot < $1.scopeRoot }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return RepoAgentCatalogSnapshot(definitions: definitions, validationIssues: issues)
    }

    @discardableResult
    public func importCompatibleAgents(projectRoot: String) -> RepoAgentImportResult {
        let root = URL(fileURLWithPath: projectRoot).standardizedFileURL
        var written: [String] = []
        var skipped: [String] = []
        var issues: [RepoAgentValidationIssue] = []

        for candidate in compatibleAgentDirectories(under: root) {
            guard let files = markdownFiles(in: candidate.url) else { continue }
            let targetDir = candidate.scopeRoot.appendingPathComponent(".burin/agents", isDirectory: true)
            for file in files {
                do {
                    let definition = try decodeFile(
                        file,
                        scopeRoot: candidate.scopeRoot,
                        projectRoot: root,
                        source: candidate.source
                    )
                    try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true)
                    let target = targetDir.appendingPathComponent(file.lastPathComponent)
                    if fileManager.fileExists(atPath: target.path) {
                        skipped.append(target.path)
                        continue
                    }
                    try renderBurinAgent(definition).write(to: target, atomically: true, encoding: .utf8)
                    written.append(target.path)
                } catch {
                    issues.append(issue(path: file.path, error: error))
                }
            }
        }

        return RepoAgentImportResult(writtenPaths: written.sorted(), skippedPaths: skipped.sorted(), issues: issues)
    }

    private func loadDirectory(_ directory: RepoAgentDirectory, projectRoot: URL) -> RepoAgentCatalogSnapshot {
        guard let files = markdownFiles(in: directory.url) else {
            return RepoAgentCatalogSnapshot(definitions: [], validationIssues: [])
        }
        var definitions: [RepoAgentDefinition] = []
        var issues: [RepoAgentValidationIssue] = []
        for file in files {
            do {
                definitions.append(try decodeFile(
                    file,
                    scopeRoot: directory.scopeRoot,
                    projectRoot: projectRoot,
                    source: directory.source
                ))
            } catch {
                issues.append(issue(path: file.path, error: error))
            }
        }
        return RepoAgentCatalogSnapshot(definitions: definitions, validationIssues: issues)
    }

    private func decodeFile(
        _ url: URL,
        scopeRoot: URL,
        projectRoot: URL,
        source: RepoAgentSource
    ) throws -> RepoAgentDefinition {
        let text = try String(contentsOf: url, encoding: .utf8)
        let (front, body) = try SkillFrontmatter.parse(text)
        guard let name = front["name"]?.stringValue?.trimmedNonEmpty else {
            throw SkillParseError.missingName
        }
        guard let description = front["description"]?.stringValue?.trimmedNonEmpty else {
            throw SkillParseError.invalidFrontmatter("missing required description")
        }
        let tier = try decodeTier(front["tier"])
        let isolation = try decodeIsolation(front["isolation"])
        let tools = try decodeTools(front["tools"])
        let maxTurns = try decodeMaxTurns(front["maxTurns"] ?? front["max_turns"])
        let idBase = stableIDBase(file: url, scopeRoot: scopeRoot, projectRoot: projectRoot)
        return RepoAgentDefinition(
            id: "repo-agent-\(Self.stableID(idBase))",
            name: name,
            description: description,
            model: front["model"]?.stringValue?.trimmedNonEmpty,
            tools: tools,
            tier: tier,
            memory: front["memory"]?.stringValue?.trimmedNonEmpty,
            isolation: isolation,
            maxTurns: maxTurns,
            body: body.trimmingCharacters(in: .whitespacesAndNewlines),
            path: url.standardizedFileURL.path,
            scopeRoot: scopeRoot.standardizedFileURL.path,
            source: source
        )
    }

    private func decodeTier(_ node: YAMLNode?) throws -> RepoAgentTier {
        guard let raw = node?.stringValue?.trimmedNonEmpty else { return .edit }
        guard let tier = RepoAgentTier(rawValue: raw.lowercased()) else {
            let allowed = RepoAgentTier.allCases.map(\.rawValue).joined(separator: ", ")
            throw SkillParseError.invalidFrontmatter("tier must be one of: \(allowed)")
        }
        return tier
    }

    private func decodeIsolation(_ node: YAMLNode?) throws -> RepoAgentIsolation {
        guard let raw = node?.stringValue?.trimmedNonEmpty else { return .workspace }
        guard let isolation = RepoAgentIsolation(rawValue: raw.lowercased()) else {
            let allowed = RepoAgentIsolation.allCases.map(\.rawValue).joined(separator: ", ")
            throw SkillParseError.invalidFrontmatter("isolation must be one of: \(allowed)")
        }
        return isolation
    }

    private func decodeTools(_ node: YAMLNode?) throws -> [String] {
        guard let node else { return [] }
        guard let tools = node.stringListValue else {
            throw SkillParseError.invalidFrontmatter("tools must be a list of strings")
        }
        return tools
    }

    private func decodeMaxTurns(_ node: YAMLNode?) throws -> Int? {
        guard let node else { return nil }
        guard let maxTurns = node.intValue, maxTurns > 0 else {
            throw SkillParseError.invalidFrontmatter("maxTurns must be a positive integer")
        }
        return maxTurns
    }

    private func agentDirectories(under root: URL) -> [RepoAgentDirectory] {
        var directories: [RepoAgentDirectory] = []

        func walk(_ directory: URL, depth: Int) {
            guard depth < 24 else { return }
            let burinAgents = directory.appendingPathComponent(".burin/agents", isDirectory: true)
            if fileManager.fileExists(atPath: burinAgents.path) {
                directories.append(RepoAgentDirectory(url: burinAgents, scopeRoot: directory, source: .burin))
            }

            guard let children = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsPackageDescendants]
            ) else { return }

            for child in children {
                guard child.isDirectory else { continue }
                let name = child.lastPathComponent
                if Self.skippedDirectoryNames.contains(name) { continue }
                if name.hasPrefix(".") { continue }
                walk(child, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return directories
    }

    private func compatibleAgentDirectories(under root: URL) -> [RepoAgentDirectory] {
        var directories: [RepoAgentDirectory] = []

        func walk(_ directory: URL, depth: Int) {
            guard depth < 24 else { return }
            for source in [RepoAgentSource.claude, RepoAgentSource.github] {
                let sourceDir = directory
                    .appendingPathComponent(".\(source.rawValue)", isDirectory: true)
                    .appendingPathComponent("agents", isDirectory: true)
                if fileManager.fileExists(atPath: sourceDir.path) {
                    directories.append(RepoAgentDirectory(url: sourceDir, scopeRoot: directory, source: source))
                }
            }

            guard let children = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsPackageDescendants]
            ) else { return }

            for child in children {
                guard child.isDirectory else { continue }
                let name = child.lastPathComponent
                if Self.skippedDirectoryNames.contains(name) { continue }
                if name.hasPrefix(".") { continue }
                walk(child, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return directories
    }

    private func markdownFiles(in directory: URL) -> [URL]? {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        return entries
            .filter { $0.pathExtension.lowercased() == "md" && $0.isRegularFile }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func issue(path: String, error: Error) -> RepoAgentValidationIssue {
        let message: String
        if let parse = error as? SkillParseError {
            switch parse {
            case .missingFrontmatter:
                message = "Agent definition must start with YAML frontmatter."
            case .missingName:
                message = "Agent frontmatter is missing required field 'name'."
            case .invalidFrontmatter(let detail):
                message = "Invalid agent frontmatter: \(detail)"
            }
        } else {
            message = error.localizedDescription
        }
        return RepoAgentValidationIssue(
            path: URL(fileURLWithPath: path).standardizedFileURL.path,
            line: 0,
            startCharacter: 0,
            endCharacter: 3,
            message: message
        )
    }

    private func renderBurinAgent(_ definition: RepoAgentDefinition) -> String {
        var lines = [
            "---",
            "name: \(Self.yamlScalar(definition.name))",
            "description: \(Self.yamlScalar(definition.description))"
        ]
        if let model = definition.model {
            lines.append("model: \(Self.yamlScalar(model))")
        }
        if !definition.tools.isEmpty {
            lines.append("tools: [\(definition.tools.map(Self.yamlScalar).joined(separator: ", "))]")
        }
        lines.append("tier: \(definition.tier.rawValue)")
        if let memory = definition.memory {
            lines.append("memory: \(Self.yamlScalar(memory))")
        }
        lines.append("isolation: \(definition.isolation.rawValue)")
        if let maxTurns = definition.maxTurns {
            lines.append("maxTurns: \(maxTurns)")
        }
        lines.append("---")
        lines.append("")
        lines.append(definition.body)
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    private static func yamlScalar(_ raw: String) -> String {
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func stableID(_ raw: String) -> String {
        let normalized = raw.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return normalized.isEmpty ? UUID().uuidString.lowercased() : normalized
    }

    private func stableIDBase(file: URL, scopeRoot: URL, projectRoot: URL) -> String {
        let scope = scopeRoot.standardizedFileURL.path
        let project = projectRoot.standardizedFileURL.path
        let prefix = project.hasSuffix("/") ? project : project + "/"
        let relativeScope = scope == project
            ? ""
            : (scope.hasPrefix(prefix) ? String(scope.dropFirst(prefix.count)) : scopeRoot.lastPathComponent)
        let fileName = file.deletingPathExtension().lastPathComponent
        return [relativeScope, fileName].filter { !$0.isEmpty }.joined(separator: "/")
    }

    private static let skippedDirectoryNames: Set<String> = [
        ".git", ".build", ".swiftpm", "node_modules", "dist", "build",
        "target", "DerivedData", "Pods", ".cache", ".next", ".turbo"
    ]
}

private struct RepoAgentDirectory {
    let url: URL
    let scopeRoot: URL
    let source: RepoAgentSource
}

private extension URL {
    var isDirectory: Bool {
        (try? resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    var isRegularFile: Bool {
        (try? resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
    }
}
