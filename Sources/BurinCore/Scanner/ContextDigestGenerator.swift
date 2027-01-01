//
//  ContextDigestGenerator.swift
//  BurinCore
//
//  Thin host adapter for Harn-owned deterministic context-digest synthesis.
//  Burin resolves product metadata, forwards scanner facts, and persists the
//  returned closed records. Markdown and language policy live in Harn.
//

import Foundation

public enum ContextDigestSynthesisResult: Sendable {
    case digests([ContextDigest])
    case unavailable
}

/// The production/test seam for Harn-owned synthesis.
public protocol ContextDigestSynthesizing: Sendable {
    func synthesize(
        projectRoot: String,
        input: HarnValue,
        scanResult: ScanResult?
    ) async -> ContextDigestSynthesisResult
}

public struct HarnContextDigestSynthesizer: ContextDigestSynthesizing {
    public static let pipelineName = "infra/context-digest-synthesis"

    private struct Envelope: Decodable {
        let digests: [HarnContextDigestRecord]
    }

    public init() {}

    public func synthesize(
        projectRoot: String,
        input: HarnValue,
        scanResult: ScanResult?
    ) async -> ContextDigestSynthesisResult {
        let runner = LightweightPipelineRunner(
            projectRoot: projectRoot,
            scanResult: scanResult
        )
        guard let result = try? await runner.run(
            pipeline: Self.pipelineName,
            input: input,
            timeout: 30
        ),
        let data = result.data(using: .utf8),
        let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            return .unavailable
        }
        return .digests(envelope.digests.map(\.contextDigest))
    }
}

private struct HarnContextDigestRecord: Decodable {
    let id: String
    let name: String
    let language: String
    let taskType: String
    let directory: String?
    let sourceDirectories: [String]?
    let body: String
    let testCommand: String?

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case id, name, language, directory, sourceDirectories, body, taskType, testCommand
    }

    var contextDigest: ContextDigest {
        ContextDigest(
            id: id,
            name: name,
            language: language,
            taskType: taskType,
            directory: directory,
            sourceDirectories: sourceDirectories,
            body: body,
            testCommand: testCommand
        )
    }
}

public final class ContextDigestGenerator {
    private let projectRoot: String
    private let digestsDir: String
    private let synthesizer: any ContextDigestSynthesizing

    public init(
        projectRoot: String,
        synthesizer: any ContextDigestSynthesizing = HarnContextDigestSynthesizer()
    ) {
        self.projectRoot = projectRoot
        self.synthesizer = synthesizer
        self.digestsDir = (try? BurinGitignoreManager.ensureProjectBurinSubdirectory(
            projectRoot: projectRoot,
            relativePath: "context-digests"
        )) ?? (projectRoot as NSString).appendingPathComponent(".burin/context-digests")
    }

    /// Ask Harn to synthesize digest records, then atomically reconcile the
    /// product-owned files and manifest. A pipeline failure preserves the last
    /// known-good projection instead of deleting it as if the empty set were valid.
    @discardableResult
    public func generateContextDigests(
        metadataStore: DirectoryMetadataStore?,
        behaviorNotes: [String: [String]],
        scanResult: ScanResult?
    ) async -> [ContextDigest] {
        // A file edited after the scan is not in the summary, so the summary is
        // as old as its scan.
        var factsReadAt = Date()
        if let scannedAt = scanResult?.project.lastScannedAt, scannedAt > .distantPast {
            factsReadAt = min(factsReadAt, scannedAt)
        }
        let input = Self.synthesisInput(
            metadataStore: metadataStore,
            behaviorNotes: behaviorNotes,
            scanResult: scanResult
        )
        switch await synthesizer.synthesize(
            projectRoot: projectRoot,
            input: input,
            scanResult: scanResult
        ) {
        case .unavailable:
            return []
        case .digests(let digests):
            ContextDigestFileSyncer(projectRoot: projectRoot, digestsDir: digestsDir)
                .sync(digests, metadataStore: metadataStore, generatedAt: factsReadAt)
            return digests
        }
    }

    static func synthesisInput(
        metadataStore: DirectoryMetadataStore?,
        behaviorNotes: [String: [String]],
        scanResult: ScanResult?
    ) -> HarnValue {
        let entries = (metadataStore?.entries.keys.sorted() ?? []).map { directory in
            let metadata = metadataStore?.resolve(directory: directory) ?? DirectoryMetadata()
            return HarnValue.dict([
                "directory": .string(directory),
                "metadata": .dict([
                    "namespaces": .dict(metadata.namespaces.mapValues { namespace in
                        .dict(namespace.mapValues(\.asHarnValue))
                    })
                ])
            ])
        }
        let files = (scanResult?.files ?? [])
            .sorted { $0.relativePath < $1.relativePath }
            .map { file in
                let pathExtension = (file.fileName as NSString).pathExtension
                return HarnValue.dict([
                    "path": .string(file.relativePath),
                    "extension": .string(pathExtension.isEmpty ? file.language : pathExtension)
                ])
            }
        return .dict([
            "entries": .list(entries),
            "files": .list(files),
            "behavior_notes": .dict(behaviorNotes.mapValues { notes in
                .list(notes.map { .string($0) })
            })
        ])
    }
}
