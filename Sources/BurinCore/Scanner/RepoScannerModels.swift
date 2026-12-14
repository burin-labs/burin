//
//  RepoScannerModels.swift
//  BurinCore
//
//  Data models for the repo scanner — a layered, importance-weighted index
//  of the codebase designed for minimal-token context injection.
//

import Foundation

// MARK: - Project-level metadata

public struct ProjectMetadata: Codable, Sendable {
    public var name: String = ""
    public var rootPath: String = ""
    public var languages: [LanguageStat] = []
    public var frameworks: [String] = []
    public var buildCommands: [String: String] = [:]
    public var testCommands: [String: String] = [:]
    public var detectedTestCommand: String?
    public var detectedTestFilterTemplate: String?
    /// Project-specific patterns detected during scanning (e.g. response helpers, middleware)
    public var codePatterns: [String] = []
    /// Dependency identifiers declared in package manifests directly under the
    /// project root, computed by the Harn scanner. Sorted + de-duplicated.
    public var availableDependencies: [String] = []
    public var agentInstructions: String = ""
    public var architecturePatterns: [ArchitecturePattern] = []
    public var totalFiles: Int = 0
    public var totalLines: Int = 0
    public var lastScannedAt: Date = .distantPast

    public init(
        name: String = "", rootPath: String = "", languages: [LanguageStat] = [],
        frameworks: [String] = [], buildCommands: [String: String] = [:],
        testCommands: [String: String] = [:], detectedTestCommand: String? = nil,
        detectedTestFilterTemplate: String? = nil,
        codePatterns: [String] = [],
        availableDependencies: [String] = [],
        agentInstructions: String = "", architecturePatterns: [ArchitecturePattern] = [],
        totalFiles: Int = 0, totalLines: Int = 0, lastScannedAt: Date = .distantPast
    ) {
        self.name = name; self.rootPath = rootPath; self.languages = languages
        self.frameworks = frameworks; self.buildCommands = buildCommands
        self.testCommands = testCommands; self.detectedTestCommand = detectedTestCommand
        self.detectedTestFilterTemplate = detectedTestFilterTemplate
        self.codePatterns = codePatterns
        self.availableDependencies = availableDependencies
        self.agentInstructions = agentInstructions; self.architecturePatterns = architecturePatterns
        self.totalFiles = totalFiles; self.totalLines = totalLines; self.lastScannedAt = lastScannedAt
    }
}

public struct LanguageStat: Codable, Sendable {
    public let name: String
    public var fileCount: Int
    public var lineCount: Int
    public var percentage: Double

    public init(name: String, fileCount: Int, lineCount: Int, percentage: Double) {
        self.name = name; self.fileCount = fileCount; self.lineCount = lineCount; self.percentage = percentage
    }
}

public struct ArchitecturePattern: Codable, Sendable {
    public let name: String
    public let confidence: Double
    public let keySymbols: [String]

    public init(name: String, confidence: Double, keySymbols: [String]) {
        self.name = name; self.confidence = confidence; self.keySymbols = keySymbols
    }
}

// MARK: - Directory-level context (deterministic, zero LLM)

/// Per-directory conventions and patterns extracted deterministically during scanning.
/// Used to inject precise context into agent prompts — import syntax, test commands,
/// assertion patterns — so the model doesn't have to guess conventions.
public struct DirectoryContext: Codable, Sendable {
    /// Example import statements from files in this directory (first 5 unique)
    public var importExamples: [String] = []

    /// Resolved relative imports: key = relative path (e.g. "../lib/db.js"), value = actual file
    public var resolvedImports: [String: String] = [:]

    /// Test command for this directory (walks up to nearest manifest)
    public var testCommand: String = ""

    /// Runner-specific file/name filter template for scoping this directory's tests.
    public var testFilterTemplate: String = ""

    /// Build command for this directory
    public var buildCommand: String = ""

    /// Path to the test directory relative to project root
    public var testDir: String = ""

    /// Test file naming patterns (e.g. ["*.integration.test.ts"])
    public var testFilePatterns: [String] = []

    /// Example assertion statements from existing tests
    public var assertionExamples: [String] = []

    /// Example setup patterns from existing tests (beforeAll, beforeEach, etc.)
    public var setupPatterns: [String] = []

    /// Dominant naming convention (e.g. "camelCase functions, PascalCase types")
    public var namingConvention: String = ""

