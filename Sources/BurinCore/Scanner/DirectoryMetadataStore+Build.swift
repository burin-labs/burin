//
//  DirectoryMetadataStore+Build.swift
//  BurinCore
//
//  Deterministic Tier 1 build pipeline: turn a ScanResult into a
//  DirectoryMetadataStore by extracting type names, public signatures,
//  imports, dependencies, and the workspace topology. No LLM cost.
//

import Foundation

extension DirectoryMetadataStore {

    /// Build a metadata store deterministically from scanner output.
    /// Extracts type names, public signatures, and import patterns — no LLM cost.
    /// Build Tier 1 (deterministic) metadata from scan results.
    /// If an existing store is provided, merges Tier 1 namespaces into it
    /// without overwriting Tier 2 (LLM-enriched) data like isTestDirectory,
    /// test/framework, codebase/codePatterns, etc.
    public static func build(
        from completeResult: ScanResult,
        mergeInto existing: DirectoryMetadataStore? = nil
    ) -> DirectoryMetadataStore {
        // Signatures and imports are lines of a file, and a folder's description may quote them.
        var scanResult = completeResult
        scanResult.leaveOutKeptBackText()
        var store = existing ?? DirectoryMetadataStore()

        var dirSymbols: [String: [SymbolRecord]] = [:]
        for sym in scanResult.symbols {
            let dir = (sym.filePath as NSString).deletingLastPathComponent
            dirSymbols[dir, default: []].append(sym)
        }

        for (dir, syms) in dirSymbols {
            var meta = store.entries[dir] ?? DirectoryMetadata()
            buildDirectoryEntry(into: &meta, dir: dir, syms: syms, scanResult: scanResult)
            if !meta.isEmpty {
                store.entries[dir] = meta
            }
        }

        Self.extractTopology(from: scanResult, into: &store)
        Self.extractDependencies(from: scanResult, into: &store)

        // Set readyState — only advance to "scanned" if not already past that
        var root = store.entries[""] ?? DirectoryMetadata()
        if let detectedTestCommand = scanResult.project.detectedTestCommand,
           !detectedTestCommand.isEmpty,
           root.testCommand?.isEmpty ?? true {
            root.testCommand = detectedTestCommand
        }
        if let detectedTestFilterTemplate = scanResult.project.detectedTestFilterTemplate,
           !detectedTestFilterTemplate.isEmpty,
           root.testFilterTemplate?.isEmpty ?? true {
            root.testFilterTemplate = detectedTestFilterTemplate
        }
        let existingState = root.get(MetadataNamespace.classification, "readyState")?.stringValue ?? ""
        if existingState.isEmpty {
            root.set(MetadataNamespace.classification, "readyState", .string("scanned"))
        }
        store.entries[""] = root

        return store
    }

