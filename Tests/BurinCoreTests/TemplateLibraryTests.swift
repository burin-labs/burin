//
//  TemplateLibraryTests.swift
//  BurinCoreTests
//
//  Tests for the template library: model, persistence, query, rendering.
//

import XCTest
@testable import BurinCore

final class TemplateLibraryTests: XCTestCase {

    private var tempDir: String!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "burin-template-test-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    // MARK: - Model

    func testTemplateCreation() {
        let tmpl = Template(
            id: "go-unit-test", label: "Go unit test",
            description: "Standard Go test", category: "unit-test",
            language: "go", scope: .file, directory: "internal/manifest",
            fileName: "go-unit-test.tmpl"
        )
        XCTAssertEqual(tmpl.id, "go-unit-test")
        XCTAssertEqual(tmpl.scope, .file)
        XCTAssertEqual(tmpl.placeholders, ["testName", "body"])
    }

    // MARK: - CRUD

    func testAddAndGet() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        let tmpl = Template(
            id: "go-unit-test", label: "Go unit test",
            description: "Standard Go test", category: "unit-test",
            language: "go", scope: .file, fileName: "go-unit-test.tmpl"
        )
        let content = "package main\n\nfunc Test{testName}(t *testing.T) {\n\t{body}\n}"
        try library.add(template: tmpl, content: content)

