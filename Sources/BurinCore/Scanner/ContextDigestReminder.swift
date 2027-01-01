//
//  ContextDigestReminder.swift
//  BurinCore
//
//  Adapts Burin's generated context digests to Harn's host-neutral
//  context artifact envelope and reminder lifecycle.
//

import Foundation

public struct HarnContextArtifactScope: Codable, Equatable, Sendable {
    public let path: String?
    public let paths: [String]?
    public let repo: String?
    public let workspace: String?
    public let symbol: String?
}

public struct HarnContextArtifactApplicability: Codable, Equatable, Sendable {
    public let roles: [String]?
    public let tasks: [String]?
    public let languages: [String]?
    public let paths: [String]?
    public let tags: [String]?
}

public struct HarnContextArtifactProvenance: Codable, Equatable, Sendable {
    public let source: String?
    public let authority: String?
    public let explanation: String?
    public let observedAt: String?
    public let generatedAt: String?
    public let upstreamIds: [String]?
    public let sources: [String]?

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case source, authority, explanation, observedAt, generatedAt, upstreamIds, sources
    }
}

public struct HarnContextArtifactRedaction: Codable, Equatable, Sendable {
    public let sensitivity: String?
    public let classification: String?
    public let redacted: Bool?
    public let policy: String?
    public let fields: [String]?
    public let notes: [String]?
}

public struct HarnContextArtifact: Codable, Equatable, Sendable {
    public let type: String
    public let schema: String
    public let id: String
    public let kind: String
    public let title: String?
    public let scope: HarnContextArtifactScope
    public let path: String?
    public let language: String?
    public let role: String?
    public let task: String?
    public let applicability: HarnContextArtifactApplicability
    public let freshness: String
    public let confidence: Double?
    public let provenance: HarnContextArtifactProvenance
    public let sourceHashes: [String]
    public let tokenEstimate: Int
    public let body: String
    public let text: String
    public let estimatedTokens: Int
    public let redaction: HarnContextArtifactRedaction
    public let sensitivity: String?
    public let metadata: [String: String]

    private enum CodingKeys: String, CodingKey {
        case type = "_type"
        case schema
        case id
        case kind
        case title
        case scope
        case path
        case language
        case role
        case task
        case applicability
        case freshness
        case confidence
        case provenance
        case sourceHashes = "source_hashes"
        case tokenEstimate = "token_estimate"
        case body
        case text
        case estimatedTokens = "estimated_tokens"
        case redaction
        case sensitivity
        case metadata
    }
}

public enum ContextDigestReminderBuilder {
    private static let artifactSchema = "harn.context_artifact.v1"
    nonisolated(unsafe) private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// A fresh digest paired with the `harn.context_artifact.v1` envelope and the
    /// reminder the host would inject for it. The ordered output is the LEGACY
    /// push-all set, in manifest order.
    public struct FreshDigest: Sendable {
        public let artifact: HarnContextArtifact
        public let reminder: ReminderSpec
    }

    /// Build the ordered set of fresh-digest envelopes + reminders for a project.
    /// This is the legacy UNBOUNDED push-all set; the budget cutover
    /// (`budgetedReminders`) selects a bounded subset of these.
    public static func freshDigests(projectRoot: String) -> [FreshDigest] {
        guard let manifest = ContextDigestManifest.load(projectRoot: projectRoot) else {
            return []
        }
        let folders = ContextDigestFolders(projectRoot: projectRoot)
        return manifest.artifacts.compactMap { artifact -> FreshDigest? in
            guard artifact.isFresh(in: folders) else {
                return nil
            }
            let path = (projectRoot as NSString)
                .appendingPathComponent(".burin/context-digests/\(artifact.file)")
            guard let body = try? String(contentsOfFile: path, encoding: .utf8),
                  !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let envelope = contextArtifact(from: artifact, body: body)
            guard let reminder = reminder(for: envelope) else {
                return nil
            }
            return FreshDigest(artifact: envelope, reminder: reminder)
        }
    }

