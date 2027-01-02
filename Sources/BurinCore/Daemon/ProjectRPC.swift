//
//  ProjectRPC.swift
//  BurinCore
//
//  Shared primitive `project.*` RPC surface for metadata, enrichment artifacts,
//  and deterministic project indexes exposed by the workspace daemon.
//

import Foundation

public enum ProjectRPC {
    public static func handle(
        op: String,
        args: [String: ACPValue],
        projectRoot: String,
        metadataManager: MetadataManager,
        scanResultProvider: @escaping @Sendable () -> ScanResult?
    ) async -> ACPValue {
        if let metadataResult = handleMetadataOp(op: op, args: args, metadataManager: metadataManager) {
            return metadataResult
        }

        switch op {
        case "compute_content_hash":
            return computeContentHash(args: args, projectRoot: projectRoot)
        case "generate_skills":
            return await generateSkills(
                projectRoot: projectRoot,
                metadataManager: metadataManager,
                scanResultProvider: scanResultProvider
            )
        case "generate_templates":
            return await generateTemplates(projectRoot: projectRoot, scanResultProvider: scanResultProvider)
        case "file_index":
            return fileIndex(scanResultProvider: scanResultProvider)
        case "symbol_index":
            return symbolIndex(scanResultProvider: scanResultProvider)
        case "symbol_rank":
            return symbolRank(args: args, scanResultProvider: scanResultProvider)
        case "symbol_similarity":
            return symbolSimilarity(args: args)
        case "topology":
            return topology(metadataManager: metadataManager)
        case "intake_status":
            return intakeStatus(
                projectRoot: projectRoot,
                metadataManager: metadataManager,
                scanResultProvider: scanResultProvider
            )
        case "ensure_enriched":
            return await ensureEnriched(
                projectRoot: projectRoot,
                metadataManager: metadataManager,
                scanResultProvider: scanResultProvider
            )
        default:
            return .object(["error": .string("unknown project op: \(op)"), "is_error": .bool(true)])
        }
    }

    private static func handleMetadataOp(
        op: String,
        args: [String: ACPValue],
        metadataManager: MetadataManager
    ) -> ACPValue? {
        switch op {
        case "metadata_get":
            return metadataGet(args: args, metadataManager: metadataManager)
        case "metadata_inspect":
            return metadataInspect(args: args, metadataManager: metadataManager)
        case "metadata_set":
            return metadataSet(args: args, metadataManager: metadataManager)
        case "metadata_save":
            return metadataSave(metadataManager: metadataManager)
        case "metadata_stale":
            return metadataStale(metadataManager: metadataManager)
        case "metadata_refresh_hashes":
            return metadataRefreshHashes(metadataManager: metadataManager)
        default:
            return nil
        }
    }

    private static func metadataGet(
        args: [String: ACPValue],
        metadataManager: MetadataManager
    ) -> ACPValue {
        let dir = args["dir"]?.stringValue ?? ""
        let namespace = args["namespace"]?.stringValue
        let metadata = metadataManager.metadataStore.resolve(directory: dir)

        if let namespace {
            guard let fields = metadata.namespace(namespace) else {
                return .null
            }
            return .object(fields.mapValues(\.asACPValue))
        }

        return .object(metadata.namespaces.mapValues { .object($0.mapValues(\.asACPValue)) })
    }

    private static func metadataInspect(
        args: [String: ACPValue],
        metadataManager: MetadataManager
    ) -> ACPValue {
        let dir = args["dir"]?.stringValue ?? ""
        let namespace = args["namespace"]?.stringValue ?? ""
        let key = args["key"]?.stringValue
        return .object(
            metadataInspectPayload(
                dir: dir,
                namespace: namespace,
                key: key,
                metadataManager: metadataManager
            )
        )
    }

