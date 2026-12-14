//
//  LanguageConfig.swift
//  BurinCore
//
//  Centralized language-specific configuration for the agent.
//  Language configs decode from the single bundled catalog
//  Resources/pipelines/data/language-catalog.json — the same source the Harn
//  pipelines read via lib/lang/catalog.harn. A new language is added by
//  appending one entry to that catalog; no Swift code change is needed, and the
//  Swift registry and the pipelines cannot drift because they share one file.
//

import Foundation

public struct LanguageConfig: Codable, Sendable {
    /// Language identifier (e.g. "typescript", "python", "swift")
    public let id: String

    /// Display name
    public let name: String

    /// File extensions for this language
    public let extensions: [String]

    /// Patterns that identify test files (suffix or prefix matching)
    public let testFilePatterns: [String]

    /// Common import statement prefixes (for detecting imports in source)
    public let importPrefixes: [String]

    /// Common test helper file names (searched relative to test dir)
    public let testHelperNames: [String]

    /// Test runner commands keyed by framework/tool name
    public let testCommands: [String: String]?

    /// Additional runner command tokens or phrases that imply this language's
    /// `testFilterTemplate`. Use this for wrapper commands whose canonical
    /// `testCommands` value is intentionally normalized (for example Gradle vs
    /// `./gradlew`).
    public var testCommandAliases: [String]?

    /// Fast validation command to run after each edit (typecheck, lint, syntax check)
    public let fastCheck: String?

    /// Stub body for scaffold-first file creation (e.g. "todo!()" for Rust, "pass" for Python)
    public var scaffoldStub: String?

    /// Prefix a generated test-declaration name carries (e.g. "test_" for Python/Rust,
    /// "Test" for Go, "test" for Swift). Empty/absent means no prefix (PascalCase subject).
    public var testSymbolPrefix: String?

    /// Case of the subject portion of a generated test name: "snake" or "pascal".
    public var testSymbolCase: String?

    /// Single-line comment token for this language (e.g. "#" for Python/Ruby/Shell,
    /// "--" for Lua). Absent means the "//" default.
    public var lineComment: String?

    /// Trivial 1-line body for graduated compile-check gate.
    /// Used to test if the scaffold's imports are valid before committing to a full fill.
    /// E.g. "    pass" for Python, "    // trivial" for Go, "    return;" for Java.
    public var trivialBody: String?

    /// Patterns that indicate a compile/build error (not a test failure).
    /// Used to classify "0 tests ran" output as a build error.
    public var compileErrorPatterns: [String]?

    /// Exit code that indicates a compile error (e.g. 101 for Rust, 2 for Go)
    public var compileErrorExitCode: Int?

    /// Template for appending a file filter to the test command.
    /// Placeholders: {file} = full relative path, {fileName} = basename,
    /// {testName} = basename without test suffix/extension, {testClass} = PascalCase class name.
    /// Example: "--tests *{testClass}" (Gradle), "-R {testName}" (ctest), "--filter {testName}" (Swift)
    /// If nil, the default heuristic in appendFileFilter is used.
    public var testFilterTemplate: String?

    /// When true, the test command should not have a file filter appended
    /// (e.g. `make test` which doesn't accept file arguments).
    public var testFilterDisabled: Bool?

    /// Regexes to extract passed test count from test output.
    /// Each pattern must have a capture group (\d+) for the count.
    /// Tried in order; first match wins. Falls back to generic patterns if none match.
    public var passedCountPatterns: [String]?

    /// Distinctive substrings that identify this language's test output for
    /// deterministic got/want extraction when the caller did not provide a language.
    public var testOutputFingerprints: [String]?

    /// Regexes to extract failed test count from test output.
    /// Each pattern must have a capture group (\d+) for the count.
    public var failedCountPatterns: [String]?

    /// Regexes to extract total test count (passed = total - failed).
    /// Used for formats like "Tests run: N" where passed isn't stated directly.
    public var totalCountPatterns: [String]?

    /// Strings in test output that indicate all tests passed (e.g. "Passed!", "ok", "BUILD SUCCESSFUL").
    /// Checked after compile/build error exclusions.
    public var testPassIndicators: [String]?

    /// Regex matching a namespace/package declaration line (e.g. `^package\s+\S+` for Go).
    /// When set, template extraction replaces the matched line with the `namespaceTemplate`.
    /// Used to make templates portable across directories/packages.
    public var namespacePattern: String?

    /// Template string for the namespace declaration with a `{package}` placeholder.
    /// E.g. `"package {package}"` for Go, `"package {package};"` for Java.
    public var namespaceTemplate: String?

    /// How to derive the namespace/package value from a directory path.
    /// - `"dirname"`: last path component, lowercased (Go)
    /// - `"dotpath"`: directory path relative to a source root, dots as separators (Java/Kotlin)
    /// - `"backslash"`: directory path relative to source root, backslash separators (PHP)
    /// If nil, namespace adaptation is disabled for this language.
    public var namespaceDerivation: String?

