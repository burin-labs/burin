//
//  ReviewCaptainHost.swift
//  BurinCore
//
//  Typed wrapper around the `review_captain` Harn persona. Spawns
//  `harn run personas/review_captain/manifest.harn`, pipes a typed
//  `ReviewCaptainRequest` JSON object on stdin, and decodes the
//  versioned `review_receipt` envelope back from stdout. The persona
//  itself owns the review semantics (secret scan, risk classification,
//  optional `self_review` LLM rounds); this Swift facade exists only
//  so callers (PR-creation flow, IDE persona manager, future cloud
//  triggers) get a strongly-typed result without each surface having
//  to re-spawn the binary by hand.
//

import Foundation

// MARK: - Wire types

public struct ReviewCaptainRequest: Codable, Equatable, Sendable {
    public let repo: String
    public let prNumber: Int
    public let headSha: String
    public let baseSha: String
    public let diff: String
    public let changedFiles: [String]
    public let maxRounds: Int
    public let dryRun: Bool
    public let rubricPreset: String
    public let policyPath: String?

    public init(
        repo: String,
        prNumber: Int,
        headSha: String,
        baseSha: String,
        diff: String,
        changedFiles: [String],
        maxRounds: Int = 1,
        dryRun: Bool = true,
        rubricPreset: String = "code",
        policyPath: String? = nil
    ) {
        self.repo = repo
        self.prNumber = prNumber
        self.headSha = headSha
        self.baseSha = baseSha
        self.diff = diff
        self.changedFiles = changedFiles
        self.maxRounds = maxRounds
        self.dryRun = dryRun
        self.rubricPreset = rubricPreset
        self.policyPath = policyPath
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case repo, prNumber, headSha, baseSha, diff, changedFiles, maxRounds, dryRun, rubricPreset, policyPath
    }
}

public struct ReviewCaptainFinding: Codable, Equatable, Sendable {
    public let id: String
    public let severity: String
    public let category: String
    public let title: String
    public let detail: String
    public let suggestion: String?
    public let file: String?
    public let lineStart: Int?
    public let lineEnd: Int?
    public let source: String

    public init(
        id: String,
        severity: String,
        category: String,
        title: String,
        detail: String,
        suggestion: String? = nil,
        file: String? = nil,
        lineStart: Int? = nil,
        lineEnd: Int? = nil,
        source: String
    ) {
        self.id = id
        self.severity = severity
        self.category = category
        self.title = title
        self.detail = detail
        self.suggestion = suggestion
        self.file = file
        self.lineStart = lineStart
        self.lineEnd = lineEnd
        self.source = source
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case id, severity, category, title, detail, suggestion, file, lineStart, lineEnd, source
    }
}

public struct ReviewCaptainSecretFinding: Codable, Equatable, Sendable {
    public let detector: String?
    public let title: String?
    public let line: Int?
    public let redacted: String?
    public let fingerprint: String?

    public init(
        detector: String? = nil,
        title: String? = nil,
        line: Int? = nil,
        redacted: String? = nil,
        fingerprint: String? = nil
    ) {
        self.detector = detector
        self.title = title
        self.line = line
        self.redacted = redacted
        self.fingerprint = fingerprint
    }
}

/// Verdict emitted by the persona. Mirrors the receipt envelope; new
/// values land here when the persona schema bumps `schema_version`.
public enum ReviewCaptainVerdict: String, Codable, Sendable, CaseIterable {
    case approve
    case needsFollowUp = "needs_follow_up"
    case blocking
}

public struct ReviewCaptainResult: Codable, Equatable, Sendable {
    public let persona: String
    public let kind: String
    public let schemaVersion: Int
    public let repo: String
    public let prNumber: Int
    public let headSha: String
    public let baseSha: String
    public let verdict: ReviewCaptainVerdict
    public let blocking: Bool
    public let summary: String
    public let findings: [ReviewCaptainFinding]
    public let secretScanFindings: [ReviewCaptainSecretFinding]
    public let riskyPaths: [String]
    public let missingTests: [String]
    public let rounds: Int
    public let selfReviewSkippedReason: String?
    public let handoff: String?