    static func metadataInspectPayload(
        dir: String,
        namespace: String,
        key: String?,
        metadataManager: MetadataManager
    ) -> [String: ACPValue] {
        let resolved = metadataManager.metadataStore.resolve(directory: dir)
        let originDir = metadataManager.metadataStore.originDirectory(
            for: dir,
            namespace: namespace,
            key: key
        )
        let inspectionDir = originDir ?? dir
        let missingStructureHash = resolved.structureHash == nil
        let missingContentHash = resolved.contentHash == nil
        let changeTier: MetadataChangeTier
        if !missingStructureHash && !missingContentHash {
            changeTier = metadataManager.classifyChange(directory: inspectionDir)
        } else {
            changeTier = .none
        }

        var payload: [String: ACPValue] = [
            "dir": .string(dir),
            "namespace": .string(namespace),
            "origin_dir": originDir.map(ACPValue.string) ?? .null,
            "inspected_dir": .string(inspectionDir),
            "missing_structure_hash": .bool(missingStructureHash),
            "missing_content_hash": .bool(missingContentHash),
            "stale_tier1": .bool(changeTier == .structure || changeTier == .content),
            "stale_tier2": .bool(changeTier == .content),
            "has_enriched_at": .bool(resolved.enrichedAt != nil),
            "enriched_at_ms": resolved.enrichedAt.map {
                .double($0.timeIntervalSince1970 * 1000)
            } ?? .null,
            "structure_hash": resolved.structureHash.map(ACPValue.string) ?? .null,
            "content_hash": resolved.contentHash.map(ACPValue.string) ?? .null
        ]

        if !namespace.isEmpty {
            let resolvedFields = resolved.namespace(namespace) ?? [:]
            payload["resolved"] = .object(resolvedFields.mapValues(\.asACPValue))
            if let originDir,
               let originFields = metadataManager.metadataStore.entries[originDir]?.namespace(namespace) {
                payload["origin"] = .object(originFields.mapValues(\.asACPValue))
            } else {
                payload["origin"] = .null
            }
        } else {
            payload["resolved"] = .object(resolved.namespaces.mapValues { .object($0.mapValues(\.asACPValue)) })
            payload["origin"] = .null
        }

        return payload
    }

    private static func metadataSet(
        args: [String: ACPValue],
        metadataManager: MetadataManager
    ) -> ACPValue {
        let dir = args["dir"]?.stringValue ?? ""
        let namespace = args["namespace"]?.stringValue ?? ""
        let value = args["value"] ?? .null
        guard !namespace.isEmpty else {
            return .null
        }

        var data: [String: MetadataValue] = [:]
        if let dict = value.objectValue {
            for (key, item) in dict {
                data[key] = MetadataValue(from: item)
            }
        } else if let strValue = value.stringValue {
            data[namespace] = .string(strValue)
        }
        guard !data.isEmpty else {
            return .null
        }

        metadataManager.set(directory: dir, namespace: namespace, data: data)
        return .null
    }

    private static func metadataSave(metadataManager: MetadataManager) -> ACPValue {
        do {
            try metadataManager.save()
            return .null
        } catch {
            return .object(["error": .string(MetadataNotSaved(cause: error).localizedDescription), "is_error": .bool(true)])
        }
    }

    private static func metadataStale(metadataManager: MetadataManager) -> ACPValue {
        var tier1 = Set(metadataManager.staleTier1)
        var tier2 = Set(metadataManager.staleTier2)

        for directory in metadataManager.metadataStore.entries.keys {
            switch metadataManager.classifyChange(directory: directory) {
            case .content:
                tier1.insert(directory)
                tier2.insert(directory)
            case .structure:
                tier1.insert(directory)
            case .none:
                break
            }
        }

        return .object([
            "any_stale": .bool(!tier1.isEmpty || !tier2.isEmpty),
            "tier1": .array(tier1.sorted().map { .string($0) }),
            "tier2": .array(tier2.sorted().map { .string($0) })
        ])
    }

    private static func metadataRefreshHashes(metadataManager: MetadataManager) -> ACPValue {
        metadataManager.refreshStaleHashes()
        return .null
    }

    private static func computeContentHash(
        args: [String: ACPValue],
        projectRoot: String
    ) -> ACPValue {
        let dir = args["dir"]?.stringValue ?? ""
        let fullDir = resolvePath(dir, root: projectRoot)
        return .string(MetadataManager.computeContentHash(directory: fullDir))
    }

    private static func generateSkills(
        projectRoot: String,
        metadataManager: MetadataManager,
        scanResultProvider: @escaping @Sendable () -> ScanResult?
    ) async -> ACPValue {
        MetadataStorage.shared.invalidateCache(for: projectRoot)
        let freshStore = DirectoryMetadataStore.load(from: projectRoot) ?? metadataManager.metadataStore
        metadataManager.metadataStore = freshStore
        let generator = ContextDigestGenerator(projectRoot: projectRoot)
        let digests = await generator.generateContextDigests(
            metadataStore: freshStore,
            behaviorNotes: [:],
            scanResult: scanResultProvider()
        )
        return .int(digests.count)
    }

    private static func generateTemplates(
        projectRoot: String,
        scanResultProvider: @escaping @Sendable () -> ScanResult?
    ) async -> ACPValue {
        guard let scanResult = scanResultProvider() else {
            return .int(0)
        }

        let library = TemplateLibrary(projectRoot: projectRoot)
        let discovery = TemplateDiscovery(projectRoot: projectRoot)
        await discovery.discover(
            scanResult: scanResult,
            library: library,
            mode: .deterministicOnly
        )
        try? library.save()
        return .int(library.manifest.templates.count)
    }

