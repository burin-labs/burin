//
//  HarnSkillsCLI.swift
//  BurinCore
//
//  Swift wrapper around the bundled `harn skill` CLI (v0.8.152+).
//  Two complementary surfaces:
//
//  - `canonicalList()` / `canonicalGet(...)` shell out to
//    `harn skill list --json` and `harn skill get <name> --full --json`.
//    These return the **embedded canonical Harn skill corpus** the Harn
//    binary ships with. This is the source of truth for Harn-runtime
//    guidance; the IDE/TUI skill browser consumes it instead of any
//    vendored copies.
//
//  - `resolved(...)` / `inspect(...)` / `install(...)` shell out to
//    the FS-layered surface (`harn skill resolved`, `harn skill
//    inspect`, `harn skill install`). This is the layered resolver
//    — bundle, manifest, package, global, project, install cache —
//    that the agent loop actually consults at prompt time.
//
//  `HarnSkillsCLI` is intentionally thin: it parses the
//  `JsonEnvelope` / NDJSON output from each subcommand and surfaces
//  it as plain Swift types. It does NOT replace `SkillCatalog`,
//  which reads the SKILL.md files Burin itself bundles plus the
//  user's `~/.burin/skills/` layer for user-invocable scaffolding
//  skills.
//

import Foundation

public struct HarnSkillInfo: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { origin }
    public let skillID: String
    public let description: String
    public let whenToUse: String?
    public let layer: String
    public let origin: String
    public let shadowed: Bool

    public init(
        skillID: String,
        description: String,
        whenToUse: String?,
        layer: String,
        origin: String,
        shadowed: Bool
    ) {
        self.skillID = skillID
        self.description = description
        self.whenToUse = whenToUse
        self.layer = layer
        self.origin = origin
        self.shadowed = shadowed
    }
}

public struct HarnSkillInspection: Sendable, Equatable {
    public let skillID: String
    public let name: String
    public let short: String
    public let description: String
    public let whenToUse: String?
    public let layer: String
    public let namespace: String?
    public let skillDirectory: String?
    public let allowedTools: [String]
    public let paths: [String]
    public let model: String?
    public let effort: String?
    public let shell: String?
    public let agent: String?
    public let context: String?
    public let userInvocable: Bool
    public let disableModelInvocation: Bool
    public let unknownFields: [String]
    public let body: String
    public let skillPath: String?
    public let version: String?
    public let trustedSigners: [String]
    public let frontmatterJSON: String
}

public struct HarnSkillVerification: Sendable, Equatable {
    public let isVerified: Bool
    public let output: String

    public init(isVerified: Bool, output: String) {
        self.isVerified = isVerified
        self.output = output
    }
}

/// One entry from `harn skill list --json` — the embedded
/// canonical corpus. Frontmatter-only, no body, for the cheap list
/// surface; pair with ``HarnCanonicalSkill`` (via
/// ``HarnSkillsCLI/canonicalGet(name:full:)``) when the full
/// SKILL.md body is needed.
public struct HarnCanonicalSkillSummary: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    public let short: String
    public let description: String
    public let whenToUse: String?

    public init(
        name: String,
        short: String,
        description: String,
        whenToUse: String?
    ) {
        self.name = name
        self.short = short
        self.description = description
        self.whenToUse = whenToUse
    }
}

/// One full canonical skill record from
/// `harn skill get <name> --full --json` — frontmatter plus the
/// SKILL.md body.
public struct HarnCanonicalSkill: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    public let short: String
    public let description: String
    public let whenToUse: String?
    public let body: String?

    public init(
        name: String,
        short: String,
        description: String,
        whenToUse: String?,
        body: String?
    ) {
        self.name = name
        self.short = short
        self.description = description
        self.whenToUse = whenToUse
        self.body = body
    }
}

public struct HarnTrustedSignerImportResult: Sendable, Equatable {
    public let fingerprint: String
    public let path: String

    public init(fingerprint: String, path: String) {
        self.fingerprint = fingerprint
        self.path = path
    }
}

public enum HarnSkillsCLIError: Error, LocalizedError {
    case binaryNotFound
    case nonZeroExit(code: Int32, stderr: String)
    case decodeFailed(String)
    case invalidOutput(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Harn binary not found — run scripts/fetch-harn.sh to install the bundled runtime."
        case .nonZeroExit(let code, let stderr):
            return "harn exited \(code): \(stderr.prefix(400))"
        case .decodeFailed(let line):
            return "Failed to decode harn skill JSON line: \(line.prefix(200))"
        case .invalidOutput(let output):
            return "Unexpected harn output: \(output.prefix(200))"
        }
    }
}

