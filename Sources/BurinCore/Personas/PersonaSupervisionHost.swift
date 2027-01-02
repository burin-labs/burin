//
//  PersonaSupervisionHost.swift
//  BurinCore
//
//  Thin host wrapper around `harn persona ...` so every Burin surface
//  (CLI, TUI, IDE) reads from the same canonical source. Harn owns
//  durable persona lifecycle (lease, queue, budget, dead-letter,
//  receipts) and exposes it via stable `--json` payloads. This host
//  resolves the manifest, picks a per-project state directory, and
//  returns the JSON verbatim so any drift surfaces upstream rather than
//  in surface-specific reformatting.
//

import Foundation

public enum PersonaSupervisionError: Error, LocalizedError, Equatable {
    case binaryNotFound
    case manifestNotFound(String)
    case harnInvocationFailed(exitCode: Int32, output: String)
    case invalidJSON(String)
    case fixtureNotFound(String)
    case fixtureDecodeFailed(String)
    case stateFolderUnusable(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "harn binary not found on PATH or under .cargo/bin."
        case .manifestNotFound(let detail):
            return "Persona manifest not found: \(detail)"
        case .harnInvocationFailed(let code, let output):
            return "harn persona exited \(code): \(output)"
        case .invalidJSON(let snippet):
            return "harn persona did not return valid JSON: \(snippet)"
        case .fixtureNotFound(let path):
            return "Persona trigger fixture not found: \(path)"
        case .fixtureDecodeFailed(let detail):
            return "Persona trigger fixture decode failed: \(detail)"
        case .stateFolderUnusable(let detail):
            return "Persona state cannot be kept: \(detail)"
        }
    }
}

public struct PersonaTriggerFixture: Codable, Equatable, Sendable {
    public let provider: String
    public let kind: String
    public let metadata: [String: String]
    public let estimatedCostUSD: Double?
    public let estimatedTokens: Int?

    public init(
        provider: String,
        kind: String,
        metadata: [String: String],
        estimatedCostUSD: Double? = nil,
        estimatedTokens: Int? = nil
    ) {
        self.provider = provider
        self.kind = kind
        self.metadata = metadata
        self.estimatedCostUSD = estimatedCostUSD
        self.estimatedTokens = estimatedTokens
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case provider, kind, metadata, estimatedCostUSD, estimatedTokens
    }
}

/// Snapshot of a single Harn-backed fixture replay. Surfaces render
/// `triggerReceipt`, `status.value_receipts`, and `status.budget` so
/// the same JSON drives CLI output, the TUI sidebar, and the IDE
/// transcript pane. `@unchecked Sendable` because the embedded JSON
/// dictionaries are typed `[String: Any]` for round-trip fidelity with
/// `harn persona`'s payloads, which the Swift Sendable checker can't
/// reason about; the struct is immutable so this is safe.
public struct PersonaSupervisionRun: Equatable, @unchecked Sendable {
    public let persona: String
    public let fixture: String
    public let manifestPath: String
    public let stateDirectory: String
    public let fixturePayload: PersonaTriggerFixture
    /// Raw JSON object returned by `harn persona trigger --json`.
    public let triggerReceipt: [String: Any]
    /// Raw JSON object returned by `harn persona status --json` after the trigger.
    public let status: [String: Any]

    public init(
        persona: String,
        fixture: String,
        manifestPath: String,
        stateDirectory: String,
        fixturePayload: PersonaTriggerFixture,
        triggerReceipt: [String: Any],
        status: [String: Any]
    ) {
        self.persona = persona
        self.fixture = fixture
        self.manifestPath = manifestPath
        self.stateDirectory = stateDirectory
        self.fixturePayload = fixturePayload
        self.triggerReceipt = triggerReceipt
        self.status = status
    }