    private static func fileIndex(scanResultProvider: @escaping @Sendable () -> ScanResult?) -> ACPValue {
        guard let scanResult = scanResultProvider() else {
            return .array([])
        }
        var entries: [ACPValue] = []

        for folder in scanResult.folders {
            let basename = (folder.relativePath as NSString).lastPathComponent
            entries.append(.object([
                "path": .string(folder.relativePath),
                "basename": .string(basename),
                "is_dir": .bool(true)
            ]))
        }

        for file in scanResult.files {
            var payload: [String: ACPValue] = [
                "path": .string(file.relativePath),
                "basename": .string(file.fileName),
                "is_dir": .bool(false),
                "size_bytes": .int(file.sizeBytes),
                "last_modified_ms": .double(file.lastModified.timeIntervalSince1970 * 1000)
            ]
            payload["last_commit_ms"] = file.lastCommitDate.map {
                .double($0.timeIntervalSince1970 * 1000)
            } ?? .null
            entries.append(.object(payload))
        }

        let sortedEntries = entries.sorted { lhs, rhs in
            let left = lhs.objectValue?["path"]?.stringValue ?? ""
            let right = rhs.objectValue?["path"]?.stringValue ?? ""
            return left < right
        }
        return .array(sortedEntries)
    }

    private static func symbolIndex(scanResultProvider: @escaping @Sendable () -> ScanResult?) -> ACPValue {
        guard let scanResult = scanResultProvider() else {
            return .array([])
        }
        return .array(scanResult.symbols.map { $0.projectHostPayload() })
    }

    private static func symbolRank(
        args: [String: ACPValue],
        scanResultProvider: @escaping @Sendable () -> ScanResult?
    ) -> ACPValue {
        guard let scanResult = scanResultProvider() else {
            return .array([])
        }
        let task = args["task"]?.stringValue ?? ""
        let maxResults = args["max_results"]?.intValue ?? 24
        let deprioritizeTests = args["deprioritize_tests"]?.boolValue ?? true
        let ranked = SymbolRelevance.rank(
            task: task,
            symbols: scanResult.symbols,
            maxResults: max(1, maxResults),
            deprioritizeTests: deprioritizeTests
        )
        return .array(ranked.map {
            $0.symbol.projectHostPayload(score: $0.score, matchedKeywords: Array($0.matchedKeywords))
        })
    }

    private static func symbolSimilarity(args: [String: ACPValue]) -> ACPValue {
        let a = args["a"]?.stringValue ?? ""
        let b = args["b"]?.stringValue ?? ""
        guard !a.isEmpty, !b.isEmpty else {
            return .double(0)
        }
        return .double(SymbolRelevance.similarity(a, b))
    }

    private static func topology(metadataManager: MetadataManager) -> ACPValue {
        let resolved = metadataManager.metadataStore.resolve(directory: "")
        guard let fields = resolved.namespace(MetadataNamespace.topology) else {
            return .object([:])
        }
        return .object(fields.mapValues(\.asACPValue))
    }

    private static func ensureEnriched(
        projectRoot: String,
        metadataManager: MetadataManager,
        scanResultProvider: @escaping @Sendable () -> ScanResult?
    ) async -> ACPValue {
        let initialStatus = ProjectIntakeStatus.capture(
            projectRoot: projectRoot,
            scanResult: scanResultProvider(),
            metadataStore: metadataManager.metadataStore
        )
        guard !initialStatus.needsEnrichment else {
            return .string("needs_enrichment")
        }

        if initialStatus.hasEnrichmentGaps {
            if !initialStatus.skillsReady {
                _ = await generateSkills(
                    projectRoot: projectRoot,
                    metadataManager: metadataManager,
                    scanResultProvider: scanResultProvider
                )
            }
            if !initialStatus.templatesReady {
                _ = await generateTemplates(projectRoot: projectRoot, scanResultProvider: scanResultProvider)
            }
            return .string("ready_with_gaps")
        }

        if !initialStatus.skillsReady {
            _ = await generateSkills(
                projectRoot: projectRoot,
                metadataManager: metadataManager,
                scanResultProvider: scanResultProvider
            )
        }
        if !initialStatus.templatesReady {
            _ = await generateTemplates(projectRoot: projectRoot, scanResultProvider: scanResultProvider)
        }
        let finalStatus = ProjectIntakeStatus.capture(
            projectRoot: projectRoot,
            scanResult: scanResultProvider(),
            metadataStore: metadataManager.metadataStore
        )
        return .bool(finalStatus.readyForExecution)
    }

    private static func intakeStatus(
        projectRoot: String,
        metadataManager: MetadataManager,
        scanResultProvider: @escaping @Sendable () -> ScanResult?
    ) -> ACPValue {
        let scanResult = scanResultProvider()
        return ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            scanResult: scanResult,
            metadataStore: metadataManager.metadataStore
        ).intakeStatusACP()
    }

    private static func resolvePath(_ path: String, root: String) -> String {
        guard !path.isEmpty else {
            return root
        }
        if path.hasPrefix("/") {
            return path
        }
        return (root as NSString).appendingPathComponent(path)
    }
}
