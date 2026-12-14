//
//  PersonaFixtureRunner.swift
//  BurinCore
//
//  Runs a persona's bundled fixture against its Harn pipeline, captures the
//  transcript / handoffs / cost / receipt, and applies the manifest's
//  redaction policy before returning the result. The manager UI calls this
//  for the "Run fixture locally" flow described in the persona-manager spec.
//
//  Pipeline execution itself is delegated through `PersonaPipelineExecuting`
//  so the runner can be exercised in tests without spinning up the real
//  Harn VM bridge.
//

import Foundation

public protocol PersonaPipelineExecuting: Sendable {
    /// Execute the named pipeline with the given input and return the
    /// captured run record. Implementations may run real Harn or a stub.
    func run(
        pipeline: String,
        input: HarnValue,
        manifest: PersonaManifest
    ) async throws -> PersonaPipelineRunRecord
}

public struct PersonaPipelineRunRecord: Equatable, Sendable {
    public var status: String
    public var visibleText: String
    public var metadata: HarnValue
    public var transcript: [PersonaTranscriptLine]
    public var costUSD: Double?
    public var tokensIn: Int?
    public var tokensOut: Int?
    public var startedAt: Date
    public var endedAt: Date

    public init(
        status: String,
        visibleText: String,
        metadata: HarnValue,
        transcript: [PersonaTranscriptLine],
        costUSD: Double?,
        tokensIn: Int?,
        tokensOut: Int?,
        startedAt: Date,
        endedAt: Date
    ) {
        self.status = status
        self.visibleText = visibleText
        self.metadata = metadata
        self.transcript = transcript
        self.costUSD = costUSD
        self.tokensIn = tokensIn
        self.tokensOut = tokensOut
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

public struct PersonaTranscriptLine: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        case start
        case event
        case classification
        case action
        case handoff
        case info
        case warning
        case complete
    }

    public let id: UUID
    public let kind: Kind
    public let text: String
    public let timestamp: Date

    public init(id: UUID = UUID(), kind: Kind, text: String, timestamp: Date = Date()) {
        self.id = id
        self.kind = kind
        self.text = text
        self.timestamp = timestamp
    }
}

public struct PersonaFixtureRunResult: Equatable, Sendable {
    public let manifestId: String
    public let fixtureName: String
    public let status: String
    public let summary: String
    public let transcript: [PersonaTranscriptLine]
    public let handoffs: [PersonaHandoffSnapshot]
    public let receipt: HarnValue
    public let estimatedCostCents: Int?
    public let actualCostCents: Int?
    public let durationSeconds: Double

    public init(
        manifestId: String,
        fixtureName: String,
        status: String,
        summary: String,
        transcript: [PersonaTranscriptLine],
        handoffs: [PersonaHandoffSnapshot],
        receipt: HarnValue,
        estimatedCostCents: Int?,
        actualCostCents: Int?,
        durationSeconds: Double
    ) {
        self.manifestId = manifestId
        self.fixtureName = fixtureName
        self.status = status
        self.summary = summary
        self.transcript = transcript
        self.handoffs = handoffs
        self.receipt = receipt
        self.estimatedCostCents = estimatedCostCents
        self.actualCostCents = actualCostCents
        self.durationSeconds = durationSeconds
    }
}

public struct PersonaHandoffSnapshot: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let payload: HarnValue

    public init(id: String, name: String, payload: HarnValue) {
        self.id = id
        self.name = name
        self.payload = payload
    }
}

public enum PersonaFixtureRunError: Error, LocalizedError, Equatable {
    case fixtureNotFound(String)
    case executorMissing
    case pipelineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fixtureNotFound(let name):
            return "Fixture '\(name)' not found on this persona"
        case .executorMissing:
            return "No pipeline executor was provided to PersonaFixtureRunner"
        case .pipelineFailed(let why):
            return "Pipeline execution failed: \(why)"
        }
    }
}

public final class PersonaFixtureRunner: @unchecked Sendable {
    private let executor: PersonaPipelineExecuting
    private let clock: () -> Date