public final class HarnSkillsCLI: Sendable {
    public static let shared = HarnSkillsCLI()

    private init() {}

    /// Resolve the bundled / user / project skill list via
    /// `harn skill resolved --json`. `projectRoot` and
    /// `bundledSkillsDir` are surfaced as `--from` + `--skill-dir` so
    /// the command picks up the IDE's own bundled scaffolders even
    /// when invoked from outside a project directory.
    /// `includeShadowed: true` adds the `--all` flag to see
    /// lower-priority layers that would otherwise be hidden by
    /// overrides.
    ///
    /// This is the FS-layered surface; for the canonical Harn skill
    /// corpus embedded in the binary, use ``canonicalList()`` /
    /// ``canonicalGet(name:full:)`` instead.
    public func resolved(
        projectRoot: String?,
        bundledSkillsDir: String? = nil,
        includeShadowed: Bool = false
    ) throws -> [HarnSkillInfo] {
        var arguments: [String] = ["skill", "resolved", "--json"]
        if let projectRoot, !projectRoot.isEmpty {
            arguments.append(contentsOf: ["--from", projectRoot])
        }
        if let bundledSkillsDir, !bundledSkillsDir.isEmpty {
            arguments.append(contentsOf: ["--skill-dir", bundledSkillsDir])
        }
        if includeShadowed {
            arguments.append("--all")
        }
        let output = try run(arguments: arguments)
        return try Self.decodeListOutput(output)
    }

    /// List the embedded canonical Harn skill corpus via
    /// `harn skill list --json`. Returns the canonical skills bundled
    /// with the Harn binary — the source of truth for Harn-runtime
    /// guidance the IDE/TUI skill browser surfaces and that embedded
    /// agents fetch via `harn skill get`.
    public func canonicalList() throws -> [HarnCanonicalSkillSummary] {
        let output = try run(arguments: ["skill", "list", "--json"])
        return try Self.decodeCanonicalListOutput(output)
    }

    /// Fetch one canonical Harn skill via
    /// `harn skill get <name> --full --json`. Returns frontmatter
    /// (name/short/description/when_to_use) plus the full SKILL.md
    /// body when `full: true`.
    public func canonicalGet(name: String, full: Bool = true) throws -> HarnCanonicalSkill {
        var arguments: [String] = ["skill", "get", name, "--json"]
        if full {
            arguments.append("--full")
        }
        let output = try run(arguments: arguments)
        return try Self.decodeCanonicalGetOutput(output, requestedName: name)
    }

    public static func decodeCanonicalListOutput(_ output: String) throws -> [HarnCanonicalSkillSummary] {
        do {
            let payload = try HarnJsonEnvelopeDecoder.decode(
                CanonicalListPayload.self,
                from: output
            )
            return payload.skills.map { entry in
                HarnCanonicalSkillSummary(
                    name: entry.name,
                    short: entry.short,
                    description: entry.description,
                    whenToUse: entry.when_to_use
                )
            }
        } catch HarnJsonEnvelopeDecodingError.envelopeError(_, let message) {
            throw HarnSkillsCLIError.invalidOutput(message ?? output)
        } catch HarnJsonEnvelopeDecodingError.missingData {
            // `ok: true` with no `data` field is degenerate — treat as
            // an empty list rather than a hard failure.
            return []
        } catch HarnJsonEnvelopeDecodingError.notJSON {
            throw HarnSkillsCLIError.invalidOutput(output)
        } catch {
            throw HarnSkillsCLIError.decodeFailed(output)
        }
    }

    public static func decodeCanonicalGetOutput(
        _ output: String,
        requestedName: String
    ) throws -> HarnCanonicalSkill {
        do {
            let entry = try HarnJsonEnvelopeDecoder.decode(
                CanonicalGetPayload.self,
                from: output
            )
            return HarnCanonicalSkill(
                name: entry.name,
                short: entry.short,
                description: entry.description,
                whenToUse: entry.when_to_use,
                body: entry.body
            )
        } catch HarnJsonEnvelopeDecodingError.envelopeError(_, let message) {
            throw HarnSkillsCLIError.invalidOutput(
                message ?? "no skill named `\(requestedName)`"
            )
        } catch HarnJsonEnvelopeDecodingError.missingData {
            throw HarnSkillsCLIError.invalidOutput(
                "no skill named `\(requestedName)`"
            )
        } catch HarnJsonEnvelopeDecodingError.notJSON {
            throw HarnSkillsCLIError.invalidOutput(output)
        } catch {
            throw HarnSkillsCLIError.decodeFailed(output)
        }
    }