        let result = library.get(id: "go-unit-test")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.template.id, "go-unit-test")
        XCTAssertEqual(result?.content, content)
    }

    func testGetByLabel() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        let tmpl = Template(
            id: "ts-vitest", label: "TypeScript Vitest",
            description: "Vitest test file", category: "unit-test",
            language: "typescript", scope: .file, fileName: "ts-vitest.tmpl"
        )
        try library.add(template: tmpl, content: "import { describe } from 'vitest'")

        let result = library.get(byLabel: "typescript vitest")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.template.id, "ts-vitest")
    }

    func testDuplicateIdThrows() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        let tmpl = Template(
            id: "test", label: "Test", description: "", category: "test",
            language: "go", scope: .file, fileName: "test.tmpl"
        )
        try library.add(template: tmpl, content: "test")
        XCTAssertThrowsError(try library.add(template: tmpl, content: "test2"))
    }

    func testDelete() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        let tmpl = Template(
            id: "del-me", label: "Delete Me", description: "", category: "test",
            language: "go", scope: .file, fileName: "del-me.tmpl"
        )
        try library.add(template: tmpl, content: "test")
        XCTAssertNotNil(library.get(id: "del-me"))
        try library.delete(id: "del-me")
        XCTAssertNil(library.get(id: "del-me"))
    }

    // MARK: - List and filter

    func testListWithFilters() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        try library.add(template: Template(
            id: "go-1", label: "Go 1", description: "", category: "unit-test",
            language: "go", scope: .file, fileName: "go-1.tmpl"
        ), content: "")
        try library.add(template: Template(
            id: "ts-1", label: "TS 1", description: "", category: "unit-test",
            language: "typescript", scope: .file, fileName: "ts-1.tmpl"
        ), content: "")
        try library.add(template: Template(
            id: "go-2", label: "Go 2", description: "", category: "snippet",
            language: "go", scope: .snippet, fileName: "go-2.tmpl"
        ), content: "")

        XCTAssertEqual(library.list().count, 3)
        XCTAssertEqual(library.list(language: "go").count, 2)
        XCTAssertEqual(library.list(language: "typescript").count, 1)
        XCTAssertEqual(library.list(category: "unit-test").count, 2)
        XCTAssertEqual(library.list(language: "go", category: "snippet").count, 1)
    }

    // MARK: - Best match resolution

    func testBestMatchExactDirectory() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        try library.add(template: Template(
            id: "go-generic", label: "Go generic", description: "", category: "unit-test",
            language: "go", scope: .file, fileName: "go-generic.tmpl"
        ), content: "generic")
        try library.add(template: Template(
            id: "go-manifest", label: "Go manifest", description: "", category: "unit-test",
            language: "go", scope: .file, directory: "internal/manifest",
            fileName: "go-manifest.tmpl"
        ), content: "manifest-specific")

        // Exact directory match wins
        let match = library.bestMatch(
            language: "go", category: "unit-test", directory: "internal/manifest"
        )
        XCTAssertEqual(match?.template.id, "go-manifest")
        XCTAssertEqual(match?.content, "manifest-specific")
    }

    func testBestMatchFallsBackToProjectWide() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        try library.add(template: Template(
            id: "go-generic", label: "Go generic", description: "", category: "unit-test",
            language: "go", scope: .file, fileName: "go-generic.tmpl"
        ), content: "generic")

        // No directory match → falls back to project-wide
        let match = library.bestMatch(
            language: "go", category: "unit-test", directory: "some/other/dir"
        )
        XCTAssertEqual(match?.template.id, "go-generic")
    }

    func testBestMatchDoesNotFallBackAcrossCategories() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        try library.add(template: Template(
            id: "go-class", label: "Go class", description: "", category: "class",
            language: "go", scope: .file, fileName: "go-class.tmpl"
        ), content: "class")

        let match = library.bestMatch(
            language: "go", category: "handler", directory: "internal/daemon/handlers"
        )
        XCTAssertNil(match)
    }

    // MARK: - Rendering

    func testRender() {
        let content = "func Test{testName}(t *testing.T) {\n\t{body}\n}"
        let rendered = TemplateLibrary.render(content, replacements: [
            "testName": "ParseEmpty",
            "body": "// test code"
        ])
        XCTAssertEqual(rendered, "func TestParseEmpty(t *testing.T) {\n\t// test code\n}")
    }

    // MARK: - Persistence

    func testSaveAndLoad() throws {
        let library = TemplateLibrary(projectRoot: tempDir)
        try library.add(template: Template(
            id: "persist-test", label: "Persist", description: "Test persistence",
            category: "unit-test", language: "go", scope: .file,
            fileName: "persist-test.tmpl", compilable: true
        ), content: "package main\n\nfunc Test() {}")
        try library.save()

        let loaded = TemplateLibrary.load(from: tempDir)
        XCTAssertEqual(loaded.manifest.templates.count, 1)
        XCTAssertEqual(loaded.manifest.templates[0].id, "persist-test")
        XCTAssertEqual(loaded.manifest.templates[0].compilable, true)

        let content = loaded.get(id: "persist-test")
        XCTAssertNotNil(content)
        XCTAssertTrue(content!.content.contains("package main"))
    }
}

// MARK: - TemplateResolver tests

final class TemplateResolverTests: XCTestCase {