    /// Populate a single directory's metadata entry from its symbols and scan data.
    private static func buildDirectoryEntry(
        into meta: inout DirectoryMetadata,
        dir: String,
        syms: [SymbolRecord],
        scanResult: ScanResult
    ) {
        let typeKinds: Set<SymbolKindRS> = [
            .classDecl, .structDecl, .enumDecl, .protocolDecl, .interfaceDecl
        ]
        let sigKinds: Set<SymbolKindRS> = [.function, .method]

        let types = syms.filter { typeKinds.contains($0.kind) }.map { $0.name }
        if !types.isEmpty { meta.definedTypes = types }

        let sigs = syms
            .filter { sigKinds.contains($0.kind) && !$0.signature.isEmpty }
            .sorted { $0.referenceCount > $1.referenceCount }
            .prefix(20)
            .map { $0.signature }
        if !sigs.isEmpty { meta.publicSignatures = Array(sigs) }

        if let folder = scanResult.folders.first(where: { $0.relativePath == dir }) {
            if !folder.context.importExamples.isEmpty {
                meta.importConventions = folder.context.importExamples
            }
            if !folder.context.testCommand.isEmpty {
                meta.testCommand = folder.context.testCommand
            }
            if !folder.context.testFilterTemplate.isEmpty {
                meta.testFilterTemplate = folder.context.testFilterTemplate
            }
            if !folder.context.buildCommand.isEmpty {
                meta.set(MetadataNamespace.codebase, "buildCommand",
                         .string(folder.context.buildCommand))
            }
        }

        // Extract available helper functions from test helper files
        let dirExt = syms.first.map { URL(fileURLWithPath: $0.filePath).pathExtension } ?? ""
        let dirLangConfig = LanguageConfigRegistry.shared.config(forExtension: dirExt)

        let testHelpers: [String]
        if dirLangConfig?.id == "go" {
            testHelpers = syms
                .filter { sigKinds.contains($0.kind)
                    && $0.filePath.hasSuffix("_test.go")
                    && !$0.name.hasPrefix("Test")
                    && !$0.name.hasPrefix("Benchmark")
                }
                .map { $0.signature.isEmpty ? "func \($0.name)()" : $0.signature }
        } else {
            let helperNames = Set(dirLangConfig?.testHelperNames ?? [])
            testHelpers = helperNames.isEmpty ? [] : syms
                .filter { sym in sigKinds.contains(sym.kind)
                    && helperNames.contains(where: { sym.filePath.hasSuffix($0) })
                }
                .map { $0.signature.isEmpty ? $0.name : $0.signature }
        }
        if !testHelpers.isEmpty { meta.availableHelpers = testHelpers }

        // Detect test setup/fixture files in this directory
        // (e.g., conftest.py, spec_helper.rb, test-utils.ts)
        if let langConfig = dirLangConfig {
            let helperNames = Set(langConfig.testHelperNames)
            if !helperNames.isEmpty {
                let dirFiles = scanResult.files
                    .filter { ($0.relativePath as NSString).deletingLastPathComponent == dir }
                    .map { ($0.relativePath as NSString).lastPathComponent }
                let setupFiles = dirFiles.filter { helperNames.contains($0) }
                    .map { "\(dir)/\($0)" }
                if !setupFiles.isEmpty {
                    meta.set(MetadataNamespace.test, "setupFiles",
                             .list(setupFiles.map { .string($0) }))
                }
            }

            // Store compile check command from LanguageConfig (data-driven)
            if let fastCheck = langConfig.fastCheck {
                meta.set(MetadataNamespace.classification, "compileCheckCommand",
                         .string(fastCheck))
            }
        }

        Self.extractFacts(
            into: &meta, dir: dir, syms: syms,
            testHelpers: testHelpers, scanResult: scanResult
        )
    }

