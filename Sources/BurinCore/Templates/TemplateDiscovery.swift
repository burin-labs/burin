//
//  TemplateDiscovery.swift
//  BurinCore
//
//  Discovers and extracts file templates from a codebase.
//  Two-tier approach:
//    1. Deterministic extraction (tree-sitter + pattern matching) — fast, no LLM
//    2. LLM-assisted discovery — finds additional patterns, snippets, and non-standard templates
//
//  Templates are compile-validated before being added to the library.
//

import Foundation

public class TemplateDiscovery {
    public enum Mode {
        case deterministicOnly
        case full
    }

    let projectRoot: String
    private let provider: LLMProviderInfo?
    let validator: TemplateValidator

    public init(projectRoot: String, provider: LLMProviderInfo? = nil) {
        self.projectRoot = projectRoot
        self.provider = provider
        self.validator = TemplateValidator(projectRoot: projectRoot)
    }

    /// Discover templates from the codebase and populate the library.
    /// Phase 1: Deterministic extraction from test/source files (no LLM)
    /// Phase 2: LLM-assisted discovery for additional patterns (optional)
    public func discover(
        scanResult: ScanResult,
        library: TemplateLibrary,
        mode: Mode = .full
    ) async {
        let metadataStore = DirectoryMetadataStore.load(from: projectRoot)
        let testDirs = findTestDirectories(scanResult: scanResult)
        let sourceDirs = findSourceDirectories(scanResult: scanResult)

        // Phase 1: Deterministic extraction from test files
        for (dir, files) in testDirs {
            for (tmpl, content) in extractTestTemplatesFromSamples(
                directory: dir, files: files, scanResult: scanResult
            ) {
                do {
                    try library.add(template: tmpl, content: content)
                } catch {
                    // Template with this ID already exists — skip
                }
            }
        }

        // Phase 1b: Deterministic extraction from source files
        for (dir, files) in sourceDirs {
            for (tmpl, content) in extractSourceTemplatesFromSamples(
                directory: dir, files: files
            ) {
                do {
                    try library.add(template: tmpl, content: content)
                } catch { /* skip duplicates */ }
            }
        }

        synthesizeMetadataTemplates(
            metadataStore: metadataStore,
            scanResult: scanResult,
            testDirs: testDirs,
            sourceDirs: sourceDirs,
            library: library
        )

        // Phase 2: LLM-assisted discovery (if provider available)
        if mode == .full, let provider = provider {
            await discoverWithLLM(
                testDirs: testDirs, sourceDirs: sourceDirs,
                scanResult: scanResult, library: library, provider: provider
            )
        }

        // Phase 3: Compile-validate all file-scope templates
        validateAllTemplates(library: library, scanResult: scanResult)
    }

    // MARK: - Phase 1: Deterministic test template extraction

    private func extractTestTemplatesFromSamples(
        directory: String,
        files: [String],
        scanResult: ScanResult
    ) -> [(Template, String)] {
        var results: [(Template, String)] = []
        for samplePath in files.sorted() {
            let fullPath = (projectRoot as NSString).appendingPathComponent(samplePath)
            guard let content = try? String(contentsOfFile: fullPath, encoding: .utf8) else { continue }

            let ext = URL(fileURLWithPath: samplePath).pathExtension
            let langConfig = LanguageConfigRegistry.shared.config(forExtension: ext)
            let language = langConfig?.id ?? ext

            guard let template = extractTemplateFromContent(
                content, filePath: samplePath, ext: ext, isTest: true
            ) else { continue }

            let dirName = URL(fileURLWithPath: directory).lastPathComponent
            let subject = TemplateResolver.deriveTemplateSubject(from: samplePath)
            let id = "\(language)-unit-test-\(directory.replacingOccurrences(of: "/", with: "-"))-\(subject)"
            let relatedPath = relatedSourcePath(forTestSample: samplePath, scanResult: scanResult)

            var placeholders = ["testName", "body"]
            if langConfig?.namespacePattern != nil { placeholders.append("package") }

            let tmpl = Template(
                id: id,
                label: "\(language.capitalized) unit test (\(dirName): \(subject))",
                description: "Unit test template extracted from \(samplePath)",
                category: "unit-test",
                language: language,
                scope: .file,
                directory: directory,
                sampleFile: samplePath,
                relatedPath: relatedPath,
                fileName: "\(id).tmpl",
                placeholders: placeholders,
                compilable: false
            )
            results.append((tmpl, template))
        }
        return results
    }

