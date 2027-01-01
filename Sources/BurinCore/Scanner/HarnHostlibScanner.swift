//
//  HarnHostlibScanner.swift
//  BurinCore
//
//  Adapter for Harn's native scanner hostlib builtins. Swift keeps the
//  ScanResult model and cache side effects for existing callers, while the
//  deterministic project scan itself runs inside Harn.
//

import BurinHostCoreBindings
import Foundation

public final class HarnHostlibScanner {
    public let projectRoot: String
    public var onProgress: ((ScanProgress) -> Void)?

    public init(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    /// Nil until the folder is trusted: the scan reads Git history inside Harn,
    /// which `ProjectGit` does not reach.
    public func scan() async -> ScanResult? {
        guard WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) else { return nil }
        emit(.fileDiscovery)
        let timeout: TimeInterval = 120
        let vmConfig = HarnVMConfig(
            timeoutSeconds: timeout,
            extraEnvironment: HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot)
        )
        guard let inputData = try? JSONEncoder().encode(invocationInput()),
              let binaryPath = HarnVMBridge.findHarnBinary(config: vmConfig),
              let pipelineURL = HarnHostPipelineResources.url(named: "scanner-hostlib-ipc"),
              let files = HarnIPCInvocationStaging.writeBundledInvocation(
                projectRoot: projectRoot,
                directoryPrefix: "hostlib-scan-project",
                pipelineURL: pipelineURL,
                inputData: inputData
              ) else {
            return nil
        }
        defer { files.cleanup() }

        do {
            let currentDirectory = projectRoot.isEmpty ? FileManager.default.currentDirectoryPath : projectRoot
            var environment = HarnVMBridge.harnProcessEnvironment(extra: vmConfig.extraEnvironment)
            environment["PWD"] = currentDirectory
            // Stage under <projectRoot>/.burin/ipc so Harn's workspace sandbox
            // can load the invocation input. `runArguments` owns whether the
            // run is confined, and only a caller with no root is not.
            let arguments = files.runArguments()
            let processResult = try SubprocessDrain.run(
                executable: binaryPath,
                arguments: arguments,
                currentDirectory: currentDirectory,
                environment: environment,
                timeout: timeout,
                drainQueueLabel: "burin.harn-hostlib-scanner.drain"
            )
            guard processResult.exitCode == 0,
                  let json = Self.extractResultText(from: processResult.stdout),
                  let data = json.data(using: .utf8) else {
                if processResult.exitCode != 0 {
                    writeToStandardError(
                        "[HarnHostlibScanner] harn scanner exited \(processResult.exitCode): "
                            + "\(processResult.stderr)\n"
                    )
                }
                return nil
            }
            let bridge = try JSONDecoder().decode(HarnHostlibScanResult.self, from: data)
            var result = bridge.toScanResult()
            TestFilterDetector.apply(to: &result, projectRoot: projectRoot)
            result.leaveOutKeptBackText()
            emit(.complete, files: result.files.count, symbols: result.symbols.count)
            if ScanResultCache.mayPersist(result.scanCoverage, projectRoot: projectRoot) {
                persist(result)
            }
            return result
        } catch {
            writeToStandardError("[HarnHostlibScanner] failed to decode scanner result: \(error)\n")
            return nil
        }
    }

    private static let resultPrefix = "BURIN_HOSTLIB_SCANNER_RESULT:"

    private static func extractResultText(from stdout: String) -> String? {
        stdout.components(separatedBy: .newlines)
            .last { $0.hasPrefix(resultPrefix) }
            .map { String($0.dropFirst(resultPrefix.count)) }
    }

    private func invocationInput() -> HarnHostlibScannerInvocationInput {
        HarnHostlibScannerInvocationInput(
            root: projectRoot,
            includeHidden: false,
            maxFiles: 0,
            includeGitHistory: true,
            repoMapTokenBudget: 1200
        )
    }

    private func emit(_ phase: ScanPhase, files: Int = 0, symbols: Int = 0) {
        var progress = ScanProgress()
        progress.phase = phase
        progress.filesDiscovered = files
        progress.filesProcessed = files
        progress.symbolsFound = symbols
        onProgress?(progress)
    }

    private func persist(_ result: ScanResult) {
        // First, because it discards a scan that was saved under other path rules.
        _ = prepareDefaultHarnStateDirectory(projectRoot: projectRoot)
        let indexDir = (try? BurinGitignoreManager.ensureProjectBurinSubdirectory(
            projectRoot: projectRoot,
            relativePath: "index"
        )) ?? (projectRoot as NSString).appendingPathComponent(".burin/index")
        let fm = FileManager.default

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(result) {
            let path = (indexDir as NSString).appendingPathComponent("scan-result.json")
            _ = fm.createFile(atPath: path, contents: data)
        }
        let mapPath = (indexDir as NSString).appendingPathComponent("repo-map.txt")
        try? result.repoMap.write(toFile: mapPath, atomically: true, encoding: .utf8)

        if let fingerprint = result.codebaseFingerprint, !fingerprint.isEmpty {
            CodebaseFingerprint.save(fingerprint, projectRoot: projectRoot)
        }
        MetadataStorage.shared.invalidateCache(for: projectRoot)
        let existing = DirectoryMetadataStore.load(from: projectRoot)
        let metadataStore = DirectoryMetadataStore.build(from: result, mergeInto: existing)
        try? metadataStore.save(to: projectRoot)
        // The repository's declared checks come from the same shared Harn
        // profile `burin headless setup` and the TUI's `/scan` record, so an
        // agent session here starts with the same check list as there.
        EnvironmentPipeline.recordRepoChecks(projectRoot: projectRoot)
    }
}