    /// Exported symbols from this directory that are referenced elsewhere
    public var exports: [String] = []

    public init() {}

    /// Whether this context has any meaningful data worth injecting.
    public var hasContent: Bool {
        !importExamples.isEmpty || !testCommand.isEmpty || !assertionExamples.isEmpty || !exports.isEmpty
    }

    /// Format for prompt injection — compact, model-readable.
    public func formatted(directory: String) -> String {
        guard hasContent else { return "" }
        var out = "# Directory: \(directory)/\n"
        if !importExamples.isEmpty {
            out += "Imports: \(importExamples.map { "`\($0)`" }.joined(separator: ", "))\n"
        }
        if !testCommand.isEmpty {
            out += "Test: `\(testCommand)`\n"
        }
        if !assertionExamples.isEmpty {
            out += "Assertions: \(assertionExamples.map { "`\($0)`" }.joined(separator: ", "))\n"
        }
        if !setupPatterns.isEmpty {
            out += "Setup: \(setupPatterns.map { "`\($0)`" }.joined(separator: ", "))\n"
        }
        if !exports.isEmpty {
            out += "Exports: \(exports.joined(separator: ", "))\n"
        }
        if !namingConvention.isEmpty {
            out += "Naming: \(namingConvention)\n"
        }
        return out
    }
}

// MARK: - Folder-level metadata

public struct FolderRecord: Codable, Identifiable, Sendable {
    public let id: String
    public let relativePath: String
    public var fileCount: Int = 0
    public var lineCount: Int = 0
    public var dominantLanguage: String = ""
    public var keySymbolNames: [String] = []
    public var moduleSummary: String = ""
    public var context: DirectoryContext = DirectoryContext()

    public init(id: String, relativePath: String, fileCount: Int = 0, lineCount: Int = 0,
                dominantLanguage: String = "", keySymbolNames: [String] = [], moduleSummary: String = "",
                context: DirectoryContext = DirectoryContext()) {
        self.id = id; self.relativePath = relativePath; self.fileCount = fileCount
        self.lineCount = lineCount; self.dominantLanguage = dominantLanguage
        self.keySymbolNames = keySymbolNames; self.moduleSummary = moduleSummary
        self.context = context
    }
}

// MARK: - File-level metadata

public struct FileRecord: Codable, Identifiable, Sendable {
    public let id: String
    public let relativePath: String
    public let fileName: String
    public let language: String
    public var lineCount: Int = 0
    public var sizeBytes: Int = 0
    public var lastModified: Date = .distantPast
    public var imports: [String] = []
    public var churnScore: Double = 0
    public var lastCommitDate: Date?

    /// The corresponding test file for this source file, if detected.
    /// E.g. for `src/routes/accounts.ts` → `src/routes/__tests__/accounts.integration.test.ts`
    public var correspondingTestFile: String?

    public init(id: String, relativePath: String, fileName: String, language: String,
                lineCount: Int = 0, sizeBytes: Int = 0, lastModified: Date = .distantPast,
                imports: [String] = [], churnScore: Double = 0, lastCommitDate: Date? = nil) {
        self.id = id; self.relativePath = relativePath; self.fileName = fileName
        self.language = language; self.lineCount = lineCount; self.sizeBytes = sizeBytes
        self.lastModified = lastModified; self.imports = imports; self.churnScore = churnScore
        self.lastCommitDate = lastCommitDate
    }
}

// MARK: - Symbol-level metadata

public enum SymbolKindRS: String, Codable, CaseIterable, Sendable {
    case function
    case method
    case classDecl = "class"
    case structDecl = "struct"
    case enumDecl = "enum"
    case protocolDecl = "protocol"
    case interfaceDecl = "interface"
    case typeAlias = "typealias"
    case property
    case variable
    case constant
    case module
    case mark
    case todo
    case fixme
    case other

    public var isTypeDefinition: Bool {
        switch self {
        case .classDecl, .structDecl, .enumDecl, .protocolDecl, .interfaceDecl:
            return true
        default:
            return false
        }
    }
}

public struct SymbolRecord: Codable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let kind: SymbolKindRS
    public let filePath: String
    public let line: Int
    public var signature: String = ""
    public var container: String?
    public var referenceCount: Int = 0
    public var importanceScore: Double = 0

    public init(id: String, name: String, kind: SymbolKindRS, filePath: String, line: Int,
                signature: String = "", container: String? = nil,
                referenceCount: Int = 0, importanceScore: Double = 0) {
        self.id = id; self.name = name; self.kind = kind; self.filePath = filePath
        self.line = line; self.signature = signature; self.container = container
        self.referenceCount = referenceCount; self.importanceScore = importanceScore
    }
}

