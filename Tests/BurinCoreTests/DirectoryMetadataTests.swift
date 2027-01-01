//
//  DirectoryMetadataTests.swift
//  BurinCoreTests
//
//  Tests for DirectoryMetadata, DirectoryMetadataStore hierarchical
//  resolution, compaction, build-from-scan, and serialization.
//

import XCTest
@testable import BurinCore

final class DirectoryMetadataTests: XCTestCase {

    // MARK: - DirectoryMetadata

    func testEmptyMetadata() {
        let meta = DirectoryMetadata()
        XCTAssertTrue(meta.isEmpty)
    }

    func testNonEmptyMetadata() {
        var meta = DirectoryMetadata()
        meta.testFramework = "jest"
        XCTAssertFalse(meta.isEmpty)
    }

    func testSettingNullRemovesNamespaceField() {
        var meta = DirectoryMetadata()
        meta.set(MetadataNamespace.test, "framework", .string("pytest"))
        XCTAssertEqual(meta.get(MetadataNamespace.test, "framework")?.stringValue, "pytest")

        meta.set(MetadataNamespace.test, "framework", .null)

        XCTAssertNil(meta.get(MetadataNamespace.test, "framework"))
        XCTAssertNil(meta.namespace(MetadataNamespace.test))
    }

    func testChurnGroundedFactBlocksAccessorUsesSchemaFreeNamespace() {
        var meta = DirectoryMetadata()
        meta.churnGroundedFactBlocks = [
            "schema_version": .int(1),
            "facts": .list([
                .dict([
                    "claim": .string("Hot path fact"),
                    "anchor": .dict([
                        "file": .string("src/hot/handler.py"),
                        "content_hash": .string("hash-live")
                    ])
                ])
            ])
        ]

        XCTAssertEqual(
            meta.namespace(MetadataNamespace.churnGroundedFacts)?["schema_version"]?.intValue,
            1
        )
        XCTAssertEqual(
            meta.churnGroundedFactBlocks?["facts"]?.listValue?.first?.dictValue?["claim"]?.stringValue,
            "Hot path fact"
        )

        meta.churnGroundedFactBlocks = nil

        XCTAssertNil(meta.namespace(MetadataNamespace.churnGroundedFacts))
    }

    func testMergeOverridesNonNilFields() {
        var base = DirectoryMetadata()
        base.testFramework = "jest"
        base.testCommand = "npm test"

        var overlay = DirectoryMetadata()
        overlay.testFramework = "vitest"
        overlay.namingConvention = "camelCase"

        base.merge(from: overlay)

        XCTAssertEqual(base.testFramework, "vitest")
        XCTAssertEqual(base.testCommand, "npm test")
        XCTAssertEqual(base.namingConvention, "camelCase")
    }

    func testMergeDoesNotOverrideWithNil() {
        var base = DirectoryMetadata()
        base.testCommand = "npm test"
        base.testFramework = "jest"

        let overlay = DirectoryMetadata() // all nil
        base.merge(from: overlay)

        XCTAssertEqual(base.testCommand, "npm test")
        XCTAssertEqual(base.testFramework, "jest")
    }

    func testRemoveMatchingClearsMatchingFields() {
        var child = DirectoryMetadata()
        child.testCommand = "npm test"
        child.testFramework = "jest"
        child.namingConvention = "camelCase"

        var parent = DirectoryMetadata()
        parent.testCommand = "npm test"
        parent.testFramework = "jest"

        child.removeMatching(parent)

        XCTAssertNil(child.testCommand)
        XCTAssertNil(child.testFramework)
        XCTAssertEqual(child.namingConvention, "camelCase")
    }

    func testRemoveMatchingPreservesDefinedTypes() {
        var child = DirectoryMetadata()
        child.definedTypes = ["Foo"]
        child.testCommand = "npm test"

        var parent = DirectoryMetadata()
        parent.testCommand = "npm test"

        child.removeMatching(parent)

        // testCommand should be removed (matches parent)
        XCTAssertNil(child.testCommand)
        // definedTypes should be preserved (never compacted)
        XCTAssertEqual(child.definedTypes, ["Foo"])
        XCTAssertFalse(child.isEmpty)
    }

    // MARK: - DirectoryMetadataStore Resolution

    func testResolveFromRoot() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.testCommand = "npm test"
        root.testFramework = "jest"
        store.entries["."] = root