    public static func == (lhs: PersonaSupervisionRun, rhs: PersonaSupervisionRun) -> Bool {
        lhs.persona == rhs.persona
            && lhs.fixture == rhs.fixture
            && lhs.manifestPath == rhs.manifestPath
            && lhs.stateDirectory == rhs.stateDirectory
            && lhs.fixturePayload == rhs.fixturePayload
            && NSDictionary(dictionary: lhs.triggerReceipt).isEqual(to: rhs.triggerReceipt)
            && NSDictionary(dictionary: lhs.status).isEqual(to: rhs.status)
    }
}

public struct PersonaSupervisionLocator: Sendable {
    public let personaName: String
    public let manifestPath: String
    public let manifestDirectory: String

    public init(personaName: String, manifestPath: String) {
        self.personaName = personaName
        self.manifestPath = manifestPath
        self.manifestDirectory = URL(fileURLWithPath: manifestPath)
            .deletingLastPathComponent().path
    }
}

public struct PersonaHarnInvocationResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public final class PersonaSupervisionHost: @unchecked Sendable {
    public typealias HarnRunner = @Sendable (
        _ binaryPath: String,
        _ manifestPath: String,
        _ stateDirectory: String,
        _ arguments: [String],
        _ extraEnvironment: [String: String]
    ) -> PersonaHarnInvocationResult

    private let fileManager: FileManager
    private let environment: @Sendable () -> [String: String]
    private let binaryResolver: @Sendable () -> String?
    private let manifestResolver: @Sendable (_ personaName: String, _ projectRoot: String?) -> String?
    private let stateDirectoryResolver: @Sendable (_ projectRoot: String?) -> String
    private let runner: HarnRunner
    private let workspaceTrust: WorkspaceTrustLevel?

    public init(
        fileManager: FileManager = .default,
        environment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        binaryResolver: @escaping @Sendable () -> String? = {
            HarnVMBridge.findHarnBinary(config: HarnVMConfig())
        },
        workspaceTrust: WorkspaceTrustLevel? = nil,
        manifestResolver: (@Sendable (_ personaName: String, _ projectRoot: String?) -> String?)? = nil,
        stateDirectoryResolver: (@Sendable (_ projectRoot: String?) -> String)? = nil,
        runner: HarnRunner? = nil
    ) {
        self.fileManager = fileManager
        self.environment = environment
        self.binaryResolver = binaryResolver
        self.workspaceTrust = workspaceTrust
        self.manifestResolver = manifestResolver ?? { name, root in
            PersonaManifestDiscovery.locate(
                personaName: name,
                projectRoot: root,
                environment: environment(),
                fileManager: .default,
                workspaceTrust: workspaceTrust
            )
        }
        self.stateDirectoryResolver = stateDirectoryResolver
            ?? { root in PersonaManifestDiscovery.defaultStateDirectory(projectRoot: root) }
        self.runner = runner ?? PersonaSupervisionHost.defaultRunner
    }

    // MARK: - Discovery

    public func locate(personaName: String, projectRoot: String?) -> Result<PersonaSupervisionLocator, PersonaSupervisionError> {
        guard let path = manifestResolver(personaName, projectRoot) else {
            return .failure(.manifestNotFound("no harn.toml registered persona '\(personaName)'"))
        }
        return .success(PersonaSupervisionLocator(personaName: personaName, manifestPath: path))
    }