    /// Source-root prefixes to strip before deriving a namespace/package path.
    /// Example: ["src/main/java", "src/test/java"] for Java.
    public var namespaceRoots: [String]?

    /// When true, test files in the same directory share a namespace (e.g. Go package scope).
    /// The agent should extract helper functions from siblings and avoid redeclaring them.
    public var testNamespaceSharing: Bool?

    /// Warning text injected into prompts when testNamespaceSharing is true.
    /// Tells the LLM about shared namespace rules for this language.
    public var namespaceWarning: String?

    /// Regexes to extract individual failing test names from test output.
    /// Each pattern must have a capture group for the test name.
    /// Falls back to generic patterns if not specified.
    public var failedTestNamePatterns: [String]?

    /// Default import lines for new test files in this language.
    /// Used when DirectoryMetadata.importConventions is not available.
    public var defaultTestImports: [String]?

    /// Common assertion patterns used by this language's test frameworks.
    /// Used for reference in prompts and for assertion detection.
    public var assertionPatterns: [String]?

    /// Package manifest file names for this language (e.g. "go.mod", "package.json").
    /// Used for package root detection and metadata sharding.
    public var packageManifests: [String]?
}

public struct LanguageConfigRegistry: Sendable {

    public static let shared = LanguageConfigRegistry()

    /// Build tools allowed by `run_build_command`. Derived from all language configs
    /// plus universal tools. Centralized here to avoid duplication.
    public static let allowedBuildTools: Set<String> = {
        var tools: Set<String> = [
            "swift", "npm", "npx", "yarn", "pnpm", "cargo", "go", "make",
            "cmake", "ctest", "pytest", "python", "pip", "dotnet", "mvn",
            "gradle", "gradlew", "./gradlew", "bundle", "ruby", "php",
            "composer", "uv"
        ]
        return tools
    }()

    public let configs: [LanguageConfig]

    private let configsByExtension: [String: LanguageConfig]

    /// Union of all languages' package manifest file names.
    public static var allPackageManifests: Set<String> {
        var result = Set<String>()
        for config in shared.configs {
            if let manifests = config.packageManifests { result.formUnion(manifests) }
        }
        return result
    }

    init(canonPackRegistry: CanonPackRegistry = .shared) {
        configs = Self.loadFromResources()

        var byID: [String: LanguageConfig] = [:]
        for config in configs {
            byID[config.id.lowercased()] = config
        }
        var byExtension: [String: LanguageConfig] = [:]
        for pack in canonPackRegistry.packs {
            guard let config = byID[pack.id.lowercased()] else { continue }
            for ext in pack.extensions {
                let normalized = CanonPackRegistry.normalizedExtension(ext)
                guard !normalized.isEmpty else { continue }
                byExtension[normalized] = config
            }
        }
        for config in configs {
            for ext in config.extensions {
                let normalized = CanonPackRegistry.normalizedExtension(ext)
                guard !normalized.isEmpty else { continue }
                if byExtension[normalized] == nil {
                    byExtension[normalized] = config
                }
            }
        }
        configsByExtension = byExtension
    }

    /// Decode language configs from the single bundled catalog that the Harn
    /// pipelines also read. `LanguageConfig` declares the subset of catalog keys
    /// the Swift host needs; Codable ignores the pipeline-only keys.
    static func loadFromResources() -> [LanguageConfig] {
        guard let resourceURL = BurinCoreResources.bundle.url(
            forResource: "language-catalog",
            withExtension: "json",
            subdirectory: "pipelines/data"
        ) else {
            preconditionFailure(
                "Missing BurinCore resource: Resources/pipelines/data/language-catalog.json"
            )
        }

        let configs: [LanguageConfig]
        do {
            let data = try Data(contentsOf: resourceURL)
            configs = try JSONDecoder().decode([LanguageConfig].self, from: data)
        } catch {
            preconditionFailure("Failed to decode bundled language catalog: \(error)")
        }

        guard !configs.isEmpty else {
            preconditionFailure("Bundled language catalog decoded to zero entries")
        }
        return configs
    }

    /// Find the config for a file extension
    public func config(forExtension ext: String) -> LanguageConfig? {
        configsByExtension[CanonPackRegistry.normalizedExtension(ext)]
    }

    /// All extensions routed to a language config after applying harn-canon
    /// pack routes first and bundled language JSON extensions as fallback.
    public var recognizedExtensions: [String] {
        configsByExtension.keys.sorted()
    }

    /// Check if a filename is a test file for any language
    public func isTestFile(_ filename: String) -> Bool {
        let normalized = filename.lowercased()
        return configs.contains { config in
            config.testFilePatterns.contains { pattern in
                let normalizedPattern = pattern.lowercased()
                return normalized.contains(normalizedPattern)
                    || normalized.hasSuffix(normalizedPattern)
            }
        }
    }
}