// MARK: - Dependency graph edge

public struct DependencyEdge: Codable, Sendable {
    public let fromFile: String
    public let toModule: String

    public init(fromFile: String, toModule: String) {
        self.fromFile = fromFile; self.toModule = toModule
    }
}

// MARK: - Scan progress

public enum ScanPhase: String, CaseIterable, Sendable {
    case fileDiscovery = "Discovering files"
    case symbolExtraction = "Extracting symbols"
    case dependencyGraph = "Building dependency graph"
    case gitHistory = "Analyzing git history"
    case importanceScoring = "Scoring symbol importance"
    case repoMap = "Building repo map"
    case complete = "Ready"
}

public struct ScanProgress: Sendable {
    public var phase: ScanPhase = .fileDiscovery
    public var filesDiscovered: Int = 0
    public var filesProcessed: Int = 0
    public var symbolsFound: Int = 0
    public var phaseProgress: Double = 0

    public init() {}

    public var overallProgress: Double {
        let phases = ScanPhase.allCases
        guard let idx = phases.firstIndex(of: phase) else { return 0 }
        let baseProgress = Double(idx) / Double(phases.count)
        let phaseWeight = 1.0 / Double(phases.count)
        return baseProgress + phaseProgress * phaseWeight
    }

    public var displayMessage: String {
        switch phase {
        case .fileDiscovery:
            return "Discovering files… \(filesDiscovered) found"
        case .symbolExtraction:
            return "Extracting symbols… \(filesProcessed)/\(filesDiscovered) files, \(symbolsFound) symbols"
        case .dependencyGraph:
            return "Building dependency graph…"
        case .gitHistory:
            return "Analyzing git history…"
        case .importanceScoring:
            return "Scoring symbol importance…"
        case .repoMap:
            return "Building repo map…"
        case .complete:
            return "\(filesDiscovered) files, \(symbolsFound) symbols indexed"
        }
    }
}

// MARK: - Full scan result

/// Whether the scanner's file evidence covers the whole project. A missing
/// value in an older cache is unknown, never proof of complete coverage.
public enum ScanCoverage: String, Codable, Sendable {
    case complete
    case fileLimit = "file_limit"
    case stale
    case unavailable
}

public struct ScanResult: Codable, Sendable {
    public var project: ProjectMetadata
    public var folders: [FolderRecord]
    public var files: [FileRecord]
    public var symbols: [SymbolRecord]
    public var dependencies: [DependencyEdge]
    /// Sub-projects detected by the Harn scanner, each carrying its own
    /// declared manifest dependencies.
    public var subProjects: [SubProject]
    public var repoMap: String
    /// Scanner-owned model context projection. Optional for legacy caches.
    public var codebaseFingerprint: String?
    /// Nil only for legacy caches that predate explicit coverage receipts.
    public var scanCoverage: ScanCoverage?

    public init(project: ProjectMetadata, folders: [FolderRecord], files: [FileRecord],
                symbols: [SymbolRecord], dependencies: [DependencyEdge],
                subProjects: [SubProject] = [], repoMap: String,
                codebaseFingerprint: String? = nil,
                scanCoverage: ScanCoverage? = .complete) {
        self.project = project; self.folders = folders; self.files = files
        self.symbols = symbols; self.dependencies = dependencies
        self.subProjects = subProjects; self.repoMap = repoMap
        self.codebaseFingerprint = codebaseFingerprint
        self.scanCoverage = scanCoverage
    }

    /// Empty placeholder used when the Harn scanner is unavailable. The typed
    /// coverage keeps it distinct from a legitimately empty complete scan.
    public static func empty(projectRoot: String) -> ScanResult {
        ScanResult(
            project: ProjectMetadata(rootPath: projectRoot),
            folders: [],
            files: [],
            symbols: [],
            dependencies: [],
            repoMap: "",
            scanCoverage: .unavailable
        )
    }
}

// MARK: - String helpers

extension String {
    public func countLines() -> Int {
        var count = 0
        let bytes = utf8
        for byte in bytes where byte == 0x0A {
            count += 1
        }
        return count + (bytes.last != 0x0A && !isEmpty ? 1 : 0)
    }
}
