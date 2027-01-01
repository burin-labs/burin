//
//  ProjectIntakeStatus.swift
//  BurinCore
//
//  Shared factual snapshot of project intake readiness. This keeps CLI,
//  daemon-backed Harn pipelines, and the app UI aligned on what "ready"
//  actually means for a project.
//

import Foundation

public struct ContextDigestInventory: Codable, Equatable, Sendable {
    public let names: [String]
    public let freshNames: [String]
    public let staleNames: [String]

    public var count: Int { names.count }
    public var freshCount: Int { freshNames.count }
    public var staleCount: Int { staleNames.count }

    public static func capture(
        projectRoot: String,
        metadataStore: DirectoryMetadataStore?
    ) -> ContextDigestInventory {
        let digestsDir = (projectRoot as NSString).appendingPathComponent(".burin/context-digests")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: digestsDir)) ?? [])
            .filter { $0.hasSuffix(".md") }
            .sorted()
        guard let manifest = ContextDigestManifest.load(projectRoot: projectRoot) else {
            return ContextDigestInventory(names: names, freshNames: [], staleNames: names)
        }

        guard let metadataStore, !metadataStore.entries.isEmpty else {
            let artifactFiles = manifest.artifacts.map(\.file)
            let folders = ContextDigestFolders(projectRoot: projectRoot)
            if manifest.version == ContextDigestManifest.currentVersion
                && Set(manifest.files) == Set(names)
                && artifactFiles.count == names.count
                && Set(artifactFiles).count == artifactFiles.count
                && Set(artifactFiles) == Set(names)
                && manifest.artifacts.allSatisfy({ $0.isFresh(in: folders) }) {
                return ContextDigestInventory(names: names, freshNames: names, staleNames: [])
            }
            return ContextDigestInventory(names: names, freshNames: [], staleNames: names)
        }

        let freshNames = manifest.currentArtifactFiles(
            for: metadataStore,
            digestNames: names,
            projectRoot: projectRoot
        )
        let freshSet = Set(freshNames)
        let staleNames = names.filter { !freshSet.contains($0) }
        return ContextDigestInventory(names: names, freshNames: freshNames, staleNames: staleNames)
    }
}

public struct ProjectIntakeStatus: Codable, Equatable, Sendable {
    public let hasScanResult: Bool
    /// Nil means a legacy cache has no coverage receipt, not that it is complete.
    public let scanCoverage: ScanCoverage?
    public let fileCount: Int
    public let symbolCount: Int
    public let metadataEntryCount: Int
    public let metadataMissingCount: Int
    public let metadataReadyState: String
    public let metadataStaleCount: Int
    public let metadataGapCount: Int
    public let hasTier2Metadata: Bool
    public let enrichmentFailureCount: Int
    public let contextDigestCount: Int
    public let contextDigestMissingCount: Int
    public let freshContextDigestCount: Int
    public let staleContextDigestCount: Int
    public let skillCount: Int
    public let skillsExist: Bool
    public let skillsReady: Bool
    public let templateCount: Int
    public let templateVersion: Int
    public let templatesReady: Bool

    public init(
        hasScanResult: Bool,
        scanCoverage: ScanCoverage? = .complete,
        fileCount: Int,
        symbolCount: Int,
        metadataEntryCount: Int,
        metadataMissingCount: Int = 0,
        metadataReadyState: String,
        metadataStaleCount: Int = 0,
        metadataGapCount: Int? = nil,
        hasTier2Metadata: Bool,
        enrichmentFailureCount: Int,
        contextDigestCount: Int? = nil,
        contextDigestMissingCount: Int = 0,
        freshContextDigestCount: Int? = nil,
        staleContextDigestCount: Int = 0,
        skillCount: Int,
        skillsReady: Bool? = nil,
        templateCount: Int,
        templateVersion: Int,
        templatesReady: Bool
    ) {
        self.hasScanResult = hasScanResult
        self.scanCoverage = scanCoverage
        self.fileCount = fileCount
        self.symbolCount = symbolCount
        self.metadataEntryCount = metadataEntryCount
        self.metadataMissingCount = metadataMissingCount
        self.metadataReadyState = metadataReadyState
        self.metadataStaleCount = metadataStaleCount
        self.metadataGapCount = metadataGapCount ?? enrichmentFailureCount
        self.hasTier2Metadata = hasTier2Metadata
        self.enrichmentFailureCount = enrichmentFailureCount
        self.contextDigestCount = contextDigestCount ?? skillCount
        self.contextDigestMissingCount = contextDigestMissingCount
        self.freshContextDigestCount = freshContextDigestCount ?? skillCount
        self.staleContextDigestCount = staleContextDigestCount
        self.skillCount = skillCount
        self.skillsExist = (contextDigestCount ?? skillCount) > 0
        self.skillsReady = skillsReady
            ?? (staleContextDigestCount == 0 && Self.contextDigestsAreReady(
                hasScanResult: hasScanResult,
                metadataReadyState: metadataReadyState,
                skillCount: skillCount
            ))
        self.templateCount = templateCount
        self.templateVersion = templateVersion
        self.templatesReady = templatesReady
    }