    private func extractSourceTemplatesFromSamples(
        directory: String,
        files: [String]
    ) -> [(Template, String)] {
        var results: [(Template, String)] = []
        for samplePath in files.sorted().prefix(8) {
            let fullPath = (projectRoot as NSString).appendingPathComponent(samplePath)
            guard let content = try? String(contentsOfFile: fullPath, encoding: .utf8) else { continue }

            let ext = URL(fileURLWithPath: samplePath).pathExtension
            let langConfig = LanguageConfigRegistry.shared.config(forExtension: ext)
            let language = langConfig?.id ?? ext

            guard let template = extractTemplateFromContent(
                content, filePath: samplePath, ext: ext, isTest: false
            ) else { continue }

            let dirName = URL(fileURLWithPath: directory).lastPathComponent
            let subject = TemplateResolver.deriveTemplateSubject(from: samplePath)
            let category = TemplateResolver.inferCategory(for: samplePath)
            let id = "\(language)-\(category)-\(directory.replacingOccurrences(of: "/", with: "-"))-\(subject)"

            var placeholders = ["name", "body"]
            if langConfig?.namespacePattern != nil { placeholders.append("package") }

            let tmpl = Template(
                id: id,
                label: "\(language.capitalized) \(category) (\(dirName): \(subject))",
                description: "Source template extracted from \(samplePath)",
                category: category,
                language: language,
                scope: .file,
                directory: directory,
                sampleFile: samplePath,
                relatedPath: samplePath,
                fileName: "\(id).tmpl",
                placeholders: placeholders,
                compilable: false
            )
            results.append((tmpl, template))
        }
        return results
    }

    private func relatedSourcePath(forTestSample samplePath: String, scanResult: ScanResult) -> String? {
        let ext = URL(fileURLWithPath: samplePath).pathExtension
        let stripped = TemplateResolver.deriveTemplateSubject(from: samplePath)
        let directory = (samplePath as NSString).deletingLastPathComponent
        let fileSet = Set(scanResult.files.map(\.relativePath))

        let candidates = [
            "\(directory)/\(stripped).\(ext)"
        ]
        for candidate in candidates where fileSet.contains(candidate) {
            return candidate
        }

        for file in scanResult.files where (file.relativePath as NSString).deletingLastPathComponent == directory {
            let fileSubject = TemplateResolver.deriveTemplateSubject(from: file.relativePath)
            if fileSubject == stripped && !LanguageConfigRegistry.shared.isTestFile(file.relativePath) {
                return file.relativePath
            }
        }
        return nil
    }

    /// Extract a template from file content by keeping the structural boilerplate
    /// and replacing the first function body with a placeholder.
    /// For languages with namespace declarations (Go, Java, Kotlin, C#, PHP),
    /// replaces the declaration with a `{package}` placeholder so templates are portable.
    private func extractTemplateFromContent(
        _ content: String, filePath: String, ext: String, isTest: Bool
    ) -> String? {
        let lines = content.components(separatedBy: "\n")
        guard lines.count >= 5 else { return nil }

        if isTest {
            return extractTestTemplatePreamble(lines: lines, ext: ext)
        }

        var templateLines: [String] = []
        var state = FunctionScanState()

        // Normalize namespace declarations to {package} so templates can be
        // adapted when used in a different directory/package.
        let langConfig = LanguageConfigRegistry.shared.config(forExtension: ext)
        let normalizedLines = normalizeNamespaceLines(lines, langConfig: langConfig)

        for line in normalizedLines {
            if state.afterFirstFunction { break }
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if !state.foundFirstFunction {
                scanForFunctionDecl(
                    line: line, trimmed: trimmed, ext: ext, isTest: isTest,
                    state: &state, templateLines: &templateLines
                )
            } else if state.inFirstFunction {
                consumeFunctionBody(trimmed: trimmed, line: line, state: &state, templateLines: &templateLines)
            }
        }

        if !state.foundFirstFunction {
            let stubFunc = isTest ? Self.defaultTestStub(ext: ext) : Self.defaultSourceStub(ext: ext)
            templateLines.append("")
            templateLines.append(stubFunc)
        }

        let result = templateLines.joined(separator: "\n")
        guard result.count >= 20 else { return nil }
        return result
    }