    func testDeriveTestNameGo() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "internal/manifest/parser_extra_test.go", ext: "go"),
            "TestParserExtra"
        )
    }

    func testDeriveTestNameTypeScript() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "src/routes/__tests__/health.test.ts", ext: "ts"),
            "Health"
        )
    }

    func testDeriveTestNameSwift() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "Tests/SysMonCoreTests/DiskProviderTests.swift", ext: "swift"),
            "testDiskProvider"
        )
    }

    func testDeriveTestNamePython() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "tests/unit/test_experiment_service.py", ext: "py"),
            "test_experiment_service"
        )
    }

    func testDeriveTestNameRuby() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "spec/models/payment_spec.rb", ext: "rb"),
            "Payment"
        )
    }

    func testDeriveTestNameJava() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "src/test/java/com/example/TagServiceTest.java", ext: "java"),
            "TagService"
        )
    }

    func testDeriveTestNameCpp() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "tests/unit/command_parser_test.cpp", ext: "cpp"),
            "CommandParser"
        )
    }

    func testDeriveTestNameRust() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "crates/logq-query/tests/parser_extra_test.rs", ext: "rs"),
            "test_parser_extra"
        )
    }

    func testDeriveTestNameCsharp() {
        XCTAssertEqual(
            TemplateResolver.deriveTestName(from: "tests/TodoServiceExtraTests.cs", ext: "cs"),
            "TodoServiceExtra"
        )
    }

    func testToPascalCase() {
        XCTAssertEqual(TemplateResolver.toPascalCase("parser_extra"), "ParserExtra")
        XCTAssertEqual(TemplateResolver.toPascalCase("user-service"), "UserService")
        XCTAssertEqual(TemplateResolver.toPascalCase("health"), "Health")
        XCTAssertEqual(TemplateResolver.toPascalCase("DiskProvider"), "DiskProvider")
    }

    func testInferCategory() {
        XCTAssertEqual(TemplateResolver.inferCategory(for: "tests/unit/test_foo.py"), "unit-test")
        XCTAssertEqual(TemplateResolver.inferCategory(for: "src/routes/__tests__/health.test.ts"), "unit-test")
        XCTAssertEqual(TemplateResolver.inferCategory(for: "spec/models/payment_spec.rb"), "unit-test")
        XCTAssertEqual(TemplateResolver.inferCategory(for: "e2e/login.test.ts"), "integration-test")
        XCTAssertEqual(TemplateResolver.inferCategory(for: "src/handlers/user.go"), "handler")
        XCTAssertEqual(TemplateResolver.inferCategory(for: "src/models/user.ts"), "model")
        XCTAssertEqual(TemplateResolver.inferCategory(for: "src/utils/crypto.ts"), "helper")
    }
}

final class TemplateDiscoveryTests: XCTestCase {

    func testFindSourceDirectoriesKeepsDirectoriesThatAlsoContainTests() {
        let projectRoot = NSTemporaryDirectory() + "template-discovery-source-dirs-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        let discovery = TemplateDiscovery(projectRoot: projectRoot)
        let scanResult = ScanResult(
            project: ProjectMetadata(rootPath: projectRoot),
            folders: [],
            files: [
                FileRecord(id: "1", relativePath: "internal/daemon/handlers/list.go", fileName: "list.go", language: "go"),
                FileRecord(id: "2", relativePath: "internal/daemon/handlers/list_test.go", fileName: "list_test.go", language: "go")
            ],
            symbols: [],
            dependencies: [],
            repoMap: ""
        )

        let directories = discovery.findSourceDirectories(scanResult: scanResult)

        XCTAssertEqual(directories.count, 1)
        XCTAssertEqual(directories.first?.0, "internal/daemon/handlers")
        XCTAssertEqual(directories.first?.1, ["internal/daemon/handlers/list.go"])
    }

    func testExtractPlaceholdersReturnsSortedUniqueValues() {
        let placeholders = TemplateDiscovery(projectRoot: NSTemporaryDirectory()).extractPlaceholders(from: """
        func {name}() {
            let x = {value}
            print({value})
        }
        """)

        XCTAssertEqual(placeholders, ["name", "value"])
    }