    private func prepareStateDirectory(projectRoot: String?) throws -> String {
        let folder = stateDirectoryResolver(projectRoot)
        if let projectRoot, !projectRoot.isEmpty, folder.hasPrefix(projectRoot + "/") {
            try ProjectHousekeeping.makeFolder(String(folder.dropFirst(projectRoot.count + 1)), in: projectRoot)
        } else {
            try fileManager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        return folder
    }

    // MARK: - Read-only commands

    public func list(projectRoot: String?) -> Result<[[String: Any]], PersonaSupervisionError> {
        // A single `harn persona list` returns the personas in one manifest;
        // Burin's catalog spans multiple per-persona packages (each is a
        // sibling under `personas/<name>/harn.toml`). Iterate every manifest
        // discovery surfaces and union by `name` so the CLI/TUI/IDE see the
        // same superset that `HarnPersonaCatalogLoader` builds for the IDE.
        let manifests = PersonaManifestDiscovery.manifestCandidatePaths(
            projectRoot: projectRoot,
            environment: environment(),
            fileManager: fileManager,
            workspaceTrust: workspaceTrust
        )
        guard let binaryPath = binaryResolver() else {
            return .failure(.binaryNotFound)
        }
        guard !manifests.isEmpty else {
            return .failure(.manifestNotFound("no harn.toml found for project '\(projectRoot ?? "(none)")'"))
        }
        let stateDirectory: String
        do { stateDirectory = try prepareStateDirectory(projectRoot: projectRoot) } catch {
            return .failure(.stateFolderUnusable(error.localizedDescription))
        }
        var seenNames = Set<String>()
        var personas: [[String: Any]] = []
        var lastError: PersonaSupervisionError?
        for manifestPath in manifests {
            let result = runner(binaryPath, manifestPath, stateDirectory, ["list", "--json"], environment())
            if result.exitCode != 0 {
                let combined = [result.stdout, result.stderr]
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                lastError = .harnInvocationFailed(exitCode: result.exitCode, output: combined)
                continue
            }
            guard let array = JSONParse.array(in: result.stdout) else {
                lastError = .invalidJSON(result.stdout)
                continue
            }
            for entry in array {
                guard let name = entry["name"] as? String, seenNames.insert(name).inserted else {
                    continue
                }
                personas.append(entry)
            }
        }
        if personas.isEmpty, let lastError {
            return .failure(lastError)
        }
        return .success(personas.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") })
    }

    public func inspect(personaName: String, projectRoot: String?) -> Result<[String: Any], PersonaSupervisionError> {
        runJSONObject(arguments: ["inspect", personaName, "--json"], personaName: personaName, projectRoot: projectRoot)
    }

    public func status(personaName: String, projectRoot: String?, at: Date? = nil) -> Result<[String: Any], PersonaSupervisionError> {
        runJSONObject(
            arguments: applyAt(["status", personaName, "--json"], at: at),
            personaName: personaName,
            projectRoot: projectRoot
        )
    }

    // MARK: - Lifecycle controls

    public func pause(personaName: String, projectRoot: String?, at: Date? = nil) -> Result<[String: Any], PersonaSupervisionError> {
        runJSONObject(
            arguments: applyAt(["pause", personaName, "--json"], at: at),
            personaName: personaName,
            projectRoot: projectRoot
        )
    }

    public func resume(personaName: String, projectRoot: String?, at: Date? = nil) -> Result<[String: Any], PersonaSupervisionError> {
        runJSONObject(
            arguments: applyAt(["resume", personaName, "--json"], at: at),
            personaName: personaName,
            projectRoot: projectRoot
        )
    }

    public func disable(personaName: String, projectRoot: String?, at: Date? = nil) -> Result<[String: Any], PersonaSupervisionError> {
        runJSONObject(
            arguments: applyAt(["disable", personaName, "--json"], at: at),
            personaName: personaName,
            projectRoot: projectRoot
        )
    }

    // MARK: - Synthetic events

    public func trigger(
        personaName: String,
        provider: String,
        kind: String,
        metadata: [String: String],
        projectRoot: String?,
        at: Date? = nil,
        costUSD: Double = 0,
        tokens: Int = 0
    ) -> Result<[String: Any], PersonaSupervisionError> {
        var arguments: [String] = [
            "trigger", personaName,
            "--provider", provider,
            "--kind", kind,
            "--cost-usd", formatCost(costUSD),
            "--tokens", String(tokens),
            "--json"
        ]
        for (key, value) in metadata.sorted(by: { $0.key < $1.key }) {
            arguments.append("--metadata")
            arguments.append("\(key)=\(value)")
        }
        return runJSONObject(
            arguments: applyAt(arguments, at: at),
            personaName: personaName,
            projectRoot: projectRoot
        )
    }

    public func tick(
        personaName: String,
        projectRoot: String?,
        at: Date? = nil,
        costUSD: Double = 0,
        tokens: Int = 0
    ) -> Result<[String: Any], PersonaSupervisionError> {
        let arguments: [String] = applyAt([
            "tick", personaName,
            "--cost-usd", formatCost(costUSD),
            "--tokens", String(tokens),
            "--json"
        ], at: at)
        return runJSONObject(arguments: arguments, personaName: personaName, projectRoot: projectRoot)
    }

    // MARK: - Fixture replay

    /// Loads `<manifest_dir>/fixtures/triggers/<fixture>.json` (or the
    /// repo-bundled fallback under `Sources/BurinCore/Resources/personas/fixtures/`),
    /// fires `harn persona trigger`, then snapshots the post-trigger
    /// `harn persona status` payload. The combined receipt is what every
    /// Burin surface renders, so cross-surface parity reduces to "did
    /// each surface invoke this same host with the same fixture?".
    public func runFixture(
        personaName: String,
        fixture: String,
        projectRoot: String?,
        at: Date? = nil
    ) -> Result<PersonaSupervisionRun, PersonaSupervisionError> {
        guard let manifestPath = manifestResolver(personaName, projectRoot) else {
            return .failure(.manifestNotFound("no harn.toml registered persona '\(personaName)'"))
        }
        let manifestDir = URL(fileURLWithPath: manifestPath).deletingLastPathComponent().path

        let payload: PersonaTriggerFixture
        switch loadFixture(name: fixture, manifestDirectory: manifestDir) {
        case .success(let value): payload = value
        case .failure(let error): return .failure(error)
        }

        let stateDir = stateDirectoryResolver(projectRoot)

        let triggerReceipt: [String: Any]
        switch trigger(
            personaName: personaName,
            provider: payload.provider,
            kind: payload.kind,
            metadata: payload.metadata,
            projectRoot: projectRoot,
            at: at,
            costUSD: payload.estimatedCostUSD ?? 0,
            tokens: payload.estimatedTokens ?? 0
        ) {
        case .success(let value): triggerReceipt = value
        case .failure(let error): return .failure(error)
        }

        let statusPayload: [String: Any]
        switch status(personaName: personaName, projectRoot: projectRoot, at: at) {
        case .success(let value): statusPayload = value
        case .failure(let error): return .failure(error)
        }

        return .success(PersonaSupervisionRun(
            persona: personaName,
            fixture: fixture,
            manifestPath: manifestPath,
            stateDirectory: stateDir,
            fixturePayload: payload,
            triggerReceipt: triggerReceipt,
            status: statusPayload
        ))
    }

    public func loadFixture(
        name: String,
        manifestDirectory: String
    ) -> Result<PersonaTriggerFixture, PersonaSupervisionError> {
        let candidates = fixtureCandidatePaths(manifestDirectory: manifestDirectory, name: name)
        for url in candidates where fileManager.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                let payload = try JSONDecoder().decode(PersonaTriggerFixture.self, from: data)
                return .success(payload)
            } catch {
                return .failure(.fixtureDecodeFailed("\(url.path): \(error.localizedDescription)"))
            }
        }
        let attempted = fixtureCandidatePaths(manifestDirectory: manifestDirectory, name: name)
            .map(\.path)
            .joined(separator: ", ")
        return .failure(.fixtureNotFound("\(name) (looked in: \(attempted))"))
    }