    private func extractTestTemplatePreamble(lines: [String], ext: String) -> String? {
        var templateLines: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if Self.isFunctionDeclaration(trimmed, ext: ext, isTest: true)
                || Self.isFunctionDeclaration(trimmed, ext: ext, isTest: false) {
                break
            }
            templateLines.append(line)
        }

        while templateLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            templateLines.removeLast()
        }

        if templateLines.isEmpty {
            return nil
        }

        templateLines.append("")
        templateLines.append(Self.defaultTestStub(ext: ext))
        let result = templateLines.joined(separator: "\n")
        guard result.count >= 20 else { return nil }
        return result
    }

    /// Replace namespace/package declaration lines with the language's `namespaceTemplate`.
    /// Driven by `LanguageConfig.namespacePattern` — no-op for languages without one.
    private func normalizeNamespaceLines(_ lines: [String], langConfig: LanguageConfig?) -> [String] {
        guard let pattern = langConfig?.namespacePattern,
              let template = langConfig?.namespaceTemplate,
              let regex = try? NSRegularExpression(pattern: pattern) else {
            return lines
        }
        return lines.map { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            if regex.firstMatch(in: trimmed, range: range) != nil {
                return template
            }
            return line
        }
    }

    private struct FunctionScanState {
        var inFirstFunction = false
        var braceDepth = 0
        var foundFirstFunction = false
        var afterFirstFunction = false
    }

    // swiftlint:disable:next function_parameter_count
    private func scanForFunctionDecl(
        line: String, trimmed: String, ext: String, isTest: Bool,
        state: inout FunctionScanState, templateLines: inout [String]
    ) {
        guard Self.isFunctionDeclaration(trimmed, ext: ext, isTest: isTest) else {
            templateLines.append(line)
            return
        }
        state.foundFirstFunction = true
        state.inFirstFunction = true
        templateLines.append(line)
        state.braceDepth += trimmed.filter({ $0 == "{" }).count
        state.braceDepth -= trimmed.filter({ $0 == "}" }).count

        if ext == "py" {
            templateLines.append("    {body}")
            state.afterFirstFunction = true
        } else if state.braceDepth <= 0 && trimmed.hasSuffix("}") {
            templateLines[templateLines.count - 1] = line.replacingOccurrences(
                of: trimmed, with: trimmed.replacingOccurrences(of: "}", with: "\n\t{body}\n}")
            )
            state.afterFirstFunction = true
        }
    }

    private func consumeFunctionBody(
        trimmed: String, line: String,
        state: inout FunctionScanState, templateLines: inout [String]
    ) {
        state.braceDepth += trimmed.filter({ $0 == "{" }).count
        state.braceDepth -= trimmed.filter({ $0 == "}" }).count
        if state.braceDepth <= 0 {
            templateLines.append("\t{body}")
            templateLines.append(line)
            state.inFirstFunction = false
            state.afterFirstFunction = true
        }
    }
}

// MARK: - Function detection helpers (data-driven)

extension TemplateDiscovery {

    /// Patterns that indicate a function declaration, keyed by file extension.
    /// Each entry is (prefixes for test mode, prefixes for source mode).
    /// A nil value means "use same patterns for both test and source".
    static let funcDeclPatterns: [String: (test: [String], source: [String])] = [
        "go": (test: ["func Test"], source: ["func "]),
        "swift": (test: ["func test"], source: ["func "]),
        "py": (test: ["def test_"], source: ["def "]),
        "rs": (test: ["fn ", "#[test]"], source: ["fn ", "#[test]"]),
        "cpp": (test: ["TEST(", "TEST_F("], source: ["TEST(", "TEST_F("]),
        "c": (test: ["TEST(", "TEST_F("], source: ["TEST(", "TEST_F("]),
        "hpp": (test: ["TEST(", "TEST_F("], source: ["TEST(", "TEST_F("])
    ]

    /// Extensions that share the same JS/TS detection logic.
    static let jsTsExtensions: Set<String> = ["ts", "tsx", "js", "jsx"]

    /// Extensions that share the same JVM detection logic.
    static let jvmExtensions: Set<String> = ["java", "kt"]