        let resolved = store.resolve(directory: "src/routes")
        XCTAssertEqual(resolved.testCommand, "npm test")
        XCTAssertEqual(resolved.testFramework, "jest")
    }

    func testResolveChildOverridesParent() {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.testCommand = "npm test"
        root.testFramework = "jest"
        store.entries["."] = root

        var routes = DirectoryMetadata()
        routes.testCommand = "cd packages/api && npm test"
        store.entries["packages/api"] = routes

        let resolved = store.resolve(directory: "packages/api/src/routes")
        XCTAssertEqual(resolved.testCommand, "cd packages/api && npm test")
        XCTAssertEqual(resolved.testFramework, "jest") // inherited from root
    }

    func testResolveDeepHierarchy() {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.testFramework = "jest"
        root.namingConvention = "camelCase"
        store.entries["."] = root

        var src = DirectoryMetadata()
        src.importConventions = ["import { describe } from 'vitest'"]
        store.entries["src"] = src

        var routes = DirectoryMetadata()
        routes.testCommand = "vitest run src/routes"
        store.entries["src/routes"] = routes

        var tests = DirectoryMetadata()
        tests.testFunctionTemplate = "it('{testName}', () => { {body} })"
        store.entries["src/routes/__tests__"] = tests

        let resolved = store.resolve(directory: "src/routes/__tests__")
        XCTAssertEqual(resolved.testFramework, "jest")
        XCTAssertEqual(resolved.namingConvention, "camelCase")
        XCTAssertEqual(resolved.importConventions, ["import { describe } from 'vitest'"])
        XCTAssertEqual(resolved.testCommand, "vitest run src/routes")
        XCTAssertEqual(resolved.testFunctionTemplate, "it('{testName}', () => { {body} })")
    }

    func testResolveMissingIntermediateNodes() {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.testFramework = "pytest"
        store.entries["."] = root

        var deep = DirectoryMetadata()
        deep.testCommand = "pytest tests/unit"
        store.entries["tests/unit"] = deep

        // No entry for "tests" — should still inherit from root
        let resolved = store.resolve(directory: "tests/unit")
        XCTAssertEqual(resolved.testFramework, "pytest")
        XCTAssertEqual(resolved.testCommand, "pytest tests/unit")
    }

    func testOriginDirectoryReturnsDeepestNamespaceSource() {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.testFramework = "pytest"
        store.entries["."] = root

        var tests = DirectoryMetadata()
        tests.testFramework = "unittest"
        tests.set(MetadataNamespace.test, "setupFiles", .list([.string("tests/conftest.py")]))
        store.entries["tests"] = tests

        var unit = DirectoryMetadata()
        unit.set(MetadataNamespace.test, "setupFileContents", .string("def session():"))
        store.entries["tests/unit"] = unit

        XCTAssertEqual(store.originDirectory(for: "tests/unit/api", namespace: MetadataNamespace.test), "tests/unit")
        XCTAssertEqual(
            store.originDirectory(
                for: "tests/unit/api",
                namespace: MetadataNamespace.test,
                key: "framework"
            ),
            "tests"
        )
        XCTAssertEqual(
            store.originDirectory(
                for: "tests/unit/api",
                namespace: MetadataNamespace.test,
                key: "setupFileContents"
            ),
            "tests/unit"
        )
    }

    func testResolveEmptyStore() {
        let store = DirectoryMetadataStore()
        let resolved = store.resolve(directory: "src/routes")
        XCTAssertTrue(resolved.isEmpty)
    }

    // MARK: - Compaction

    func testCompactRemovesRedundantEntries() {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.testCommand = "npm test"
        root.testFramework = "jest"
        store.entries["."] = root

        // Child has same testCommand as parent — should be compacted away
        var child = DirectoryMetadata()
        child.testCommand = "npm test"
        child.testFramework = "jest"
        store.entries["src"] = child

        store.compact()

        XCTAssertNil(store.entries["src"], "Redundant child entry should be removed")
        XCTAssertNotNil(store.entries["."], "Root entry should be preserved")
    }

    func testCompactPreservesOverrides() {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.testCommand = "npm test"
        store.entries["."] = root

        var child = DirectoryMetadata()
        child.testCommand = "cd packages/api && npm test"
        store.entries["packages/api"] = child

        store.compact()

        XCTAssertNotNil(store.entries["packages/api"], "Override entry should be preserved")
        XCTAssertEqual(store.entries["packages/api"]?.testCommand, "cd packages/api && npm test")
    }

    func testCompactPreservesDefinedTypes() {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.testCommand = "npm test"
        store.entries["."] = root

        var child = DirectoryMetadata()
        child.testCommand = "npm test" // same as parent
        child.definedTypes = ["Foo", "Bar"] // unique to this dir
        store.entries["src"] = child

        store.compact()

        // Entry preserved because definedTypes is never compacted
        XCTAssertNotNil(store.entries["src"])
        XCTAssertEqual(store.entries["src"]?.definedTypes, ["Foo", "Bar"])
        XCTAssertNil(store.entries["src"]?.testCommand) // compacted away
    }

    // MARK: - Build from ScanResult

    func testBuildFromScanResultExtractsTypes() {
        let symbols = [
            SymbolRecord(
                id: "1", name: "StatusOr", kind: .structDecl,
                filePath: "src/lib/status.h", line: 10, signature: ""
            ),
            SymbolRecord(
                id: "2", name: "parse", kind: .function,
                filePath: "src/lib/parser.cpp", line: 20,
                signature: "StatusOr<Config> parse(const std::string& input)"
            ),
            SymbolRecord(
                id: "3", name: "format", kind: .function,
                filePath: "src/lib/parser.cpp", line: 40,
                signature: "std::string format(const Config& config)"
            )
        ]

        let scanResult = ScanResult(
            project: ProjectMetadata(),
            folders: [],
            files: [],
            symbols: symbols,
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)

        let libMeta = store.entries["src/lib"]
        XCTAssertNotNil(libMeta)
        XCTAssertEqual(libMeta?.definedTypes, ["StatusOr"])
        XCTAssertTrue(libMeta?.publicSignatures?.count == 2)
    }

    func testBuildFromScanResultExtractsImports() {
        var ctx = DirectoryContext()
        ctx.importExamples = ["import Foundation", "import BurinCore"]

        let folder = FolderRecord(
            id: "src/models", relativePath: "src/models",
            fileCount: 3, lineCount: 150,
            context: ctx
        )

        let scanResult = ScanResult(
            project: ProjectMetadata(),
            folders: [folder],
            files: [],
            symbols: [
                SymbolRecord(
                    id: "1", name: "User", kind: .structDecl,
                    filePath: "src/models/User.swift", line: 5
                )
            ],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)

        let modelsMeta = store.entries["src/models"]
        XCTAssertEqual(modelsMeta?.importConventions, ["import Foundation", "import BurinCore"])
    }
}