    private static func extractFacts(
        into meta: inout DirectoryMetadata, dir: String,
        syms: [SymbolRecord], testHelpers: [String], scanResult: ScanResult
    ) {
        let sigKinds: Set<SymbolKindRS> = [.function, .method]
            let dirFiles = scanResult.files
                .filter { ($0.relativePath as NSString).deletingLastPathComponent == dir }
            let isTestDir = dirFiles.contains { LanguageConfigRegistry.shared.isTestFile($0.relativePath) }
            if isTestDir {
                meta.set(MetadataNamespace.classification, "isTestDirectory", .bool(true))
            }

        if let folder = scanResult.folders.first(where: { $0.relativePath == dir }),
           !folder.context.importExamples.isEmpty {
            let importStr = folder.context.importExamples.joined(separator: "\n")
            let key = isTestDir ? "testImports" : "sourceImports"
            meta.set(MetadataNamespace.facts, key, .string(importStr))
        }

        if let folder = scanResult.folders.first(where: { $0.relativePath == dir }),
           !folder.context.resolvedImports.isEmpty {
            let resolvedMap = folder.context.resolvedImports.mapValues { MetadataValue.string($0) }
            meta.set(MetadataNamespace.facts, "resolvedImports", .dict(resolvedMap))

            if isTestDir {
                let sourceCandidates = Array(Set(folder.context.resolvedImports.values))
                    .filter { candidate in
                        let lower = candidate.lowercased()
                        return !lower.contains("/__tests__/")
                            && !lower.contains("/tests/")
                            && !lower.contains("/test/")
                            && !lower.contains("/spec/")
                            && !lower.contains(".test.")
                            && !lower.contains(".spec.")
                            && !lower.contains("_test.")
                            && !lower.contains("_spec.")
                    }
                    .sorted()
                if !sourceCandidates.isEmpty {
                    meta.set(
                        MetadataNamespace.facts,
                        "sourceCandidates",
                        .list(sourceCandidates.map { .string($0) })
                    )
                }
            }
        }

        let topSigs = syms
            .filter { sigKinds.contains($0.kind) && !$0.signature.isEmpty }
            .sorted { $0.referenceCount > $1.referenceCount }
            .prefix(30)
            .map { $0.signature }
        if !topSigs.isEmpty {
            meta.set(MetadataNamespace.facts, "functionSignatures",
                     .list(topSigs.map { .string($0) }))
        }

        if !testHelpers.isEmpty {
            meta.set(MetadataNamespace.facts, "helperSignatures",
                     .list(testHelpers.map { .string($0) }))
        }

        let mappings = dirFiles.compactMap { file -> (String, String)? in
            guard let testFile = file.correspondingTestFile else { return nil }
            return (file.relativePath, testFile)
        }
        if !mappings.isEmpty {
            var mapDict: [String: MetadataValue] = [:]
            for (src, test) in mappings { mapDict[src] = .string(test) }
            meta.set(MetadataNamespace.facts, "testMapping", .dict(mapDict))
        }
    }

    private static func extractDependencies(from scanResult: ScanResult, into store: inout DirectoryMetadataStore) {
        let projectRoot = (scanResult.project.rootPath as NSString).standardizingPath
        // Manifest dependencies are computed by the Harn scanner. Surface them
        // by project-relative path so each package root carries its own
        // declared set — Burin no longer parses manifests itself.
        var dependenciesByPath: [String: [String]] = ["": scanResult.project.availableDependencies]
        for sub in scanResult.subProjects {
            let relativePath = relativeProjectPath(sub.path, projectRoot: projectRoot)
            let entryKey = relativePath == "." ? "" : relativePath
            dependenciesByPath[entryKey] = sub.dependencies
        }

        for (entryKey, dependencies) in dependenciesByPath {
            guard !dependencies.isEmpty else { continue }
            var meta = store.entries[entryKey] ?? DirectoryMetadata()
            meta.set(
                MetadataNamespace.facts,
                "availableDependencies",
                .list(dependencies.sorted().map { .string($0) })
            )
            store.entries[entryKey] = meta
        }
    }