    func testTemplateChecksWaitForTrust() throws {
        let projectRoot = NSTemporaryDirectory() + "template-discovery-trust-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        let discovery = TemplateDiscovery(projectRoot: projectRoot)
        let library = TemplateLibrary(projectRoot: projectRoot)
        try library.add(template: Template(
            id: "sh-script", label: "Script", description: "", category: "script",
            language: "sh", scope: .file, fileName: "sh-script.tmpl"
        ), content: "echo {name}")
        let scan = ScanResult.empty(projectRoot: projectRoot)

        discovery.validateAllTemplates(library: library, scanResult: scan)
        XCTAssertEqual(library.manifest.templates.map(\.compilable), [false])

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: projectRoot)
        discovery.validateAllTemplates(library: library, scanResult: scan)
        XCTAssertEqual(library.manifest.templates.map(\.compilable), [true])
    }

    func testDiscoverGeneratesCategoryAwareSourceTemplatesFromSmallDirectories() {
        let projectRoot = NSTemporaryDirectory() + "template-discovery-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let handlersDir = (projectRoot as NSString).appendingPathComponent("internal/daemon/handlers")
        try? FileManager.default.createDirectory(atPath: handlersDir, withIntermediateDirectories: true)
        try? """
        package handlers

        func Status() error {
            return nil
        }
        """.write(
            toFile: (handlersDir as NSString).appendingPathComponent("status.go"),
            atomically: true,
            encoding: .utf8
        )
        try? """
        package handlers

        import "testing"

        func TestStatus(t *testing.T) {
        }
        """.write(
            toFile: (handlersDir as NSString).appendingPathComponent("status_test.go"),
            atomically: true,
            encoding: .utf8
        )

        let scanResult = ScanResult(
            project: ProjectMetadata(rootPath: projectRoot),
            folders: [],
            files: [
                FileRecord(id: "1", relativePath: "internal/daemon/handlers/status.go", fileName: "status.go", language: "go"),
                FileRecord(id: "2", relativePath: "internal/daemon/handlers/status_test.go", fileName: "status_test.go", language: "go")
            ],
            symbols: [],
            dependencies: [],
            repoMap: ""
        )
        let library = TemplateLibrary(projectRoot: projectRoot)
        let discovery = TemplateDiscovery(projectRoot: projectRoot)

        discovery.discover(scanResult: scanResult, library: library)

        let match = library.bestMatch(
            language: "go",
            category: "handler",
            directory: "internal/daemon/handlers",
            targetPath: "internal/daemon/handlers/new_status.go"
        )
        XCTAssertNotNil(match)
        XCTAssertEqual(match?.template.category, "handler")
        XCTAssertEqual(match?.template.sampleFile, "internal/daemon/handlers/status.go")
    }

    func testDiscoverSynthesizesMetadataBackedTestTemplateWhenNoExactTemplateExists() throws {
        let projectRoot = NSTemporaryDirectory() + "template-discovery-metadata-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let testsDir = (projectRoot as NSString).appendingPathComponent("tests")
        try FileManager.default.createDirectory(atPath: testsDir, withIntermediateDirectories: true)
        try """
        import { describe } from "vitest"

        describe("health", () => {})
        """.write(
            toFile: (testsDir as NSString).appendingPathComponent("health.test.ts"),
            atomically: true,
            encoding: .utf8
        )

        var store = DirectoryMetadataStore()
        var testsMetadata = DirectoryMetadata()
        testsMetadata.testFramework = "vitest"
        testsMetadata.testFunctionTemplate = "it(\"{testName}\", () => {\n\t{body}\n})"
        testsMetadata.set(
            MetadataNamespace.test,
            "testFileTemplate",
            .string("import { describe, it, expect } from \"vitest\"\n\nit(\"{testName}\", () => {\n\t{body}\n})")
        )
        store.entries["tests"] = testsMetadata
        try store.save(to: projectRoot)

        let scanResult = ScanResult(
            project: ProjectMetadata(rootPath: projectRoot),
            folders: [],
            files: [
                FileRecord(
                    id: "1",
                    relativePath: "tests/health.test.ts",
                    fileName: "health.test.ts",
                    language: "ts"
                )
            ],
            symbols: [],
            dependencies: [],
            repoMap: ""
        )

        let library = TemplateLibrary(projectRoot: projectRoot)
        let discovery = TemplateDiscovery(projectRoot: projectRoot)
        discovery.discover(scanResult: scanResult, library: library)

        let template = try XCTUnwrap(library.manifest.templates.first(where: { $0.id.contains("metadata") }))
        let content = try XCTUnwrap(library.get(id: template.id)?.content)
        XCTAssertEqual(template.directory, "tests")
        XCTAssertEqual(template.category, "unit-test")
        XCTAssertTrue(content.contains("{testName}"))
        XCTAssertTrue(content.contains("{body}"))
        XCTAssertTrue(content.contains("vitest"))
    }
}