    /// Legacy synchronous push-all builder: every fresh digest's reminder, in
    /// manifest order, unbounded. Kept for callers that cannot run the Harn
    /// budget round-trip (and as the `all` variant + the conservative fallback).
    public static func remindersForCurrentDigests(projectRoot: String) -> [ReminderSpec] {
        return freshDigests(projectRoot: projectRoot).map(\.reminder)
    }

    /// The default token budget for the `budget` digest-injection variant. Mirrors
    /// the pipeline's own default so an absent input still bounds the set.
    public static let defaultDigestBudgetTokens = 6000

    /// Budget-capped digest injection (B7, #2288 / epic #2285). Builds the fresh
    /// digest envelopes, then routes the SELECTION through the Harn
    /// `infra/digest-budget` pipeline — which reads the `agent.digest_injection`
    /// flag (default `budget`) and runs `std/context::context_artifact_budget`
    /// (rank + dedupe + drop-stale + token-cap). The host only renders reminders
    /// for the returned ids, preserving the original manifest order. ALL ranking
    /// and budget policy stays in Harn.
    ///
    /// For any project whose fresh digests already fit the budget (every eval
    /// fixture, every small repo) the kept set is the SAME as the legacy push-all,
    /// so this is a non-regressing cutover. If the Harn round-trip fails for any
    /// reason, falls back to the legacy push-all (never worse than today).
    public static func budgetedReminders(
        projectRoot: String,
        budgetTokens: Int = defaultDigestBudgetTokens,
        runDigestBudget: (HarnValue) async -> String?
    ) async -> [ReminderSpec] {
        let fresh = freshDigests(projectRoot: projectRoot)
        if fresh.isEmpty {
            return []
        }

        let input: HarnValue = .dict([
            "artifacts": .list(fresh.map { encodeArtifactValue($0.artifact) }),
            "budget_tokens": .int(budgetTokens)
        ])

        guard let resultText = await runDigestBudget(input),
              let data = resultText.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(DigestBudgetResult.self, from: data) else {
            // Conservative fallback: the legacy push-all (current behavior).
            return fresh.map(\.reminder)
        }

        let keptIds = Set(parsed.keptIds)
        // Filter the fresh set to the kept ids, preserving manifest order, so a
        // project whose digests all fit yields a byte-identical reminder list.
        return fresh.filter { keptIds.contains($0.artifact.id) }.map(\.reminder)
    }

    /// Budget-capped digest injection wired to a fresh `LightweightPipelineRunner`
    /// that runs the bundled `infra/digest-budget` Harn pipeline. This is the
    /// production entry point the agent-loop injection sites call; it carries the
    /// caller's `extraEnvironment` (so the per-run `BURIN_FLAGS_LOCAL_FILE` overlay
    /// the eval harness pins is visible to the flag read inside the pipeline).
    public static func budgetedReminders(
        projectRoot: String,
        extraEnvironment: [String: String] = [:],
        scanResult: ScanResult? = nil,
        workspaceTrust: WorkspaceTrustLevel? = nil,
        budgetTokens: Int = defaultDigestBudgetTokens
    ) async -> [ReminderSpec] {
        return await budgetedReminders(
            projectRoot: projectRoot,
            budgetTokens: budgetTokens
        ) { input in
            let runner = LightweightPipelineRunner(
                projectRoot: projectRoot,
                extraEnvironment: extraEnvironment,
                scanResult: scanResult,
                workspaceTrust: workspaceTrust
            )
            return try? await runner.run(
                pipeline: "infra/digest-budget",
                input: input,
                timeout: 30
            )
        }
    }