    public static func decodeListOutput(_ output: String) throws -> [HarnSkillInfo] {
        var out: [HarnSkillInfo] = []
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let data = line.data(using: .utf8) else { continue }
            do {
                let entry = try JSONDecoder().decode(RawEntry.self, from: data)
                out.append(HarnSkillInfo(
                    skillID: entry.id,
                    description: entry.description ?? "",
                    whenToUse: entry.when_to_use,
                    layer: entry.layer ?? "",
                    origin: entry.origin ?? "",
                    shadowed: entry.shadowed ?? false
                ))
            } catch {
                throw HarnSkillsCLIError.decodeFailed(line)
            }
        }
        return out
    }

    /// Install a skill bundle into `.harn/skills-cache/` so the layered
    /// resolver picks it up. `spec` is a git URL, `owner/repo`, or a
    /// local filesystem path — see `harn skill install --help`.
    public func install(
        spec: String,
        name: String? = nil,
        tag: String? = nil,
        namespace: String? = nil,
        projectRoot: String? = nil
    ) throws -> String {
        var arguments: [String] = ["skill", "install", spec]
        if let name, !name.isEmpty {
            arguments.append(contentsOf: ["--name", name])
        }
        if let tag, !tag.isEmpty {
            arguments.append(contentsOf: ["--tag", tag])
        }
        if let namespace, !namespace.isEmpty {
            arguments.append(contentsOf: ["--namespace", namespace])
        }
        return try run(arguments: arguments, cwd: projectRoot)
    }

    public func inspect(
        skillID: String,
        projectRoot: String?,
        bundledSkillsDir: String? = nil
    ) throws -> HarnSkillInspection {
        var arguments: [String] = ["skill", "inspect", skillID, "--json"]
        if let projectRoot, !projectRoot.isEmpty {
            arguments.append(contentsOf: ["--from", projectRoot])
        }
        if let bundledSkillsDir, !bundledSkillsDir.isEmpty {
            arguments.append(contentsOf: ["--skill-dir", bundledSkillsDir])
        }
        let output = try run(arguments: arguments, cwd: projectRoot)
        guard let data = output.data(using: .utf8) else {
            throw HarnSkillsCLIError.invalidOutput(output)
        }
        do {
            let raw = try JSONDecoder().decode(RawInspection.self, from: data)
            let frontmatter = try inspectFrontmatter(skillDirectory: raw.skill_dir)
            return HarnSkillInspection(
                skillID: raw.id,
                name: raw.name,
                short: raw.short,
                description: raw.description,
                whenToUse: raw.when_to_use,
                layer: raw.layer,
                namespace: raw.namespace,
                skillDirectory: raw.skill_dir,
                allowedTools: raw.allowed_tools,
                paths: raw.paths,
                model: raw.model,
                effort: raw.effort,
                shell: raw.shell,
                agent: raw.agent,
                context: raw.context,
                userInvocable: raw.user_invocable,
                disableModelInvocation: raw.disable_model_invocation,
                unknownFields: raw.unknown_fields,
                body: raw.body,
                skillPath: frontmatter.skillPath,
                version: frontmatter.version,
                trustedSigners: frontmatter.trustedSigners,
                frontmatterJSON: frontmatter.frontmatterJSON
            )
        } catch {
            throw HarnSkillsCLIError.invalidOutput(output)
        }
    }

    public func verify(skillPath: String, homeDirectory: String? = nil) throws -> HarnSkillVerification {
        let result = try invoke(
            arguments: ["skill", "verify", skillPath],
            environment: homeDirectory.map { ["HOME": $0] }
        )
        let output = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            : result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return HarnSkillVerification(
            isVerified: result.exitCode == 0,
            output: output
        )
    }

    public func trustAdd(from source: String, homeDirectory: String? = nil) throws -> HarnTrustedSignerImportResult {
        let output = try run(
            arguments: ["skill", "trust", "add", "--from", source],
            environment: homeDirectory.map { ["HOME": $0] }
        )
        let parsed = parseKeyValueOutput(output)
        guard let fingerprint = parsed["fingerprint"], let path = parsed["path"] else {
            throw HarnSkillsCLIError.invalidOutput(output)
        }
        return HarnTrustedSignerImportResult(
            fingerprint: fingerprint,
            path: path
        )
    }

    // MARK: - Internals

    private struct RawEntry: Decodable {
        // swiftlint:disable identifier_name
        let id: String
        let description: String?
        let when_to_use: String?
        let layer: String?
        let origin: String?
        let shadowed: Bool?
        // swiftlint:enable identifier_name
    }

    fileprivate struct CanonicalListPayload: Decodable {
        let skills: [CanonicalSummaryRow]
    }

    fileprivate struct CanonicalSummaryRow: Decodable {
        // swiftlint:disable identifier_name
        let name: String
        let short: String
        let description: String
        let when_to_use: String?
        // swiftlint:enable identifier_name
    }

    fileprivate struct CanonicalGetPayload: Decodable {
        // swiftlint:disable identifier_name
        let name: String
        let short: String
        let description: String
        let when_to_use: String?
        let body: String?
        // swiftlint:enable identifier_name
    }

    private struct RawInspection: Decodable {
        // swiftlint:disable identifier_name
        let id: String
        let name: String
        let short: String
        let description: String
        let when_to_use: String?
        let layer: String
        let namespace: String?
        let skill_dir: String?
        let allowed_tools: [String]
        let paths: [String]
        let model: String?
        let effort: String?
        let shell: String?
        let agent: String?
        let context: String?
        let user_invocable: Bool
        let disable_model_invocation: Bool
        let unknown_fields: [String]
        let body: String
        // swiftlint:enable identifier_name
    }

    private struct ParsedFrontmatter {
        let skillPath: String?
        let version: String?
        let trustedSigners: [String]
        let frontmatterJSON: String
    }

    private func run(
        arguments: [String],
        cwd: String? = nil,
        environment: [String: String]? = nil
    ) throws -> String {
        let result = try invoke(arguments: arguments, cwd: cwd, environment: environment)
        if result.exitCode != 0 {
            throw HarnSkillsCLIError.nonZeroExit(
                code: result.exitCode,
                stderr: result.stderr.isEmpty ? result.stdout : result.stderr
            )
        }
        return result.stdout
    }

    private func invoke(
        arguments: [String],
        cwd: String? = nil,
        environment: [String: String]? = nil
    ) throws -> SubprocessDrainResult {
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: HarnVMConfig()) else {
            throw HarnSkillsCLIError.binaryNotFound
        }
        return try SubprocessDrain.run(
            executable: binaryPath,
            arguments: arguments,
            currentDirectory: cwd.flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment.merging(environment ?? [:]) { _, new in new },
            timeout: nil
        )
    }

    private func parseKeyValueOutput(_ output: String) -> [String: String] {
        output
            .split(separator: "\n")
            .reduce(into: [String: String]()) { partial, rawLine in
                let line = String(rawLine)
                guard let separator = line.firstIndex(of: ":") else { return }
                let key = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
                let value = line[line.index(after: separator)...]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                partial[key] = value
            }
    }

    private func inspectFrontmatter(skillDirectory: String?) throws -> ParsedFrontmatter {
        guard let skillDirectory, !skillDirectory.isEmpty else {
            return ParsedFrontmatter(
                skillPath: nil,
                version: nil,
                trustedSigners: [],
                frontmatterJSON: "{}"
            )
        }
        let skillPath = URL(fileURLWithPath: skillDirectory).appendingPathComponent("SKILL.md").path
        let source = try String(contentsOfFile: skillPath, encoding: .utf8)
        let frontmatter = try SkillFrontmatter.parse(source).front
        let jsonObject = frontmatter.mapValues(Self.jsonObject(from:))
        let jsonData = try JSONSerialization.data(
            withJSONObject: jsonObject,
            options: [.prettyPrinted, .sortedKeys]
        )
        let version = frontmatter["version"]?.stringValue
        let trustedSigners = frontmatter["trusted_signers"]?.stringListValue
            ?? frontmatter["trusted-signers"]?.stringListValue
            ?? []
        return ParsedFrontmatter(
            skillPath: skillPath,
            version: version,
            trustedSigners: trustedSigners,
            frontmatterJSON: String(bytes: jsonData, encoding: .utf8) ?? "{}"
        )
    }

    private static func jsonObject(from node: YAMLNode) -> Any {
        if node.null != nil {
            return NSNull()
        }
        if let mapping = node.mappingValue {
            return mapping.mapValues(jsonObject(from:))
        }
        if let list = node.listValue {
            return list.map(jsonObject(from:))
        }
        if let bool = node.boolValue {
            return bool
        }
        if let int = node.intValue {
            return int
        }
        if let float = node.float {
            return float
        }
        return node.stringValue ?? ""
    }
}