    public func fixtureCandidatePaths(manifestDirectory: String, name: String) -> [URL] {
        let manifestRoot = URL(fileURLWithPath: manifestDirectory)
        let personaName = manifestRoot.lastPathComponent
        var candidates: [URL] = [
            manifestRoot.appendingPathComponent("fixtures/triggers/\(name).json"),
            manifestRoot.appendingPathComponent("fixtures/\(name).json")
        ]
        if let bundled = BurinCoreResources.bundle.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "personas/fixtures/\(personaName)"
        ) {
            candidates.append(bundled)
        }
        return candidates
    }

    // MARK: - Internal

    private func runJSONObject(
        arguments: [String],
        personaName: String?,
        projectRoot: String?
    ) -> Result<[String: Any], PersonaSupervisionError> {
        switch runRaw(arguments: arguments, personaName: personaName, projectRoot: projectRoot) {
        case .success(let output):
            guard let object = JSONParse.object(in: output) else {
                return .failure(.invalidJSON(output))
            }
            return .success(object)
        case .failure(let error):
            return .failure(error)
        }
    }

    private func runRaw(
        arguments: [String],
        personaName: String?,
        projectRoot: String?
    ) -> Result<String, PersonaSupervisionError> {
        guard let binaryPath = binaryResolver() else {
            return .failure(.binaryNotFound)
        }
        let manifestPath: String
        if let personaName {
            guard let path = manifestResolver(personaName, projectRoot) else {
                return .failure(.manifestNotFound("no harn.toml registered persona '\(personaName)'"))
            }
            manifestPath = path
        } else if let path = manifestResolver("", projectRoot) {
            manifestPath = path
        } else {
            return .failure(.manifestNotFound("no harn.toml found for project '\(projectRoot ?? "(none)")'"))
        }

        let stateDirectory: String
        do { stateDirectory = try prepareStateDirectory(projectRoot: projectRoot) } catch {
            return .failure(.stateFolderUnusable(error.localizedDescription))
        }

        let result = runner(binaryPath, manifestPath, stateDirectory, arguments, environment())
        if result.exitCode != 0 {
            let combined = [result.stdout, result.stderr]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.harnInvocationFailed(exitCode: result.exitCode, output: combined))
        }
        return .success(result.stdout)
    }

    private func applyAt(_ arguments: [String], at: Date?) -> [String] {
        guard let at else { return arguments }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return arguments + ["--at", formatter.string(from: at)]
    }

    private func formatCost(_ value: Double) -> String {
        if value == 0 { return "0" }
        return String(format: "%.6f", value)
    }

    static let defaultRunner: HarnRunner = { binaryPath, manifestPath, stateDirectory, arguments, extraEnvironment in
        do {
            let result = try SubprocessDrain.run(
                executable: binaryPath,
                arguments: ["persona", "--manifest", manifestPath, "--state-dir", stateDirectory] + arguments,
                currentDirectory: URL(fileURLWithPath: manifestPath).deletingLastPathComponent().path,
                environment: try HarnVMBridge.harnModelProcessEnvironment(extra: extraEnvironment),
                timeout: nil
            )
            return PersonaHarnInvocationResult(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
        } catch {
            return PersonaHarnInvocationResult(exitCode: -1, stdout: "", stderr: String(describing: error))
        }
    }
}