    public init(
        executor: PersonaPipelineExecuting,
        clock: @escaping () -> Date = Date.init
    ) {
        self.executor = executor
        self.clock = clock
    }

    public func run(
        manifest: PersonaManifest,
        fixtureNamed name: String
    ) async throws -> PersonaFixtureRunResult {
        guard let fixture = manifest.fixtures.first(where: { $0.name == name }) else {
            throw PersonaFixtureRunError.fixtureNotFound(name)
        }

        let started = clock()
        let record: PersonaPipelineRunRecord
        do {
            record = try await executor.run(
                pipeline: manifest.pipeline,
                input: fixture.payload,
                manifest: manifest
            )
        } catch {
            throw PersonaFixtureRunError.pipelineFailed(String(describing: error))
        }
        let ended = clock()

        let handoffs = extractHandoffs(from: record.metadata, manifest: manifest)
        let redactedReceipt = applyRedaction(
            to: record.metadata,
            paths: manifest.receipts.redactPaths
        )
        let actualCostCents: Int? = record.costUSD.map { Int(($0 * 100).rounded()) }

        return PersonaFixtureRunResult(
            manifestId: manifest.id,
            fixtureName: fixture.name,
            status: record.status,
            summary: record.visibleText,
            transcript: record.transcript,
            handoffs: handoffs,
            receipt: redactedReceipt,
            estimatedCostCents: fixture.estimatedCostCents,
            actualCostCents: actualCostCents,
            durationSeconds: ended.timeIntervalSince(started)
        )
    }

    // MARK: - Helpers

    /// Pulls handoff snapshots out of the run-record metadata. Personas
    /// declare handoff names in the manifest; the runner looks for matching
    /// keys under `metadata.handoffs.<name>`.
    private func extractHandoffs(
        from metadata: HarnValue,
        manifest: PersonaManifest
    ) -> [PersonaHandoffSnapshot] {
        guard case .dict(let topLevel) = metadata,
              case .dict(let handoffs) = topLevel["handoffs"] ?? .nilValue else {
            return []
        }
        return manifest.handoffs.compactMap { declared in
            guard let payload = handoffs[declared.name] else { return nil }
            return PersonaHandoffSnapshot(
                id: declared.name,
                name: declared.name,
                payload: payload
            )
        }
    }

    /// Walk dot-separated JSON paths and replace matching leaf values with
    /// `"[redacted]"`. Used for stripping tokens / secrets from receipts
    /// before they're surfaced to the UI or persisted.
    public func applyRedaction(to value: HarnValue, paths: [String]) -> HarnValue {
        guard !paths.isEmpty else { return value }
        var result = value
        for path in paths {
            let segments = path.split(separator: ".").map(String.init)
            result = redact(value: result, segments: segments)
        }
        return result
    }

    private func redact(value: HarnValue, segments: [String]) -> HarnValue {
        guard !segments.isEmpty else {
            return .string("[redacted]")
        }
        guard case .dict(var dict) = value else { return value }
        let head = segments[0]
        let tail = Array(segments.dropFirst())
        if head == "*" {
            for key in dict.keys {
                dict[key] = redact(value: dict[key]!, segments: tail)
            }
        } else if let inner = dict[head] {
            dict[head] = redact(value: inner, segments: tail)
        }
        return .dict(dict)
    }
}

// MARK: - Stub executor for tests / preview

/// A simple in-process executor that returns a canned run record. Used by
/// tests and SwiftUI previews. Real fixture runs go through the Harn VM
/// bridge via `HarnPersonaPipelineExecutor`.
public final class StubPersonaPipelineExecutor: PersonaPipelineExecuting, @unchecked Sendable {
    public typealias Handler = @Sendable (String, HarnValue, PersonaManifest) async throws -> PersonaPipelineRunRecord

    private let handler: Handler

    public init(handler: @escaping Handler) {
        self.handler = handler
    }

    public func run(
        pipeline: String,
        input: HarnValue,
        manifest: PersonaManifest
    ) async throws -> PersonaPipelineRunRecord {
        try await handler(pipeline, input, manifest)
    }
}