    public init(
        persona: String,
        kind: String,
        schemaVersion: Int,
        repo: String,
        prNumber: Int,
        headSha: String,
        baseSha: String,
        verdict: ReviewCaptainVerdict,
        blocking: Bool,
        summary: String,
        findings: [ReviewCaptainFinding],
        secretScanFindings: [ReviewCaptainSecretFinding],
        riskyPaths: [String],
        missingTests: [String],
        rounds: Int,
        selfReviewSkippedReason: String? = nil,
        handoff: String? = nil
    ) {
        self.persona = persona
        self.kind = kind
        self.schemaVersion = schemaVersion
        self.repo = repo
        self.prNumber = prNumber
        self.headSha = headSha
        self.baseSha = baseSha
        self.verdict = verdict
        self.blocking = blocking
        self.summary = summary
        self.findings = findings
        self.secretScanFindings = secretScanFindings
        self.riskyPaths = riskyPaths
        self.missingTests = missingTests
        self.rounds = rounds
        self.selfReviewSkippedReason = selfReviewSkippedReason
        self.handoff = handoff
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case persona, kind, schemaVersion, repo, prNumber, headSha, baseSha, verdict, blocking, summary,
            findings, secretScanFindings, riskyPaths, missingTests, rounds, selfReviewSkippedReason, handoff
    }
}

// MARK: - Errors

public enum ReviewCaptainHostError: Error, LocalizedError, Equatable {
    case binaryNotFound
    case manifestNotFound(String)
    case harnInvocationFailed(exitCode: Int32, output: String)
    case invalidReceipt(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "harn binary not found on PATH or under .cargo/bin."
        case .manifestNotFound(let detail):
            return "review_captain Harn package not found: \(detail)"
        case .harnInvocationFailed(let code, let output):
            return "harn run review_captain exited \(code): \(output)"
        case .invalidReceipt(let snippet):
            return "review_captain emitted an unparseable receipt: \(snippet)"
        }
    }
}

// MARK: - Host

public struct ReviewCaptainProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public final class ReviewCaptainHost: @unchecked Sendable {
    public typealias Runner = @Sendable (
        _ binaryPath: String,
        _ manifestPath: String,
        _ stdin: String,
        _ extraEnvironment: [String: String]
    ) -> ReviewCaptainProcessResult

    private let projectRoot: String?
    private let environment: @Sendable () -> [String: String]
    private let binaryResolver: @Sendable () -> String?
    private let manifestResolver: @Sendable (_ projectRoot: String?) -> String?
    private let runner: Runner

    public init(
        projectRoot: String?,
        environment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        binaryResolver: @escaping @Sendable () -> String? = {
            HarnVMBridge.findHarnBinary(config: HarnVMConfig())
        },
        workspaceTrust: WorkspaceTrustLevel? = nil,
        manifestResolver: (@Sendable (_ projectRoot: String?) -> String?)? = nil,
        runner: Runner? = nil
    ) {
        self.projectRoot = projectRoot
        self.environment = environment
        self.binaryResolver = binaryResolver
        self.manifestResolver = manifestResolver ?? { root in
            ReviewCaptainManifestDiscovery.locate(
                projectRoot: root,
                environment: environment(),
                fileManager: .default,
                workspaceTrust: workspaceTrust
            )
        }
        self.runner = runner ?? ReviewCaptainHost.defaultRunner
    }

    public func review(_ request: ReviewCaptainRequest) async throws -> ReviewCaptainResult {
        guard let binaryPath = binaryResolver() else {
            throw ReviewCaptainHostError.binaryNotFound
        }
        guard let manifestPath = manifestResolver(projectRoot) else {
            throw ReviewCaptainHostError.manifestNotFound(
                "looked under .burin/personas, sibling harn checkout, and ~/projects/harn/personas"
            )
        }

        let payload: Data
        do {
            payload = try ReviewCaptainHost.encoder.encode(request)
        } catch {
            throw ReviewCaptainHostError.invalidReceipt(
                "failed to encode request: \(error.localizedDescription)"
            )
        }
        let payloadString = String(data: payload, encoding: .utf8) ?? "{}"

        let result = await Task.detached(priority: .userInitiated) { [runner, environment] in
            runner(binaryPath, manifestPath, payloadString, environment())
        }.value

        if result.exitCode != 0 {
            let combined = [result.stdout, result.stderr]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ReviewCaptainHostError.harnInvocationFailed(
                exitCode: result.exitCode,
                output: combined
            )
        }

        guard let receiptData = ReviewCaptainHost.lastJSONObject(in: result.stdout) else {
            throw ReviewCaptainHostError.invalidReceipt(result.stdout)
        }
        do {
            return try ReviewCaptainHost.decoder.decode(ReviewCaptainResult.self, from: receiptData)
        } catch {
            throw ReviewCaptainHostError.invalidReceipt(
                "decode failed (\(error.localizedDescription)) — payload was: \(String(data: receiptData, encoding: .utf8) ?? "(non-UTF8)")"
            )
        }
    }