// MARK: - Helpers

enum PersonaManifestDiscovery {
    /// Resolves the harn.toml that defines `personaName`. Falls back to
    /// the first manifest configured for the project when `personaName`
    /// is empty (used by `list` which doesn't need a specific persona).
    static func locate(
        personaName: String,
        projectRoot: String?,
        environment: [String: String],
        fileManager: FileManager,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> String? {
        let candidateManifests = manifestCandidatePaths(
            projectRoot: projectRoot,
            environment: environment,
            fileManager: fileManager,
            workspaceTrust: workspaceTrust
        )
        if personaName.isEmpty {
            return candidateManifests.first
        }
        let personaPattern = "name = \"\(personaName)\""
        return candidateManifests.first { path in
            guard let body = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            return body.contains(personaPattern)
        }
    }

    static func defaultStateDirectory(projectRoot: String?) -> String {
        if let root = projectRoot, !root.isEmpty {
            return (root as NSString).appendingPathComponent(".burin/personas/state")
        }
        return (BurinPlatformPaths.burinDirectory as NSString)
            .appendingPathComponent("personas/state")
    }

    static func manifestCandidatePaths(
        projectRoot: String?,
        environment: [String: String],
        fileManager: FileManager,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> [String] {
        if let explicit = environment["BURIN_HARN_PERSONA_MANIFESTS"]?.trimmedNonEmpty {
            return explicit
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && fileManager.fileExists(atPath: $0) }
        }

        let roots = manifestRoots(
            projectRoot: projectRoot,
            environment: environment,
            workspaceTrust: workspaceTrust
        )
        let seededNames = ["merge_captain", "review_captain", "oncall_captain", "ship_captain", "fixer"]
        var paths: [String] = []
        var seen = Set<String>()
        for root in roots {
            for name in seededNames {
                let manifest = root
                    .appendingPathComponent(name, isDirectory: true)
                    .appendingPathComponent("harn.toml")
                    .path
                guard fileManager.fileExists(atPath: manifest), seen.insert(manifest).inserted else {
                    continue
                }
                paths.append(manifest)
            }
            // Also walk directly-listed personas in case a project ships
            // a persona name we don't seed (custom captains, etc).
            if let entries = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                for entry in entries {
                    let manifest = entry.appendingPathComponent("harn.toml").path
                    guard fileManager.fileExists(atPath: manifest), seen.insert(manifest).inserted else {
                        continue
                    }
                    paths.append(manifest)
                }
            }
        }
        return paths
    }