private struct HarnHostlibScannerInvocationInput: Encodable {
    let root: String
    let includeHidden: Bool
    let maxFiles: Int
    let includeGitHistory: Bool
    let repoMapTokenBudget: Int

    enum CodingKeys: String, SnakeCaseCodingKey {
        case root, includeHidden, maxFiles, includeGitHistory, repoMapTokenBudget
    }
}

private struct HarnHostlibScanResult: Decodable {
    let truncated: Bool
    let project: HarnHostlibProjectMetadata
    let folders: [HarnHostlibFolderRecord]
    let files: [HarnHostlibFileRecord]
    let symbols: [HarnHostlibSymbolRecord]
    let dependencies: [HarnHostlibDependencyEdge]
    let subProjects: [HarnHostlibSubProject]?
    let repoMap: String
    let codebaseFingerprint: String

    enum CodingKeys: String, SnakeCaseCodingKey {
        case truncated, project, folders, files, symbols, dependencies, subProjects, repoMap,
            codebaseFingerprint
    }

    func toScanResult() -> ScanResult {
        ScanResult(
            project: project.toProjectMetadata(),
            folders: folders.map { $0.toFolderRecord() },
            files: files.map { $0.toFileRecord() },
            symbols: symbols.map { $0.toSymbolRecord() },
            dependencies: dependencies.map { $0.toDependencyEdge() },
            subProjects: (subProjects ?? []).map { $0.toSubProject() },
            repoMap: repoMap,
            codebaseFingerprint: codebaseFingerprint,
            scanCoverage: truncated ? .fileLimit : .complete
        )
    }
}

private struct HarnHostlibSubProject: Decodable {
    let path: String
    let name: String
    let language: String
    let projectMarker: String
    let dependencies: [String]?

    enum CodingKeys: String, SnakeCaseCodingKey { case path, name, language, dependencies, projectMarker }

    func toSubProject() -> SubProject {
        SubProject(
            path: path,
            name: name,
            language: language,
            projectMarker: projectMarker,
            dependencies: dependencies ?? []
        )
    }
}

private struct HarnHostlibProjectMetadata: Decodable {
    let name: String
    let rootPath: String
    let languages: [HarnHostlibLanguageStat]
    let testCommands: [String: String]
    let detectedTestCommand: String?
    let detectedTestFilterTemplate: String?
    let codePatterns: [String]
    let availableDependencies: [String]
    let totalFiles: Int
    let totalLines: Int
    let lastScannedAt: Date

