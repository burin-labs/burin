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
        metadataStore: DirectoryMetadataStore?,
        generatedAt: Date = Date()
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

        let folders = ContextDigestFolders(projectRoot: projectRoot)
        let artifacts = digests.map {
            contextDigestArtifact(
                for: $0,
                fileName: "\($0.id).md",
                generatedAt: generatedAt,
                metadataStore: metadataStore,
                folders: folders
            )
        }
        let manifest = ContextDigestManifest(
            generatedAt: generatedAt,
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
        metadataStore: DirectoryMetadataStore?,
        folders: ContextDigestFolders
    ) -> ContextDigestManifest.Artifact {
        let directories = sourceMetadataDirectories(
            for: digest.sourceDirectories ?? [digest.directory ?? ""],
            metadataStore: metadataStore
        )
        let pathScope = normalizedManifestDirectory(digest.directory ?? "")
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
            pathScope: pathScope,
            language: digest.language,
            outputRole: digest.taskType == "tests" ? "test" : "source",
            contractVersion: metadataStore?.enrichmentContractVersion ?? 0,
            provenanceHashes: provenanceHashes,
            generatedAt: generatedAt,
            confidence: 1.0,
            freshness: "fresh",
            tokenCount: (digest.body.count + 3) / 4,
            sourceMetadataDirectories: directories,
            fileNamesHash: folders.fileNamesHash(describedBy: Set(directories + [pathScope]))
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
        for directories: [String],
        metadataStore: DirectoryMetadataStore?
    ) -> [String] {
        guard let metadataStore, !metadataStore.entries.isEmpty else {
            return ["."]
        }
        let matched = Set(directories.flatMap(metadataStore.lineageDirectories(for:)).map(normalizedManifestDirectory))
        return matched.isEmpty ? directories.map(normalizedManifestDirectory) : matched.sorted()
    }

    private func normalizedManifestDirectory(_ directory: String) -> String {
        let trimmed = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/ \n\t"))
        return trimmed.isEmpty ? "." : trimmed
    }
}
