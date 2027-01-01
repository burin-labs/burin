//
//  ContextDigestFileSyncer.swift
//  BurinCore
//
//  Product-owned persistence for Harn-synthesized context digest records.
//

import Foundation

struct ContextDigestFileSyncer {
    let projectRoot: String
    let digestsDir: String

    func sync(
        _ digests: [ContextDigest],
        metadataStore: DirectoryMetadataStore?
    ) {
        guard ProjectHousekeeping.link(on: ".burin/context-digests", in: projectRoot) == nil else { return }
        let expectedNames = digests.map { "\($0.id).md" }.sorted()
        let expectedNameSet = Set(expectedNames)

        if let existing = try? FileManager.default.contentsOfDirectory(atPath: digestsDir) {
            for name in existing where name.hasSuffix(".md") && !expectedNameSet.contains(name) {
                try? ProjectHousekeeping.removeFile(".burin/context-digests/\(name)", in: projectRoot)
            }
        }

        for digest in digests {
            saveContextDigest(digest)
        }

        let generatedAt = Date()
        let artifacts = digests.map {
            contextDigestArtifact(
                for: $0,
                fileName: "\($0.id).md",
                generatedAt: generatedAt,
                metadataStore: metadataStore
            )
        }
        let manifest = ContextDigestManifest(
            generatedAt: generatedAt,
            metadataGeneratedAt: metadataStore?.generatedAt,
            enrichmentContractVersion: metadataStore?.enrichmentContractVersion ?? 0,
            files: expectedNames,
            artifacts: artifacts
        )
        try? manifest.save(projectRoot: projectRoot)
    }

    private func saveContextDigest(_ digest: ContextDigest) {
        let path = (digestsDir as NSString).appendingPathComponent("\(digest.id).md")
        try? digest.body.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func contextDigestArtifact(
        for digest: ContextDigest,
        fileName: String,
        generatedAt: Date,
        metadataStore: DirectoryMetadataStore?
    ) -> ContextDigestManifest.Artifact {
        let directories = sourceMetadataDirectories(for: digest.directory, metadataStore: metadataStore)
        let provenanceHashes = directories.map { directory in
            let metadata = metadataEntry(for: directory, in: metadataStore)
            return ContextDigestManifest.ProvenanceHash(
                directory: directory,
                structureHash: metadata?.structureHash,
                contentHash: metadata?.contentHash
            )
        }

        return ContextDigestManifest.Artifact(
            id: digest.id,
            file: fileName,
            pathScope: digest.directory ?? ".",
            language: digest.language,
            outputRole: digest.taskType == "tests" ? "test" : "source",
            contractVersion: metadataStore?.enrichmentContractVersion ?? 0,
            provenanceHashes: provenanceHashes,
            generatedAt: generatedAt,
            confidence: 1.0,
            freshness: "fresh",
            tokenCount: (digest.body.count + 3) / 4,
            sourceMetadataDirectories: directories
        )
    }

    private func metadataEntry(
        for directory: String,
        in metadataStore: DirectoryMetadataStore?
    ) -> DirectoryMetadata? {
        guard let metadataStore else { return nil }
        let normalized = normalizedManifestDirectory(directory)
        if normalized == "." {
            return metadataStore.entries[""] ?? metadataStore.entries["."]
        }
        return metadataStore.entries[normalized]
    }

    private func sourceMetadataDirectories(
        for directory: String?,
        metadataStore: DirectoryMetadataStore?
    ) -> [String] {
        guard let metadataStore, !metadataStore.entries.isEmpty else {
            return ["."]
        }
        let matched = metadataStore.lineageDirectories(for: directory ?? "")
            .map(normalizedManifestDirectory)
        if !matched.isEmpty {
            return matched
        }

        let descendants = descendantMetadataDirectories(of: directory ?? "", in: metadataStore)
        if !descendants.isEmpty {
            return descendants
        }
        return [normalizedManifestDirectory(directory ?? "")]
    }

    private func descendantMetadataDirectories(
        of directory: String,
        in metadataStore: DirectoryMetadataStore
    ) -> [String] {
        let normalized = normalizedManifestDirectory(directory)
        return metadataStore.entries.keys.compactMap { key in
            let candidate = normalizedManifestDirectory(key)
            guard candidate != "." else { return nil }
            if normalized == "." || candidate == normalized || candidate.hasPrefix("\(normalized)/") {
                return candidate
            }
            return nil
        }
        .sorted()
    }

    private func normalizedManifestDirectory(_ directory: String) -> String {
        let trimmed = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/ \n\t"))
        return trimmed.isEmpty ? "." : trimmed
    }
}