    static func isFunctionDeclaration(_ line: String, ext: String, isTest: Bool) -> Bool {
        if let patterns = funcDeclPatterns[ext] {
            let prefixes = isTest ? patterns.test : patterns.source
            return prefixes.contains(where: { line.hasPrefix($0) || line.contains($0) })
        }
        if jsTsExtensions.contains(ext) {
            return line.contains("it(") || line.contains("test(") || line.hasPrefix("describe(")
                || line.hasPrefix("function ") || line.hasPrefix("export function ")
        }
        if jvmExtensions.contains(ext) {
            return line.contains("@Test") || line.contains("void ") || line.contains("fun ")
        }
        if ext == "rb" {
            return line.hasPrefix("it ") || line.hasPrefix("describe ") || line.hasPrefix("def ")
        }
        if ext == "cs" {
            return line.contains("[Fact]") || line.contains("[Test]") || line.contains("void ")
        }
        if ext == "php" {
            return line.hasPrefix("public function test") || line.contains("function test")
        }
        return line.hasPrefix("func ") || line.hasPrefix("function ") || line.hasPrefix("def ")
    }

    static let testStubs: [String: String] = [
        "go": "func Test{testName}(t *testing.T) {\n\t{body}\n}",
        "ts": "it(\"{testName}\", () => {\n\t{body}\n})",
        "tsx": "it(\"{testName}\", () => {\n\t{body}\n})",
        "swift": "func test{testName}() {\n\t{body}\n}",
        "py": "def test_{testName}():\n    {body}",
        "rb": "it \"{testName}\" do\n\t{body}\nend",
        "java": "@Test\nvoid test{testName}() {\n\t{body}\n}",
        "kt": "@Test\nfun test{testName}() {\n\t{body}\n}",
        "cpp": "TEST({testName}, Example) {\n\t{body}\n}",
        "cs": "[Fact]\npublic void Test{testName}() {\n\t{body}\n}",
        "rs": "#[test]\nfn test_{testName}() {\n\t{body}\n}",
        "php": "public function test{testName}(): void {\n\t{body}\n}"
    ]

    static let sourceStubs: [String: String] = [
        "go": "func {name}() {\n\t{body}\n}",
        "ts": "export function {name}() {\n\t{body}\n}",
        "tsx": "export function {name}() {\n\t{body}\n}",
        "swift": "func {name}() {\n\t{body}\n}",
        "py": "def {name}():\n    {body}"
    ]

    static func defaultTestStub(ext: String) -> String {
        testStubs[ext] ?? "func {testName}() {\n\t{body}\n}"
    }

    static func defaultSourceStub(ext: String) -> String {
        sourceStubs[ext] ?? "func {name}() {\n\t{body}\n}"
    }
}

// MARK: - Validation and directory discovery

extension TemplateDiscovery {