    // swiftlint:disable:next function_body_length
    private static func extractTopology(from scanResult: ScanResult, into store: inout DirectoryMetadataStore) {
        let projectRoot = (scanResult.project.rootPath as NSString).standardizingPath
        // Sub-projects come from the Harn scanner so Burin stays a thin adapter
        // around scanner facts, rather than running a second divergent detection
        // pass here.
        let detected = scanResult.subProjects

        struct TopologyProject {
            var path: String
            var name: String
            var markerLanguage: String
            var projectMarker: String
        }

        let rootName = scanResult.project.name.isEmpty
            ? (projectRoot as NSString).lastPathComponent
            : scanResult.project.name

        // The workspace root has no marker of its own, so it names no language:
        // the dominant language of a polyglot tree is not evidence for any part
        // of it. A detected project at "." replaces this entry with its marker.
        var projectsByPath: [String: TopologyProject] = [
            ".": TopologyProject(
                path: ".",
                name: rootName,
                markerLanguage: "",
                projectMarker: "workspace"
            )
        ]

        for project in detected {
            let relPath = relativeProjectPath(project.path, projectRoot: projectRoot)
            let normalizedPath = relPath.isEmpty ? "." : relPath
            projectsByPath[normalizedPath] = TopologyProject(
                path: normalizedPath,
                name: project.name,
                markerLanguage: project.language,
                projectMarker: project.projectMarker
            )
        }

        let projectPaths = Set(projectsByPath.keys)
        let sortedPaths = projectPaths.sorted {
            let lhsDepth = projectDepth($0)
            let rhsDepth = projectDepth($1)
            if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
            return $0 < $1
        }

        var childPathsByParent: [String: [String]] = [:]
        for path in sortedPaths where path != "." {
            let parent = nearestProjectPath(for: path, in: projectPaths)
            childPathsByParent[parent, default: []].append(path)
        }

        var projectEntries: [MetadataValue] = []
        for path in sortedPaths {
            guard let project = projectsByPath[path] else { continue }
            let parentPath = path == "." ? "" : nearestProjectPath(for: path, in: projectPaths)
            let childPaths = (childPathsByParent[path] ?? []).sorted()
            let entryKey = path == "." ? "" : path

            var meta = store.entries[entryKey] ?? DirectoryMetadata()
            meta.isPackageRoot = true
            meta.set(MetadataNamespace.topology, "name", .string(project.name))
            if !project.markerLanguage.isEmpty {
                meta.set(MetadataNamespace.topology, "marker_language", .string(project.markerLanguage))
            }
            meta.set(MetadataNamespace.topology, "project_marker", .string(project.projectMarker))
            meta.set(MetadataNamespace.topology, "relative_path", .string(path))
            if !parentPath.isEmpty {
                meta.set(MetadataNamespace.topology, "parent_path", .string(parentPath))
            }
            if !childPaths.isEmpty {
                meta.set(
                    MetadataNamespace.topology,
                    "child_paths",
                    .list(childPaths.map { .string($0) })
                )
            }
            store.entries[entryKey] = meta

            var node: [String: MetadataValue] = [
                "path": .string(path),
                "name": .string(project.name),
                "project_marker": .string(project.projectMarker),
                "depth": .int(projectDepth(path)),
                "child_paths": .list(childPaths.map { .string($0) })
            ]
            if !project.markerLanguage.isEmpty {
                node["marker_language"] = .string(project.markerLanguage)
            }
            if !parentPath.isEmpty {
                node["parent_path"] = .string(parentPath)
            }
            projectEntries.append(.dict(node))
        }

        var root = store.entries[""] ?? DirectoryMetadata()
        root.set(
            MetadataNamespace.topology,
            "workspace_roots",
            .list(sortedPaths.map { .string($0) })
        )
        root.set(MetadataNamespace.topology, "projects", .list(projectEntries))
        root.set(MetadataNamespace.topology, "project_count", .int(projectEntries.count))
        root.set(MetadataNamespace.topology, "is_monorepo", .bool(projectEntries.count > 1))
        store.entries[""] = root
    }

    private static func relativeProjectPath(_ absolutePath: String, projectRoot: String) -> String {
        let standardizedAbsolute = (absolutePath as NSString).standardizingPath
        let standardizedRoot = (projectRoot as NSString).standardizingPath
        if standardizedAbsolute == standardizedRoot { return "." }
        guard standardizedAbsolute.hasPrefix(standardizedRoot + "/") else { return standardizedAbsolute }
        return String(standardizedAbsolute.dropFirst(standardizedRoot.count + 1))
    }

    private static func projectDepth(_ path: String) -> Int {
        if path == "." || path.isEmpty { return 0 }
        return path.components(separatedBy: "/").filter { !$0.isEmpty }.count
    }

    private static func nearestProjectPath(for path: String, in roots: Set<String>) -> String {
        if path == "." || path.isEmpty { return "" }
        var current = path
        while current != "." && !current.isEmpty {
            current = (current as NSString).deletingLastPathComponent
            if current.isEmpty {
                current = "."
            }
            if roots.contains(current) {
                return current
            }
        }
        return "."
    }
}