    /// Encode a typed artifact into the `HarnValue` dict the budget pipeline reads.
    /// Only the fields `context_artifact_budget` consumes are forwarded (id, kind,
    /// freshness, token estimate, path, confidence, provenance authority).
    private static func encodeArtifactValue(_ artifact: HarnContextArtifact) -> HarnValue {
        var dict: [String: HarnValue] = [
            "id": .string(artifact.id),
            "kind": .string(artifact.kind),
            "freshness": .string(artifact.freshness),
            "token_estimate": .int(artifact.tokenEstimate),
            "body": .string(artifact.body)
        ]
        if let path = artifact.path {
            dict["path"] = .string(path)
        }
        if let confidence = artifact.confidence {
            dict["confidence"] = .float(confidence)
        }
        if let authority = artifact.provenance.authority {
            dict["provenance"] = .dict(["authority": .string(authority)])
        }
        return .dict(dict)
    }

    public static func contextArtifact(
        from artifact: ContextDigestManifest.Artifact,
        body: String
    ) -> HarnContextArtifact {
        let pathScope = artifact.pathScope == "." ? nil : artifact.pathScope
        let generatedAt = timestampFormatter.string(from: artifact.generatedAt)
        let sourceHashes = artifact.provenanceHashes.flatMap { provenance -> [String] in
            [
                provenance.structureHash.map { "\(provenance.directory):structure:\($0)" },
                provenance.contentHash.map { "\(provenance.directory):content:\($0)" }
            ].compactMap { $0 }
        }
        let metadata: [String: String] = [
            "artifact_file": artifact.file,
            "contract_version": "\(artifact.contractVersion)",
            "generation_model": artifact.generationModel,
            "path_scope": artifact.pathScope
        ]

        return HarnContextArtifact(
            type: "context_artifact",
            schema: artifactSchema,
            id: artifact.id,
            kind: "context_digest",
            title: "Context digest: \(artifact.id)",
            scope: HarnContextArtifactScope(
                path: pathScope,
                paths: artifact.sourceMetadataDirectories,
                repo: nil,
                workspace: nil,
                symbol: nil
            ),
            path: ".burin/context-digests/\(artifact.file)",
            language: artifact.language,
            role: artifact.outputRole,
            task: artifact.outputRole,
            applicability: HarnContextArtifactApplicability(
                roles: [artifact.outputRole],
                tasks: [artifact.outputRole],
                languages: [artifact.language],
                paths: artifact.sourceMetadataDirectories,
                tags: ["context_digest", artifact.outputRole]
            ),
            freshness: artifact.freshness,
            confidence: artifact.confidence,
            provenance: HarnContextArtifactProvenance(
                source: artifact.source,
                authority: "host_generated",
                explanation: "Generated from Burin directory metadata and local codebase facts.",
                observedAt: nil,
                generatedAt: generatedAt,
                upstreamIds: artifact.sourceMetadataDirectories,
                sources: [artifact.source]
            ),
            sourceHashes: sourceHashes,
            tokenEstimate: artifact.tokenCount,
            body: body,
            text: body,
            estimatedTokens: artifact.tokenCount,
            redaction: HarnContextArtifactRedaction(
                sensitivity: "internal",
                classification: "internal",
                redacted: false,
                policy: nil,
                fields: nil,
                notes: nil
            ),
            sensitivity: "internal",
            metadata: metadata
        )
    }

    public static func reminder(for artifact: HarnContextArtifact) -> ReminderSpec? {
        guard let body = encodedBody(for: artifact) else {
            return nil
        }
        let digestKind = artifact.role ?? artifact.kind
        return ReminderSpec(
            contentOrigin: .host,
            body: body,
            tags: ["context_digest", digestKind],
            dedupeKey: "context_digest/\(artifact.id)",
            ttlTurns: nil,
            preserveOnCompact: true,
            propagate: .all,
            roleHint: .system
        )
    }

    private static func encodedBody(for artifact: HarnContextArtifact) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(artifact) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

/// The JSON envelope the `infra/digest-budget` Harn pipeline returns: the kept
/// digest ids the host renders reminders for.
private struct DigestBudgetResult: Decodable {
    let variant: String
    let keptIds: [String]

    private enum CodingKeys: String, SnakeCaseCodingKey { case variant, keptIds }
}
