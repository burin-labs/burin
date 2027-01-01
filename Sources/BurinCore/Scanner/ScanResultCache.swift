//
//  ScanResultCache.swift
//  BurinCore
//
//  Cache helpers for the persisted Harn scan result at
//  `<projectRoot>/.burin/index/scan-result.json`. The full scan itself is
//  produced by `HarnHostlibScanner` — this file is the small surface that
//  cache-aware callers (CLI startup, daemon initial scan, IDE debug overlay)
//  use to short-circuit when the on-disk file set hasn't changed.
//

import Foundation

public enum ScanResultCache {

    public enum Status: Equatable {
        case missing
        case fresh(fileCount: Int, symbolCount: Int)
        case stale(addedOrChanged: Int, removed: Int)
    }

    /// Load the persisted scan result if its file set still matches the current
    /// project. Returns nil when the file set has diverged so callers can rescan.
    public static func loadCached(projectRoot: String, maxAge: TimeInterval = .infinity) -> ScanResult? {
        guard let cached = loadRaw(projectRoot: projectRoot) else { return nil }
        let currentFiles = quickFileList(root: projectRoot)
        if currentFiles.isEmpty {
            guard cached.files.isEmpty else { return nil }
            let path = persistedPath(projectRoot: projectRoot)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let modDate = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(modDate) > maxAge {
                return nil
            }
            return cached
        }
        let cachedNames = Set(cached.files.map(\.relativePath))
        return Set(currentFiles) == cachedNames ? cached : nil
    }

    /// Retain verified file evidence when the tree has changed. A changed file
    /// list makes the old scan stale, but must not turn its known files into an
    /// empty-project claim if the next scan fails.
    public static func loadLastKnown(projectRoot: String) -> ScanResult? {
        guard var cached = loadRaw(projectRoot: projectRoot) else { return nil }
        let currentFiles = quickFileList(root: projectRoot)
        if Set(currentFiles) != Set(cached.files.map(\.relativePath)) {
            cached.scanCoverage = .stale
        }
        return cached
    }

    /// A failed refresh invalidates the completeness claim across restarts,
    /// even if the file list happens to match again. Preserve the evidence.
    @discardableResult
    public static func markStale(projectRoot: String) -> Bool {
        guard var cached = loadRaw(projectRoot: projectRoot) else { return false }
        cached.scanCoverage = .stale
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(cached) else { return false }
        let path = URL(fileURLWithPath: persistedPath(projectRoot: projectRoot))
        do {
            try data.write(to: path, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Compares the on-disk cached scan against the current file list without
    /// taking the cache-eligibility decision.
    public static func cacheStatus(projectRoot: String) -> Status {
        guard let cached = loadRaw(projectRoot: projectRoot) else { return .missing }
        let currentFiles = Set(quickFileList(root: projectRoot))
        let cachedNames = Set(cached.files.map(\.relativePath))
        let added = currentFiles.subtracting(cachedNames).count
        let removed = cachedNames.subtracting(currentFiles).count
        if added == 0 && removed == 0 && cached.scanCoverage == .complete {
            return .fresh(fileCount: cached.files.count, symbolCount: cached.symbols.count)
        }
        return .stale(addedOrChanged: added, removed: removed)
    }

    /// Whether a new scan with `coverage` may replace the persisted one. A
    /// complete scan always may. An incomplete scan may only fill an empty
    /// cache: replacing earlier evidence with a partial file set would drop
    /// files the last scan proved and rebuild directory metadata from the
    /// partial set, which no later coverage check can undo.
    public static func mayPersist(_ coverage: ScanCoverage?, projectRoot: String) -> Bool {
        coverage == .complete || loadRaw(projectRoot: projectRoot) == nil
    }

    public static func persistedPath(projectRoot: String) -> String {
        let indexDir = (projectRoot as NSString).appendingPathComponent(".burin/index")
        return (indexDir as NSString).appendingPathComponent("scan-result.json")
    }

    // MARK: - Internal helpers

    /// A scan saved in a folder counts once the folder is trusted.
    private static func loadRaw(projectRoot: String) -> ScanResult? {
        guard WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) else { return nil }
        _ = ShardedMetadataStorage.savedTextRules(projectRoot: projectRoot)
        guard let data = FileManager.default.contents(atPath: persistedPath(projectRoot: projectRoot)) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ScanResult.self, from: data)
    }

    private static func quickFileList(root: String) -> [String] {
        guard let launch = ProjectGit.launch(
            ["ls-files", "--cached", "--others", "--exclude-standard"],
            at: root, trusted: false
        ) else {
            return manualQuickFileList(root: root)
        }
        do {
            let result = try SubprocessDrain.run(
                executable: launch.executable,
                arguments: launch.arguments,
                currentDirectory: root,
                environment: launch.environment,
                timeout: nil,
                standardInput: .inherit,
                outputMode: .discardStderr
            )
            guard result.exitCode == 0,
                  let output = String(data: result.stdoutData, encoding: .utf8) else {
                return manualQuickFileList(root: root)
            }
            return output.components(separatedBy: "\n")
                .filter { !$0.isEmpty }
                .filter { shouldInclude(relativePath: $0) }
        } catch {
            return manualQuickFileList(root: root)
        }
    }

    private static func manualQuickFileList(root: String) -> [String] {
        var entries: [String] = []
        let fm = FileManager.default
        // Resolve symlinks to ensure consistent paths (/tmp → /private/tmp on macOS).
        // The enumerator yields URLs whose .path may already be the symlink-resolved
        // form, so we normalize both sides before stripping the prefix.
        let rootPath = (root as NSString).resolvingSymlinksInPath
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: rootPath),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return entries }

        while let url = enumerator.nextObject() as? URL {
            let name = url.lastPathComponent
            if excludedDirs.contains(name) {
                enumerator.skipDescendants()
                continue
            }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if !isDir {
                let absolute = url.resolvingSymlinksInPath().path
                guard absolute.hasPrefix(rootPath + "/") else { continue }
                let relative = String(absolute.dropFirst(rootPath.count + 1))
                if shouldInclude(relativePath: relative) {
                    entries.append(relative)
                }
            }
        }
        return entries
    }

    private static let excludedDirs: Set<String> = [
        ".git", ".build", ".burin", ".harn", ".harn-runs", "node_modules", ".next", "dist", "build",
        "__pycache__", ".venv", "venv", ".tox", "target", ".gradle", ".idea", ".vscode",
        "Pods", "DerivedData", ".swiftpm", "vendor", ".cache", ".nuget",
        "coverage", ".nyc_output", ".turbo", ".parcel-cache"
    ]

    private static let sourceExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "rs",
        "rb", "java", "kt", "cpp", "c", "h", "hpp", "cs", "php", "vue",
        "svelte", "html", "css", "scss", "less", "sql", "graphql", "proto",
        "md", "json", "yaml", "yml", "toml", "xml", "sh", "bash", "zsh",
        "dart", "scala", "sc", "dockerfile",
        "zig", "zon", "ex", "exs", "lua", "hs", "lhs", "r", "rmd"
    ]

    private static func shouldInclude(relativePath: String) -> Bool {
        let components = relativePath.components(separatedBy: "/")
        guard !components.contains(where: { excludedDirs.contains($0) }) else { return false }
        let ext = (relativePath as NSString).pathExtension.lowercased()
        return sourceExtensions.contains(ext)
    }
}