    /// The checks build the project, so they wait until it is trusted.
    func validateAllTemplates(library: TemplateLibrary, scanResult: ScanResult) {
        guard WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) else { return }
        for (idx, tmpl) in library.manifest.templates.enumerated() {
            guard tmpl.scope == .file, !tmpl.compilable else { continue }
            guard let content = library.get(id: tmpl.id)?.content else { continue }

            let langConfig = LanguageConfigRegistry.shared.config(
                forExtension: validator.extensionForLanguage(tmpl.language)
            )
            let result = validator.validate(
                template: tmpl, content: content, langConfig: langConfig
            )

            if result.passed {
                library.manifest.templates[idx].compilable = true
                library.manifest.templates[idx].compiledAt = Date()
            }
        }
    }

    func findTestDirectories(scanResult: ScanResult) -> [(String, [String])] {
        var dirFiles: [String: [String]] = [:]
        for file in scanResult.files where LanguageConfigRegistry.shared.isTestFile(file.relativePath) {
            let ext = URL(fileURLWithPath: file.relativePath).pathExtension
            guard LanguageConfigRegistry.shared.config(forExtension: ext) != nil else { continue }
            let dir = (file.relativePath as NSString).deletingLastPathComponent
            dirFiles[dir, default: []].append(file.relativePath)
        }
        return dirFiles.sorted { $0.key < $1.key }
    }

    func findSourceDirectories(scanResult: ScanResult) -> [(String, [String])] {
        var dirFiles: [String: [String]] = [:]
        for file in scanResult.files {
            let path = file.relativePath
            guard !LanguageConfigRegistry.shared.isTestFile(path) else { continue }
            let ext = URL(fileURLWithPath: path).pathExtension
            guard LanguageConfigRegistry.shared.config(forExtension: ext) != nil else { continue }
            let dir = (path as NSString).deletingLastPathComponent
            dirFiles[dir, default: []].append(path)
        }
        return dirFiles.sorted { $0.key < $1.key }
    }

    private func synthesizeMetadataTemplates(
        metadataStore: DirectoryMetadataStore?,
        scanResult: ScanResult,
        testDirs: [(String, [String])],
        sourceDirs: [(String, [String])],
        library: TemplateLibrary
    ) {
        guard let metadataStore else { return }

        addMetadataBackedTestTemplates(
            metadataStore: metadataStore,
            scanResult: scanResult,
            testDirs: testDirs,
            library: library
        )
        addMetadataBackedSourceTemplates(
            metadataStore: metadataStore,
            sourceDirs: sourceDirs,
            library: library
        )
    }

    private func addMetadataBackedTestTemplates(
        metadataStore: DirectoryMetadataStore,
        scanResult: ScanResult,
        testDirs: [(String, [String])],
        library: TemplateLibrary
    ) {
        for (directory, files) in testDirs {
            guard let samplePath = files.first else { continue }
            let ext = URL(fileURLWithPath: samplePath).pathExtension
            let language = LanguageConfigRegistry.shared.config(forExtension: ext)?.id ?? ext
            guard !hasExactTemplate(
                library: library,
                language: language,
                category: "unit-test",
                directory: directory
            ) else {
                continue
            }
            let metadata = metadataStore.resolve(directory: directory)
            guard let content = metadataBackedTestTemplate(
                metadata: metadata,
                directory: directory,
                samplePath: samplePath
            ) else {
                continue
            }
            let dirName = URL(fileURLWithPath: directory).lastPathComponent
            let labelPrefix = metadata.testFramework?.capitalized ?? language.capitalized
            let id = metadataTemplateID(
                language: language,
                category: "unit-test",
                directory: directory
            )
            let template = Template(
                id: id,
                label: "\(labelPrefix) unit test (\(dirName))",
                description: "Metadata-derived unit test template for \(directory)",
                category: "unit-test",
                language: language,
                scope: .file,
                directory: directory,
                sampleFile: samplePath,
                relatedPath: relatedSourcePath(forTestSample: samplePath, scanResult: scanResult),
                fileName: "\(id).tmpl",
                placeholders: extractPlaceholders(from: content),
                compilable: false
            )
            try? library.add(template: template, content: content)
        }
    }

    private func addMetadataBackedSourceTemplates(
        metadataStore: DirectoryMetadataStore,
        sourceDirs: [(String, [String])],
        library: TemplateLibrary
    ) {
        for (directory, files) in sourceDirs {
            guard let samplePath = files.first else { continue }
            let ext = URL(fileURLWithPath: samplePath).pathExtension
            let language = LanguageConfigRegistry.shared.config(forExtension: ext)?.id ?? ext
            let category = TemplateResolver.inferCategory(for: samplePath)
            guard !hasExactTemplate(
                library: library,
                language: language,
                category: category,
                directory: directory
            ) else {
                continue
            }
            let metadata = metadataStore.resolve(directory: directory)
            guard let content = metadataBackedSourceTemplate(
                metadata: metadata,
                directory: directory,
                samplePath: samplePath
            ) else {
                continue
            }
            let dirName = URL(fileURLWithPath: directory).lastPathComponent
            let id = metadataTemplateID(
                language: language,
                category: category,
                directory: directory
            )
            let template = Template(
                id: id,
                label: "\(language.capitalized) \(category) (\(dirName))",
                description: "Metadata-derived \(category) template for \(directory)",
                category: category,
                language: language,
                scope: .file,
                directory: directory,
                sampleFile: samplePath,
                relatedPath: samplePath,
                fileName: "\(id).tmpl",
                placeholders: extractPlaceholders(from: content),
                compilable: false
            )
            try? library.add(template: template, content: content)
        }
    }

    private func metadataBackedTestTemplate(
        metadata: DirectoryMetadata,
        directory: String,
        samplePath: String
    ) -> String? {
        let ext = URL(fileURLWithPath: samplePath).pathExtension
        let langConfig = LanguageConfigRegistry.shared.config(forExtension: ext)

        if let testFileTemplate = metadata.get(MetadataNamespace.test, "testFileTemplate")?.stringValue,
           let prepared = prepareMetadataTestTemplate(
                testFileTemplate,
                samplePath: samplePath,
                ext: ext
           ) {
            return prepared
        }

        var importLines = metadataImportLines(
            metadata.get(MetadataNamespace.facts, "testImports")?.stringValue
        )
        if importLines.isEmpty {
            importLines = metadata.importConventions ?? []
        }
        if importLines.isEmpty {
            importLines = langConfig?.defaultTestImports ?? []
        }

        if let moduleImport = metadata.get(MetadataNamespace.test, "moduleUnderTestImport")?.stringValue,
           !moduleImport.isEmpty,
           !importLines.contains(moduleImport) {
            importLines.append(moduleImport)
        }
        for helperImport in metadata.get(MetadataNamespace.test, "helperImports")?.stringList ?? [] where !importLines.contains(helperImport) {
            importLines.append(helperImport)
        }

        let functionTemplate = metadata.testFunctionTemplate?.contains("{body}") == true
            ? metadata.testFunctionTemplate ?? Self.defaultTestStub(ext: ext)
            : Self.defaultTestStub(ext: ext)

        var lines: [String] = []
        if let namespaceLine = namespaceTemplateLine(directory: directory, langConfig: langConfig) {
            lines.append(namespaceLine)
            if !importLines.isEmpty {
                lines.append("")
            }
        }
        lines.append(contentsOf: importLines)
        if !lines.isEmpty {
            lines.append("")
        }
        lines.append(functionTemplate)
        return normalizeMetadataTemplate(lines.joined(separator: "\n"))
    }

    private func metadataBackedSourceTemplate(
        metadata: DirectoryMetadata,
        directory: String,
        samplePath: String
    ) -> String? {
        let ext = URL(fileURLWithPath: samplePath).pathExtension
        let langConfig = LanguageConfigRegistry.shared.config(forExtension: ext)
        let fullPath = (projectRoot as NSString).appendingPathComponent(samplePath)

        if let content = try? String(contentsOfFile: fullPath, encoding: .utf8),
           let extracted = extractTemplateFromContent(
                content,
                filePath: samplePath,
                ext: ext,
                isTest: false
           ) {
            return extracted
        }

        var importLines = metadataImportLines(
            metadata.get(MetadataNamespace.facts, "sourceImports")?.stringValue
        )
        if importLines.isEmpty {
            importLines = metadata.importConventions ?? []
        }
        guard !importLines.isEmpty
                || metadata.get(MetadataNamespace.codebase, "fileCreationPattern")?.stringValue != nil else {
            return nil
        }

        var lines: [String] = []
        if let namespaceLine = namespaceTemplateLine(directory: directory, langConfig: langConfig) {
            lines.append(namespaceLine)
            if !importLines.isEmpty {
                lines.append("")
            }
        }
        lines.append(contentsOf: importLines)
        if !lines.isEmpty {
            lines.append("")
        }
        lines.append(Self.defaultSourceStub(ext: ext))
        return normalizeMetadataTemplate(lines.joined(separator: "\n"))
    }

    private func prepareMetadataTestTemplate(
        _ template: String,
        samplePath: String,
        ext: String
    ) -> String? {
        let normalized = normalizeMetadataTemplate(template)
        if normalized.contains("{body}") && normalized.contains("{testName}") {
            return normalized
        }
        return extractTemplateFromContent(
            normalized,
            filePath: samplePath,
            ext: ext,
            isTest: true
        )
    }

    private func metadataTemplateID(language: String, category: String, directory: String) -> String {
        let sanitizedDirectory = directory.isEmpty
            ? "root"
            : directory.replacingOccurrences(of: "/", with: "-")
        return "\(language)-\(category)-\(sanitizedDirectory)-metadata"
    }

    private func hasExactTemplate(
        library: TemplateLibrary,
        language: String,
        category: String,
        directory: String
    ) -> Bool {
        library.manifest.templates.contains {
            $0.language == language && $0.category == category && $0.directory == directory
        }
    }

    private func metadataImportLines(_ block: String?) -> [String] {
        guard let block else { return [] }
        return block
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func normalizeMetadataTemplate(_ template: String) -> String {
        template
            .components(separatedBy: .newlines)
            .drop(while: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func namespaceTemplateLine(directory: String, langConfig: LanguageConfig?) -> String? {
        guard let langConfig,
              let derivation = langConfig.namespaceDerivation,
              let template = langConfig.namespaceTemplate else {
            return nil
        }

        let derivedPackage: String
        switch derivation {
        case "dirname":
            let base = URL(fileURLWithPath: directory).lastPathComponent
            guard !base.isEmpty else { return nil }
            derivedPackage = base.lowercased()
        default:
            return nil
        }

        return template.replacingOccurrences(of: "{package}", with: derivedPackage)
    }
}