    // MARK: - Helpers

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()

    /// Pipelines `println` zero or more lines before emitting the
    /// canonical receipt; pull only the last balanced JSON object so
    /// stray log lines or progress output don't break parsing.
    static func lastJSONObject(in raw: String) -> Data? {
        let scalars = Array(raw)
        var depth = 0
        var inString = false
        var escaped = false
        var startIndex: Int?
        var lastObject: String?
        for (index, char) in scalars.enumerated() {
            if escaped {
                escaped = false
                continue
            }
            if inString {
                if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
                continue
            }
            switch char {
            case "\"":
                inString = true
            case "{":
                if depth == 0 { startIndex = index }
                depth += 1
            case "}":
                depth -= 1
                if depth == 0, let start = startIndex {
                    lastObject = String(scalars[start...index])
                    startIndex = nil
                }
            default:
                continue
            }
        }
        guard let candidate = lastObject else { return nil }
        return candidate.data(using: .utf8)
    }

    static let defaultRunner: Runner = { binaryPath, manifestPath, stdinPayload, extraEnvironment in
        do {
            let result = try SubprocessDrain.run(
                executable: binaryPath,
                arguments: ["run", manifestPath],
                currentDirectory: URL(fileURLWithPath: manifestPath).deletingLastPathComponent().path,
                environment: try HarnVMBridge.harnModelProcessEnvironment(extra: extraEnvironment),
                timeout: nil,
                standardInput: .data(Data(stdinPayload.utf8))
            )
            return ReviewCaptainProcessResult(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
        } catch {
            return ReviewCaptainProcessResult(exitCode: -1, stdout: "", stderr: String(describing: error))
        }
    }
}

// MARK: - Manifest discovery

enum ReviewCaptainManifestDiscovery {
    static func locate(
        projectRoot: String?,
        environment: [String: String],
        fileManager: FileManager,
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> String? {
        for url in candidatePaths(
            projectRoot: projectRoot,
            environment: environment,
            workspaceTrust: workspaceTrust
        )
        where fileManager.fileExists(atPath: url.path) {
            return url.path
        }
        return nil
    }

    static func candidatePaths(
        projectRoot: String?,
        environment: [String: String],
        workspaceTrust: WorkspaceTrustLevel? = nil
    ) -> [URL] {
        var roots: [URL] = []
        if let explicit = environment["BURIN_HARN_PERSONAS_ROOT"]?.trimmedNonEmpty {
            roots.append(URL(fileURLWithPath: explicit))
        }
        if let harnRoot = environment["BURIN_HARN_REPO_ROOT"]?.trimmedNonEmpty {
            roots.append(URL(fileURLWithPath: harnRoot)
                .appendingPathComponent("personas", isDirectory: true))
        }
        if let projectRoot, !projectRoot.isEmpty,
           WorkspaceTrustStore.effectiveTrustLevel(
               projectRoot: projectRoot,
               explicitTrust: workspaceTrust
           ).allowsProjectCapabilities {
            let projectURL = URL(fileURLWithPath: projectRoot)
            roots.append(projectURL
                .appendingPathComponent(".burin", isDirectory: true)
                .appendingPathComponent("personas", isDirectory: true))
            roots.append(projectURL
                .deletingLastPathComponent()
                .appendingPathComponent("harn", isDirectory: true)
                .appendingPathComponent("personas", isDirectory: true))
        }
        roots.append(URL(fileURLWithPath: BurinPlatformPaths.homeDirectory)
            .appendingPathComponent("projects/harn/personas", isDirectory: true))

        var seen = Set<String>()
        var manifestPaths: [URL] = []
        for root in roots {
            let manifest = root
                .appendingPathComponent("review_captain", isDirectory: true)
                .appendingPathComponent("manifest.harn")
            let key = manifest.standardizedFileURL.path
            if seen.insert(key).inserted {
                manifestPaths.append(manifest)
            }
        }
        return manifestPaths
    }
}