    static func manifestRoots(
        projectRoot: String?,
        environment: [String: String],
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> [URL] {
        var configured: [URL] = []
        if let root = environment["BURIN_HARN_PERSONAS_ROOT"]?.trimmedNonEmpty {
            configured.append(URL(fileURLWithPath: root))
        }
        if let harnRoot = environment["BURIN_HARN_REPO_ROOT"]?.trimmedNonEmpty {
            configured.append(URL(fileURLWithPath: harnRoot)
                .appendingPathComponent("personas", isDirectory: true))
        }
        if !configured.isEmpty {
            return uniqueRoots(configured)
        }

        var roots: [URL] = []
        if let projectRoot, !projectRoot.isEmpty,
           WorkspaceTrustStore.effectiveTrustLevel(
               projectRoot: projectRoot,
               explicitTrust: workspaceTrust
           ).allowsProjectCapabilities {
            let projectURL = URL(fileURLWithPath: projectRoot)
            // Workspace-local personas: <projectRoot>/.burin/personas/<name>/harn.toml
            roots.append(projectURL
                .appendingPathComponent(".burin", isDirectory: true)
                .appendingPathComponent("personas", isDirectory: true))
            // Sibling harn checkout: <projectRoot>/../harn/personas
            roots.append(projectURL
                .deletingLastPathComponent()
                .appendingPathComponent("harn", isDirectory: true)
                .appendingPathComponent("personas", isDirectory: true))
        }
        roots.append(URL(fileURLWithPath: BurinPlatformPaths.homeDirectory)
            .appendingPathComponent("projects/harn/personas", isDirectory: true))
        return uniqueRoots(roots)
    }

    private static func uniqueRoots(_ roots: [URL]) -> [URL] {
        var seen = Set<String>()
        return roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}

enum JSONParse {
    static func object(in raw: String) -> [String: Any]? {
        guard let data = jsonData(in: raw, opening: "{", closing: "}") else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func array(in raw: String) -> [[String: Any]]? {
        guard let data = jsonData(in: raw, opening: "[", closing: "]") else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    private static func jsonData(in raw: String, opening: Character, closing: Character) -> Data? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = trimmed.firstIndex(of: opening),
           let end = trimmed.lastIndex(of: closing),
           start <= end {
            return String(trimmed[start...end]).data(using: .utf8)
        }
        return trimmed.data(using: .utf8)
    }
}