    enum CodingKeys: String, SnakeCaseCodingKey {
        case name, languages, rootPath, testCommands, detectedTestCommand, detectedTestFilterTemplate,
            codePatterns, availableDependencies, totalFiles, totalLines, lastScannedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        rootPath = try c.decode(String.self, forKey: .rootPath)
        languages = try c.decode([HarnHostlibLanguageStat].self, forKey: .languages)
        testCommands = try c.decode([String: String].self, forKey: .testCommands)
        detectedTestCommand = try c.decodeIfPresent(String.self, forKey: .detectedTestCommand)
        detectedTestFilterTemplate = try c.decodeIfPresent(String.self, forKey: .detectedTestFilterTemplate)
        codePatterns = try c.decode([String].self, forKey: .codePatterns)
        availableDependencies = try c.decodeIfPresent([String].self, forKey: .availableDependencies) ?? []
        totalFiles = try c.decode(Int.self, forKey: .totalFiles)
        totalLines = try c.decode(Int.self, forKey: .totalLines)
        let scanned = try c.decode(String.self, forKey: .lastScannedAt)
        lastScannedAt = ISO8601DateFormatter().date(from: scanned) ?? .distantPast
    }

    func toProjectMetadata() -> ProjectMetadata {
        ProjectMetadata(
            name: name,
            rootPath: rootPath,
            languages: languages.map { $0.toLanguageStat() },
            testCommands: testCommands,
            detectedTestCommand: detectedTestCommand,
            detectedTestFilterTemplate: detectedTestFilterTemplate,
            codePatterns: codePatterns,
            availableDependencies: availableDependencies,
            totalFiles: totalFiles,
            totalLines: totalLines,
            lastScannedAt: lastScannedAt
        )
    }
}

private struct HarnHostlibLanguageStat: Decodable {
    let name: String
    let fileCount: Int
    let lineCount: Int
    let percentage: Double

    enum CodingKeys: String, SnakeCaseCodingKey { case name, percentage, fileCount, lineCount }

    func toLanguageStat() -> LanguageStat {
        LanguageStat(name: name, fileCount: fileCount, lineCount: lineCount, percentage: percentage)
    }
}

private struct HarnHostlibFolderRecord: Decodable {
    let id: String
    let relativePath: String
    let fileCount: Int
    let lineCount: Int
    let dominantLanguage: String
    let keySymbolNames: [String]

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, relativePath, fileCount, lineCount, dominantLanguage, keySymbolNames
    }

    func toFolderRecord() -> FolderRecord {
        FolderRecord(
            id: id,
            relativePath: relativePath,
            fileCount: fileCount,
            lineCount: lineCount,
            dominantLanguage: dominantLanguage,
            keySymbolNames: keySymbolNames
        )
    }
}

private struct HarnHostlibFileRecord: Decodable {
    let id: String
    let relativePath: String
    let fileName: String
    let language: String
    let lineCount: Int
    let sizeBytes: Int
    let lastModifiedUnixMs: Int
    let imports: [String]
    let churnScore: Double
    let correspondingTestFile: String?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, relativePath, fileName, language, lineCount, sizeBytes, lastModifiedUnixMs, imports,
            churnScore, correspondingTestFile
    }

    func toFileRecord() -> FileRecord {
        var record = FileRecord(
            id: id,
            relativePath: relativePath,
            fileName: fileName,
            language: language,
            lineCount: lineCount,
            sizeBytes: sizeBytes,
            lastModified: Date(timeIntervalSince1970: TimeInterval(lastModifiedUnixMs) / 1000),
            imports: imports,
            churnScore: churnScore
        )
        record.correspondingTestFile = correspondingTestFile
        return record
    }
}

private struct HarnHostlibSymbolRecord: Decodable {
    let id: String
    let name: String
    let kind: SymbolKindRS
    let filePath: String
    let line: Int
    let signature: String
    let container: String?
    let referenceCount: Int
    let importanceScore: Double

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, name, kind, line, signature, container, filePath, referenceCount, importanceScore
    }

    func toSymbolRecord() -> SymbolRecord {
        SymbolRecord(
            id: id,
            name: name,
            kind: kind,
            filePath: filePath,
            line: line,
            signature: signature,
            container: container,
            referenceCount: referenceCount,
            importanceScore: importanceScore
        )
    }
}

private struct HarnHostlibDependencyEdge: Decodable {
    let fromFile: String
    let toModule: String

    enum CodingKeys: String, SnakeCaseCodingKey { case fromFile, toModule }

    func toDependencyEdge() -> DependencyEdge {
        DependencyEdge(fromFile: fromFile, toModule: toModule)
    }
}