// MARK: - Serialization, Persistence, readyState, Facts

extension DirectoryMetadataTests {
    func testSerializationRoundTrip() throws {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.testCommand = "npm test"
        root.testFramework = "jest"
        store.entries["."] = root

        var src = DirectoryMetadata()
        src.definedTypes = ["Router", "Handler"]
        src.publicSignatures = ["func handle(req: Request) -> Response"]
        store.entries["src"] = src

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(store)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(DirectoryMetadataStore.self, from: data)

        XCTAssertEqual(decoded.version, DirectoryMetadataStore.currentVersion)
        XCTAssertEqual(decoded.entries.count, 2)
        XCTAssertEqual(decoded.entries["."]?.testCommand, "npm test")
        XCTAssertEqual(decoded.entries["src"]?.definedTypes, ["Router", "Handler"])
    }

    // MARK: - Persistence

    func testSaveAndLoad() throws {
        let tmpDir = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.testFramework = "rspec"
        root.testCommand = "bundle exec rspec"
        root.structureHash = "root-structure"
        root.contentHash = "root-content"
        store.entries["."] = root

        try store.save(to: tmpDir)

        let testShardPath = "\(tmpDir)/.harn/metadata/test/entries.json"
        XCTAssertTrue(FileManager.default.fileExists(atPath: testShardPath))
        let testShard = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: testShardPath)))
                as? [String: Any]
        )
        XCTAssertEqual(testShard["namespace"] as? String, "test")
        let testEntries = try XCTUnwrap(testShard["entries"] as? [String: [String: Any]])
        XCTAssertEqual(testEntries["."]?["framework"] as? String, "rspec")

        let loaded = DirectoryMetadataStore.load(from: tmpDir)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.entries["."]?.testFramework, "rspec")
        XCTAssertEqual(loaded?.entries["."]?.testCommand, "bundle exec rspec")
        XCTAssertEqual(loaded?.entries["."]?.structureHash, "root-structure")
        XCTAssertEqual(loaded?.entries["."]?.contentHash, "root-content")
    }

    func testTextSavedUnderOtherPathRulesIsNotLoaded() throws {
        let root = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        var store = DirectoryMetadataStore()
        store.entries["."] = DirectoryMetadata()
        store.entries["."]?.testFramework = "rspec"
        try store.save(to: root)
        XCTAssertNotNil(MetadataStorage.shared.load(from: root), "text saved under these rules stays")

        try "1 other rules".write(toFile: root + "/.harn/saved-text-rules", atomically: true, encoding: .utf8)
        MetadataStorage.shared.invalidateCache(for: root)
        XCTAssertNil(MetadataStorage.shared.load(from: root)?.entries["."]?.testFramework)
    }

    func testLoadFromMissingFileReturnsNil() {
        let result = DirectoryMetadataStore.load(from: "/nonexistent/path")
        XCTAssertNil(result)
    }

    // MARK: - readyState lifecycle

    func testBuildSetsReadyStateToScanned() {
        let scanResult = ScanResult(
            project: ProjectMetadata(),
            folders: [],
            files: [],
            symbols: [
                SymbolRecord(id: "1", name: "Foo", kind: .structDecl,
                             filePath: "src/foo.py", line: 1)
            ],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)
        let rootState = store.resolve(directory: "")
            .get(MetadataNamespace.classification, "readyState")?.stringValue
        XCTAssertEqual(rootState, "scanned")
    }

    func testBuildCarriesDetectedProjectTestCommandToRootMetadata() {
        let scanResult = ScanResult(
            project: ProjectMetadata(detectedTestCommand: "uv run --with pytest pytest"),
            folders: [],
            files: [],
            symbols: [
                SymbolRecord(id: "1", name: "Foo", kind: .function,
                             filePath: "src/foo.py", line: 1)
            ],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)
        XCTAssertEqual(store.resolve(directory: "").testCommand, "uv run --with pytest pytest")
    }

    func testBuildCarriesDetectedProjectTestFilterToRootMetadata() {
        let scanResult = ScanResult(
            project: ProjectMetadata(detectedTestFilterTemplate: "-R {testName}"),
            folders: [],
            files: [],
            symbols: [
                SymbolRecord(id: "1", name: "Foo", kind: .function,
                             filePath: "tests/foo_test.cpp", line: 1)
            ],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)
        XCTAssertEqual(store.resolve(directory: "").testFilterTemplate, "-R {testName}")
    }

    func testReadyStateAdvancesToEnrichedAndSkilled() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("scanned"))
        store.entries[""] = root

        XCTAssertEqual(
            store.resolve(directory: "").get(MetadataNamespace.classification, "readyState")?.stringValue,
            "scanned"
        )

        // Simulate enrichment completing
        root.set(MetadataNamespace.classification, "readyState", .string("enriched"))
        store.entries[""] = root
        XCTAssertEqual(
            store.resolve(directory: "").get(MetadataNamespace.classification, "readyState")?.stringValue,
            "enriched"
        )

        // Simulate skill generation completing
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        store.entries[""] = root
        XCTAssertEqual(
            store.resolve(directory: "").get(MetadataNamespace.classification, "readyState")?.stringValue,
            "skilled"
        )
    }

    func testFailureOnlyEnrichmentMetadataDoesNotCountAsTier2Success() {
        var store = DirectoryMetadataStore()

        var root = DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("ready_with_gaps"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        root.set(MetadataNamespace.classification, "enrichmentFailureCount", .int(1))
        store.entries[""] = root

        var src = DirectoryMetadata()
        src.set(MetadataNamespace.classification, "enrichmentFailed", .bool(true))
        src.set(MetadataNamespace.enrichment, "lastStatus", .string("failed"))
        src.set(MetadataNamespace.enrichment, "lastError", .string("schema validation failed"))
        store.entries["src"] = src

        XCTAssertFalse(store.hasTier2EnrichmentData)
        XCTAssertEqual(store.enrichmentFailureDirectories, ["src"])
        XCTAssertEqual(store.effectiveReadyState(), "ready_with_gaps")
    }

    func testStaleEnrichmentContractForcesRescan() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        root.set(MetadataNamespace.classification, "enrichmentContractVersion", .int(1))
        store.entries[""] = root

        XCTAssertEqual(store.effectiveReadyState(), "scanned")
    }

    // MARK: - Facts namespace

    func testBuildExtractsFactsForTestDirectory() {
        let testFile = FileRecord(
            id: "1", relativePath: "tests/test_foo.py",
            fileName: "test_foo.py", language: "py"
        )
        var ctx = DirectoryContext()
        ctx.importExamples = ["import pytest", "from mypackage.foo import Foo"]
        let folder = FolderRecord(
            id: "tests", relativePath: "tests", fileCount: 1, lineCount: 20, context: ctx
        )
        let sym = SymbolRecord(
            id: "s1", name: "test_bar", kind: .function,
            filePath: "tests/test_foo.py", line: 5,
            signature: "def test_bar()"
        )
        let scanResult = ScanResult(
            project: ProjectMetadata(),
            folders: [folder],
            files: [testFile],
            symbols: [sym],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)
        let testMeta = store.entries["tests"]

        XCTAssertEqual(testMeta?.isTestDirectory, true)

        // facts/testImports should be set (test directory detected from file name)
        let testImports = testMeta?.get(MetadataNamespace.facts, "testImports")?.stringValue
        XCTAssertNotNil(testImports)
        XCTAssertTrue(testImports?.contains("import pytest") == true)
    }

    func testBuildExtractsFactsForSourceDirectory() {
        var ctx = DirectoryContext()
        ctx.importExamples = ["from flask import Flask"]
        let folder = FolderRecord(
            id: "src", relativePath: "src", fileCount: 2, lineCount: 50, context: ctx
        )
        let sym = SymbolRecord(
            id: "s1", name: "create_app", kind: .function,
            filePath: "src/app.py", line: 3,
            signature: "def create_app() -> Flask", referenceCount: 5
        )
        let file = FileRecord(
            id: "f1", relativePath: "src/app.py",
            fileName: "app.py", language: "py"
        )
        let scanResult = ScanResult(
            project: ProjectMetadata(),
            folders: [folder],
            files: [file],
            symbols: [sym],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)
        let srcMeta = store.entries["src"]

        let sourceImports = srcMeta?.get(MetadataNamespace.facts, "sourceImports")?.stringValue
        XCTAssertNotNil(sourceImports)
        XCTAssertTrue(sourceImports?.contains("from flask import Flask") == true)

        let sigs = srcMeta?.get(MetadataNamespace.facts, "functionSignatures")?.stringList
        XCTAssertNotNil(sigs)
        XCTAssertTrue(sigs?.contains("def create_app() -> Flask") == true)
    }

    func testDeserializesHarnWrittenMetadata() throws {
        // Simulate what the Harn VM writes: entries with isTestDirectory
        let json = """
        {
          "version": 2,
          "generatedAt": "2026-03-29T12:00:00Z",
          "entries": {
            "src": {
              "namespaces": {
                "types": {"definedTypes": ["Foo"]},
                "facts": {"sourceImports": "import os"}
              }
            },
            "tests/unit": {
              "namespaces": {
                "classification": {"isTestDirectory": true, "contentHash": "abc123"}
              }
            },
            "tests/unit/test_core": {
              "namespaces": {
                "classification": {"isTestDirectory": true, "compileCheckCommand": "python -m py_compile"},
                "conventions": {"imports": ["import pytest"]},
                "facts": {"testImports": "import pytest"}
              }
            }
          }
        }
        """
        let data = json.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let store = try decoder.decode(DirectoryMetadataStore.self, from: data)

        XCTAssertEqual(store.entries.count, 3, "All 3 entries should be deserialized")
        XCTAssertTrue(store.entries["tests/unit"]?.isTestDirectory == true)
        XCTAssertTrue(store.entries["tests/unit/test_core"]?.isTestDirectory == true)
        XCTAssertNil(store.entries["src"]?.isTestDirectory)

        let resolved = store.resolve(directory: "tests/unit/test_core")
        XCTAssertTrue(resolved.isTestDirectory == true)
    }

    func testDeserializesActualMetadataFile() throws {
        guard let projectPath = ProcessInfo.processInfo.environment["BURIN_LOCAL_FIXTURE_PROJECT"],
              !projectPath.isEmpty else {
            throw XCTSkip("Set BURIN_LOCAL_FIXTURE_PROJECT to run local fixture tests.")
        }
        guard FileManager.default.fileExists(atPath: projectPath),
              let store = DirectoryMetadataStore.load(from: projectPath) else {
            throw XCTSkip("Local fixture project is not available.")
        }
        let testDirs = store.entries.values.filter { $0.isTestDirectory == true }.count
        XCTAssertGreaterThan(store.entries.count, 0)
        XCTAssertGreaterThan(testDirs, 0)
    }

    func testBuildSurfacesRootDependenciesFromScanResult() {
        // Manifest dependencies are computed by the Harn scanner and arrive on
        // `project.availableDependencies`; Burin only surfaces them as facts.
        let sym = SymbolRecord(
            id: "1", name: "app", kind: .variable,
            filePath: "index.js", line: 1
        )
        let scanResult = ScanResult(
            project: ProjectMetadata(
                rootPath: "/workspace/myapp",
                availableDependencies: ["express", "jest", "pg"]
            ),
            folders: [],
            files: [],
            symbols: [sym],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)
        let deps = store.entries[""]?.get(MetadataNamespace.facts, "availableDependencies")?.stringList
        XCTAssertNotNil(deps)
        XCTAssertTrue(deps?.contains("express") == true)
        XCTAssertTrue(deps?.contains("jest") == true)
    }

    func testBuildSurfacesSubProjectDependenciesFromScanResult() {
        // Each scanner-detected sub-project carries its own declared manifest
        // dependencies, keyed by its project-relative path.
        let scanResult = ScanResult(
            project: ProjectMetadata(
                rootPath: "/workspace/mono",
                availableDependencies: ["turbo"]
            ),
            folders: [],
            files: [],
            symbols: [],
            dependencies: [],
            subProjects: [
                SubProject(
                    path: "/workspace/mono/services/api",
                    name: "api",
                    language: "go",
                    projectMarker: "go.mod",
                    dependencies: ["github.com/gin-gonic/gin"]
                )
            ],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)
        let rootDeps = store.entries[""]?.get(MetadataNamespace.facts, "availableDependencies")?.stringList
        XCTAssertEqual(rootDeps, ["turbo"])
        let apiDeps = store.entries["services/api"]?
            .get(MetadataNamespace.facts, "availableDependencies")?.stringList
        XCTAssertEqual(apiDeps, ["github.com/gin-gonic/gin"])
    }

    func testBuildPromotesDeterministicDirectoryCommandsIntoMetadata() {
        let folder = FolderRecord(
            id: "src",
            relativePath: "src",
            context: {
                var context = DirectoryContext()
                context.testCommand = "cd src && pytest"
                context.buildCommand = "cd src && python -m build"
                return context
            }()
        )
        let sym = SymbolRecord(
            id: "1",
            name: "main",
            kind: .function,
            filePath: "src/main.py",
            line: 1
        )
        let file = FileRecord(
            id: "file-1",
            relativePath: "src/main.py",
            fileName: "main.py",
            language: "py"
        )
        let scanResult = ScanResult(
            project: ProjectMetadata(rootPath: "/tmp/project"),
            folders: [folder],
            files: [file],
            symbols: [sym],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)
        let entry = store.entries["src"]

        XCTAssertEqual(entry?.testCommand, "cd src && pytest")
        XCTAssertEqual(
            entry?.get(MetadataNamespace.codebase, "buildCommand")?.stringValue,
            "cd src && python -m build"
        )
    }

    func testBuildPromotesDeterministicDirectoryTestFilterIntoMetadata() {
        let folder = FolderRecord(
            id: "tests",
            relativePath: "tests",
            context: {
                var context = DirectoryContext()
                context.testCommand = "ctest --output-on-failure"
                context.testFilterTemplate = "-R {testName}"
                return context
            }()
        )
        let scanResult = ScanResult(
            project: ProjectMetadata(rootPath: "/tmp/project"),
            folders: [folder],
            files: [],
            symbols: [
                SymbolRecord(id: "1", name: "FooTest", kind: .function,
                             filePath: "tests/foo_test.cpp", line: 1)
            ],
            dependencies: [],
            repoMap: ""
        )

        let store = DirectoryMetadataStore.build(from: scanResult)

        XCTAssertEqual(store.entries["tests"]?.testFilterTemplate, "-R {testName}")
    }
}