    public var needsEnrichment: Bool {
        !(metadataReadyState == "enriched"
            || metadataReadyState == "skilled"
            || metadataReadyState == "ready_with_gaps")
    }

    public var hasEnrichmentGaps: Bool {
        enrichmentFailureCount > 0 || metadataReadyState == "ready_with_gaps"
    }

    public var shouldAttemptEnrichment: Bool {
        needsEnrichment || hasEnrichmentGaps
    }

    public var executionReadiness: String {
        if hasScanResult
            && scanCoverage == .complete
            && metadataEntryCount > 0
            && metadataStaleCount == 0
            && !shouldAttemptEnrichment
            && !hasEnrichmentGaps
            && skillsReady
            && templatesReady {
            return "ready"
        }
        if hasScanResult && metadataEntryCount > 0 && metadataStaleCount == 0 && hasEnrichmentGaps {
            return "ready_with_gaps"
        }
        if hasScanResult && metadataEntryCount > 0 && metadataStaleCount == 0
            && scanCoverage != .complete && !shouldAttemptEnrichment
            && skillsReady && templatesReady {
            return "ready_with_gaps"
        }
        return "blocked"
    }

    public var readyForExecution: Bool {
        executionReadiness == "ready"
    }

    public static func capture(
        projectRoot: String,
        scanResult: ScanResult?,
        metadataStore: DirectoryMetadataStore? = nil,
        contextDigests knownDigests: ContextDigestInventory? = nil
    ) -> ProjectIntakeStatus {
        let store = metadataStore ?? DirectoryMetadataStore.load(from: projectRoot) ?? DirectoryMetadataStore()
        let templateLibrary = TemplateLibrary.load(from: projectRoot)

        let metadataReadyState = store.effectiveReadyState()
        let contextDigests = knownDigests ?? ContextDigestInventory.capture(
            projectRoot: projectRoot,
            metadataStore: store
        )
        let metadataStaleCount = staleMetadataEntryCount(store: store, scanResult: scanResult)
        let skillCount = contextDigests.freshCount
        let hasUsableScanResult = scanResult != nil && scanResult?.scanCoverage != .unavailable
        let skillsReady = contextDigests.staleCount == 0 && Self.contextDigestsAreReady(
            hasScanResult: hasUsableScanResult,
            metadataReadyState: metadataReadyState,
            skillCount: skillCount
        )

        return ProjectIntakeStatus(
            hasScanResult: hasUsableScanResult,
            scanCoverage: scanResult?.scanCoverage,
            fileCount: scanResult?.project.totalFiles ?? 0,
            symbolCount: scanResult?.symbols.count ?? 0,
            metadataEntryCount: store.entries.count,
            metadataMissingCount: store.entries.isEmpty ? 1 : 0,
            metadataReadyState: metadataReadyState,
            metadataStaleCount: metadataStaleCount,
            metadataGapCount: store.enrichmentFailureCount,
            hasTier2Metadata: store.hasTier2EnrichmentData,
            enrichmentFailureCount: store.enrichmentFailureCount,
            contextDigestCount: contextDigests.count,
            contextDigestMissingCount: contextDigests.names.isEmpty ? 1 : 0,
            freshContextDigestCount: contextDigests.freshCount,
            staleContextDigestCount: contextDigests.staleCount,
            skillCount: skillCount,
            skillsReady: skillsReady,
            templateCount: templateLibrary.manifest.templates.count,
            templateVersion: templateLibrary.manifest.version,
            templatesReady: templatesAreReady(templateLibrary)
        )
    }

    public static func generatedContextDigestCount(projectRoot: String) -> Int {
        let store = DirectoryMetadataStore.load(from: projectRoot)
        return ContextDigestInventory.capture(projectRoot: projectRoot, metadataStore: store).freshCount
    }

    public static func staleGeneratedContextDigestCount(projectRoot: String) -> Int {
        let store = DirectoryMetadataStore.load(from: projectRoot)
        return ContextDigestInventory.capture(projectRoot: projectRoot, metadataStore: store).staleCount
    }

    public static func contextDigestsAreReady(
        hasScanResult: Bool,
        metadataReadyState: String,
        skillCount: Int
    ) -> Bool {
        guard hasScanResult, skillCount > 0 else {
            return false
        }
        return metadataReadyState == "enriched"
            || metadataReadyState == "skilled"
            || metadataReadyState == "ready_with_gaps"
    }

    public static func templatesAreReady(_ library: TemplateLibrary) -> Bool {
        let manifest = library.manifest
        guard manifest.version >= TemplateManifest.currentVersion else {
            return false
        }
        guard !manifest.templates.isEmpty else {
            return false
        }
        return !manifest.templates.contains { template in
            guard template.scope == .file else {
                return false
            }
            let sampleFile = template.sampleFile ?? ""
            return sampleFile.isEmpty
        }
    }

    private static func staleMetadataEntryCount(
        store: DirectoryMetadataStore,
        scanResult: ScanResult?
    ) -> Int {
        guard let scanResult, !store.entries.isEmpty else {
            return 0
        }
        return store.generatedAt < scanResult.project.lastScannedAt.addingTimeInterval(-1)
            ? store.entries.count
            : 0
    }
}
