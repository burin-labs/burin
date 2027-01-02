//
//  CoreLSPManagerTests.swift
//  BurinCoreTests
//
//  Tests for CoreLSPManager. These test the manager's coordination logic
//  without actually starting real LSP servers (which require installed binaries).
//

import XCTest
@testable import BurinCore
@testable import LSPClient

final class CoreLSPManagerTests: XCTestCase {

    private var tempDir: String!
    private var syntheticServerSource: String {
        get throws {
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Fixtures/lsp-scope-server.py")
            return try String(contentsOf: fixture, encoding: .utf8)
        }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "burin-lsp-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    private func managerWithoutServers() -> CoreLSPManager {
        CoreLSPManager(projectRoot: tempDir, registry: LSPServerRegistry(configs: []))
    }

    // MARK: - Initialization

    // MARK: - Server status

    func testHasServerReturnsFalseBeforeStarting() {
        let manager = CoreLSPManager(projectRoot: tempDir)
        XCTAssertFalse(manager.hasServer(forExtension: "swift"))
        XCTAssertFalse(manager.hasServer(forExtension: "ts"))
    }

    func testHasServerReturnsFalseForUnknownExtension() {
        let manager = CoreLSPManager(projectRoot: tempDir)
        XCTAssertFalse(manager.hasServer(forExtension: "xyz"))
    }

    // MARK: - startServers with no-op registry

    func testStartServersWithNoConfigsDoesNothing() async {
        let registry = LSPServerRegistry(configs: [])
        let manager = CoreLSPManager(projectRoot: tempDir, registry: registry)
        await manager.startServers(forExtensions: ["swift", "ts", "py"])
        XCTAssertTrue(manager.activeLanguageIds.isEmpty)
    }

    func testStartServersWithUnresolvableConfigsDoesNothing() async {
        let config = LSPLanguageConfig(
            languageId: "fake",
            serverName: "Fake",
            candidates: [.init("/nonexistent/fake-lsp")],
            arguments: [],
            fileExtensions: ["fake"]
        )
        let registry = LSPServerRegistry(configs: [config])
        let manager = CoreLSPManager(projectRoot: tempDir, registry: registry)
        await manager.startServers(forExtensions: ["fake"])
        XCTAssertTrue(manager.activeLanguageIds.isEmpty)
    }

    func testScanServerAddedAfterManagerConstructionIsDiscovered() async throws {
        let manager = CoreLSPManager(projectRoot: tempDir, workspaceTrust: .trusted)
        XCTAssertNil(manager.registry.configuration(forExtension: "vendor"))

        let bin = URL(fileURLWithPath: tempDir).appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let server = bin.appendingPathComponent("vendor-lsp")
        try FileManager.default.createSymbolicLink(
            at: server, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true")
        )
        var metadata = DirectoryMetadata()
        metadata.set(MetadataNamespace.toolchain, "languageServers", .list([
            .dict([
                "languageId": .string("vendor"),
                "command": .string("vendor-lsp"),
                "fileExtensions": .list([.string("vendor")])
            ])
        ]))
        var store = DirectoryMetadataStore()
        store.entries["packages/vendor"] = metadata
        try store.save(to: tempDir)

        await manager.startServers(forExtensions: [])
        XCTAssertEqual(
            manager.registry.resolve(forExtension: "vendor")?.executablePath,
            URL(fileURLWithPath: WorkspaceTrustStore.normalizedProjectRoot(tempDir)).appendingPathComponent("bin/vendor-lsp").path
        )
    }

    #if !os(Windows)
    func testAServerHearsOfAddedFoldersThePersonTrusts() async throws {
        let root = URL(fileURLWithPath: tempDir)
        let folders = ["project", "trusted", "refused", "never-asked"].map { root.appendingPathComponent($0) }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // A store of its own, so that no answer reaches a person's real one.
        let trust = WorkspaceTrustStore(filePath: root.appendingPathComponent("workspace-trust.json").path)
        guard trust.path.hasPrefix(tempDir + "/") else { return XCTFail("the store is outside the test's folder") }
        XCTAssertNotNil(trust.setTrustLevel(.trusted, forProjectRoot: folders[1].path))
        XCTAssertNotNil(trust.setTrustLevel(.untrusted, forProjectRoot: folders[2].path))

        let expected: [(package: String?, heard: [String])] = [(nil, ["project", "trusted"]), (folders[0].path, ["project"])]
        for (package, heard) in expected {
            let server = root.appendingPathComponent(package == nil ? "project-lsp" : "package-lsp")
            try syntheticServerSource.write(to: server, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
            var config = LSPLanguageConfig(
                languageId: "vendor", serverName: "Vendor", candidates: [.init(server.path)],
                arguments: [], fileExtensions: ["vendor"]
            )
            config.scopeRoot = package
            let manager = CoreLSPManager(
                projectRoot: folders[0].path, additionalRoots: folders.dropFirst().map(\.path),
                registry: LSPServerRegistry(configs: [config]), trustStore: trust
            )
            await manager.startServers(forExtensions: ["vendor"])
            let names = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: server.path + ".folders")))
            XCTAssertEqual(names, heard, "a server with a package of its own serves only that")
            await manager.stopAll()
        }
    }

    func testSiblingToolchainsKeepSeparateSessionsAndWorkspaceRoots() async throws {
        var store = DirectoryMetadataStore()
        for name in ["first", "second"] {
            let package = URL(fileURLWithPath: tempDir).appendingPathComponent(name)
            let bin = package.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let server = bin.appendingPathComponent("\(name)-lsp")
            try syntheticServerSource.write(to: server, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
            var metadata = DirectoryMetadata()
            metadata.set(MetadataNamespace.toolchain, "languageServers", .list([.dict([
                "languageId": .string("vendor"), "command": .string("\(name)-lsp"),
                "fileExtensions": .list([.string("vendor")])
            ])]))
            store.entries[name] = metadata
            try name.write(to: package.appendingPathComponent("source.vendor"), atomically: true, encoding: .utf8)
        }
        try store.save(to: tempDir)
        let alias = URL(fileURLWithPath: tempDir).appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: tempDir)
        let manager = CoreLSPManager(projectRoot: alias.path, workspaceTrust: .trusted)
        for name in ["first", "second", "first"] {
            let package = alias.appendingPathComponent(name)
            let query = await manager.referenceQuery(path: package.appendingPathComponent("source.vendor").path, line: 0, character: 0)
            XCTAssertTrue(query.success, "the selected server must answer, not merely exist")
            let unsaved = package.appendingPathComponent("unsaved.vendor").path
            await manager.openDocument(path: unsaved, content: name)
            let unsavedQuery = await manager.referenceQuery(path: unsaved, line: 0, character: 0)
            XCTAssertTrue(unsavedQuery.success, "an unsaved aliased document must reach its scoped server")
            XCTAssertTrue(manager.hasServer(forPath: package.appendingPathComponent("source.vendor").path))
            let server = package.appendingPathComponent("bin/\(name)-lsp").path
            XCTAssertEqual(try String(contentsOfFile: server + ".root", encoding: .utf8), LSPFileURI.uri(forPath: WorkspaceTrustStore.normalizedProjectRoot(package.path)))
            XCTAssertEqual(try String(contentsOfFile: server + ".opened", encoding: .utf8), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: server + ".stopped"))
        }
        XCTAssertEqual(manager.activeLanguageIds, ["vendor"])
        let outside = URL(fileURLWithPath: tempDir).appendingPathComponent("outside.vendor")
        try "outside".write(to: outside, atomically: true, encoding: .utf8)
        let unavailable = await LSPRPC.handle(
            op: "diagnostics", args: ["path": .string(outside.path)],
            projectRoot: tempDir, manager: manager
        )
        XCTAssertEqual(unavailable.objectValue?["available"]?.boolValue, false,
                       "a running sibling server cannot suppress this file's static fallback")
        await manager.stopAll()
    }

    /// Files change between two questions. The answer to the second one must not
    /// come from the text the server got for the first one.
    func testAQuestionIsAnsweredForTheTextOnDisk() async throws {
        let server = URL(fileURLWithPath: tempDir).appendingPathComponent("vendor-lsp")
        try syntheticServerSource.write(to: server, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        let manager = CoreLSPManager(projectRoot: tempDir, registry: LSPServerRegistry(configs: [LSPLanguageConfig(
            languageId: "vendor", serverName: "Vendor", candidates: [.init(server.path)],
            arguments: [], fileExtensions: ["vendor"]
        )]))
        let asked = URL(fileURLWithPath: tempDir).appendingPathComponent("asked.vendor")
        let other = URL(fileURLWithPath: tempDir).appendingPathComponent("other.vendor")
        func ask(_ file: URL) async {
            let query = await manager.referenceQuery(path: file.path, line: 0, character: 0)
            XCTAssertTrue(query.success)
        }
        /// The changes the server got since a document was last opened.
        func changes() throws -> [[String]] {
            guard let data = FileManager.default.contents(atPath: server.path + ".changed") else { return [] }
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[Any]])
            return sent.map { $0.map { "\($0)" } }
        }
        try "other 1".write(to: other, atomically: true, encoding: .utf8)
        try "asked 1".write(to: asked, atomically: true, encoding: .utf8)
        await ask(other)
        await ask(asked)
        await ask(asked)
        XCTAssertEqual(try changes(), [], "nothing changed, so nothing is sent")

        try "asked 2".write(to: asked, atomically: true, encoding: .utf8)
        await ask(asked)
        XCTAssertEqual(try changes(), [["2", "asked 2"]])

        try "other 2".write(to: other, atomically: true, encoding: .utf8)
        await ask(asked)
        XCTAssertEqual(try changes(), [["2", "asked 2"], ["2", "other 2"]], "the answer can name places in the other file")

        try FileManager.default.removeItem(at: other)
        await ask(asked)
        XCTAssertEqual(try String(contentsOfFile: server.path + ".closed", encoding: .utf8), LSPFileURI.uri(forPath: other.path))
        await manager.stopAll()
    }

    func testServerStartupFallsBackToNextInstalledCandidate() async throws {
        let first = URL(fileURLWithPath: tempDir).appendingPathComponent("vendor-lsp-broken")
        let second = URL(fileURLWithPath: tempDir).appendingPathComponent("vendor-lsp-working")
        try "#!/bin/sh\nexit 1\n".write(to: first, atomically: true, encoding: .utf8)
        try syntheticServerSource.write(to: second, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: first.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: second.path)
        let registry = LSPServerRegistry(configGroups: [
            [LSPLanguageConfig(
                languageId: "vendor", serverName: "Installed fallback",
                candidates: [.init(second.path)],
                arguments: [], fileExtensions: ["vendor"]
            )],
            [LSPLanguageConfig(
                languageId: "vendor", serverName: "Discovered first choice",
                candidates: [.init(first.path)],
                arguments: [], fileExtensions: ["vendor"]
            )]
        ])
        let manager = CoreLSPManager(projectRoot: tempDir, registry: registry)
        let source = URL(fileURLWithPath: tempDir).appendingPathComponent("source.vendor")
        try "old = 1\n".write(to: source, atomically: true, encoding: .utf8)

        await manager.ensureServer(forExtension: "vendor")

        XCTAssertTrue(manager.hasServer(forExtension: "vendor"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path + ".started"))
        let noReferences = await manager.referenceQuery(path: source.path, line: 0, character: 0)
        XCTAssertTrue(noReferences.success, "an empty LSP reference response is a measured zero")
        XCTAssertTrue(noReferences.locations.isEmpty)
        let nullReferences = await manager.referenceQuery(path: source.path, line: 0, character: 1)
        XCTAssertTrue(nullReferences.success, "the protocol's null reference response is also a measured zero")
        XCTAssertTrue(nullReferences.locations.isEmpty)
        await manager.stopAll()
    }

    func testRunningServerAdoptsRescanAndStopsRemovedExecutable() async throws {
        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        python.arguments = ["python3", "--version"]
        guard (try? python.run()) != nil else { throw XCTSkip("python3 is unavailable") }
        python.waitUntilExit()
        guard python.terminationStatus == 0 else { throw XCTSkip("python3 is unavailable") }
        let first = URL(fileURLWithPath: tempDir).appendingPathComponent("vendor-lsp-a")
        let second = URL(fileURLWithPath: tempDir).appendingPathComponent("vendor-lsp-b")
        try syntheticServerSource.write(to: first, atomically: true, encoding: .utf8)
        try syntheticServerSource.write(to: second, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: first.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: second.path)
        let configDir = URL(fileURLWithPath: tempDir).appendingPathComponent(".burin")
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let configFile = configDir.appendingPathComponent("lsp-servers.json")
        func select(_ path: String?) throws {
            let configs = path.map { selected in
                [LSPLanguageConfig(
                    languageId: "vendor", serverName: "Vendor",
                    candidates: [.init("/usr/bin/env", extraArgs: ["python3", selected])],
                    arguments: [], fileExtensions: [".vendor"]
                )]
            } ?? []
            try JSONEncoder().encode(configs).write(to: configFile, options: .atomic)
        }
        func hasMarker(_ path: String) async throws -> Bool {
            for _ in 0..<100 {
                if FileManager.default.fileExists(atPath: path) { return true }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            return false
        }

        try select(first.path)
        let manager = CoreLSPManager(projectRoot: tempDir, workspaceTrust: .trusted)
        await manager.ensureServer(forExtension: "vendor")
        XCTAssertTrue(manager.hasServer(forExtension: "vendor"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path + ".started"))
        let document = URL(fileURLWithPath: tempDir).appendingPathComponent("project.vendor")
        try "saved version".write(to: document, atomically: true, encoding: .utf8)
        await manager.openDocument(path: document.path, content: "unsaved version")
        let firstOpened = try await hasMarker(first.path + ".opened")
        XCTAssertTrue(firstOpened)

        try select(second.path)
        XCTAssertFalse(manager.hasServer(forExtension: "vendor"), "a stale executable is not available")
        await manager.ensureServer(forExtension: "vendor")
        XCTAssertTrue(manager.hasServer(forExtension: "vendor"))
        let firstStopped = try await hasMarker(first.path + ".stopped")
        XCTAssertTrue(firstStopped)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path + ".started"))
        let secondOpened = try await hasMarker(second.path + ".opened")
        XCTAssertTrue(secondOpened)
        XCTAssertEqual(try String(contentsOfFile: second.path + ".opened", encoding: .utf8), "unsaved version")

        try select(nil)
        await manager.ensureServer(forExtension: "vendor")
        XCTAssertFalse(manager.hasServer(forExtension: "vendor"))
        XCTAssertTrue(manager.activeLanguageIds.isEmpty)
        let secondStopped = try await hasMarker(second.path + ".stopped")
        XCTAssertTrue(secondStopped)
    }
    #endif

    // MARK: - Server status callback

    // MARK: - stopAll

    func testStopAllOnEmptyManagerDoesNotCrash() async {
        let manager = CoreLSPManager(projectRoot: tempDir)
        await manager.stopAll()
        XCTAssertTrue(manager.activeLanguageIds.isEmpty)
    }

    // MARK: - IDE features without running servers

    func testGotoDefinitionReturnsEmptyWithoutServer() async {
        let manager = managerWithoutServers()
        let result = await manager.gotoDefinition(path: "/tmp/test.swift", line: 0, character: 0)
        XCTAssertTrue(result.isEmpty)
    }

    func testFindReferencesReturnsEmptyWithoutServer() async {
        let manager = managerWithoutServers()
        let result = await manager.findReferences(path: "/tmp/test.swift", line: 0, character: 0)
        XCTAssertTrue(result.isEmpty)
    }

    func testColdTypeScriptServerFindsReferencesAcrossFiles() async throws {
        let manager: CoreLSPManager
        if let executable = ProcessInfo.processInfo.environment["BURIN_TEST_TYPESCRIPT_LSP"] {
            let command = URL(fileURLWithPath: executable).lastPathComponent
            let argumentsJSON = ProcessInfo.processInfo.environment["BURIN_TEST_TYPESCRIPT_LSP_ARGUMENTS"] ?? "[\"--stdio\"]"
            let arguments = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String])
            let bin = URL(fileURLWithPath: tempDir).appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: bin.appendingPathComponent(command),
                withDestinationURL: URL(fileURLWithPath: executable)
            )
            var metadata = DirectoryMetadata()
            metadata.set(MetadataNamespace.toolchain, "languageServers", .list([
                .dict([
                    "languageId": .string("typescript"),
                    "command": .string(command),
                    "arguments": .list(arguments.map { .string($0) }),
                    "fileExtensions": .list([.string("ts")])
                ])
            ]))
            var store = DirectoryMetadataStore()
            store.entries["."] = metadata
            try store.save(to: tempDir)
            manager = CoreLSPManager(projectRoot: tempDir, workspaceTrust: .trusted)
            XCTAssertEqual(
                manager.registry.resolve(forExtension: "ts")?.executablePath,
                URL(fileURLWithPath: WorkspaceTrustStore.normalizedProjectRoot(tempDir)).appendingPathComponent("bin/\(command)").path
            )
            XCTAssertEqual(manager.registry.resolve(forExtension: "ts")?.arguments, arguments)
        } else {
            manager = CoreLSPManager(projectRoot: tempDir)
        }
        guard manager.registry.resolve(forExtension: "ts") != nil else {
            throw XCTSkip("No TypeScript language server is installed")
        }
        guard let sdk = ProcessInfo.processInfo.environment["BURIN_TEST_TYPESCRIPT_SDK"],
              FileManager.default.fileExists(atPath: sdk) else {
            throw XCTSkip("Set BURIN_TEST_TYPESCRIPT_SDK to an installed TypeScript package")
        }

        let modules = (tempDir as NSString).appendingPathComponent("node_modules")
        try FileManager.default.createDirectory(atPath: modules, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: (modules as NSString).appendingPathComponent("typescript"),
            withDestinationPath: sdk
        )

        let source = (tempDir as NSString).appendingPathComponent("source.ts")
        let consumer = (tempDir as NSString).appendingPathComponent("consumer.ts")
        try "export function oldName() { return 1 }\n".write(toFile: source, atomically: true, encoding: .utf8)
        try "import { oldName } from './source'\noldName()\n"
            .write(toFile: consumer, atomically: true, encoding: .utf8)
        try "{\"compilerOptions\":{\"module\":\"ESNext\"},\"include\":[\"*.ts\"]}\n"
            .write(toFile: (tempDir as NSString).appendingPathComponent("tsconfig.json"),
                   atomically: true, encoding: .utf8)

        XCTAssertFalse(manager.hasServer(forExtension: "ts"), "the request must start from a cold server")
        let query = await manager.referenceQuery(path: source, line: 0, character: 16)
        XCTAssertTrue(manager.hasServer(forExtension: "ts"), "the server must remain active through the request")
        await manager.stopAll()

        XCTAssertTrue(query.success)
        let found = Set(query.locations.map(\.uri))
        XCTAssertTrue(found.contains(LSPFileURI.uri(forPath: source)))
        XCTAssertTrue(found.contains(LSPFileURI.uri(forPath: consumer)), "found URIs: \(found.sorted())")
    }

    func testHoverReturnsNilWithoutServer() async {
        let manager = managerWithoutServers()
        let result = await manager.hover(path: "/tmp/test.swift", line: 0, character: 0)
        XCTAssertNil(result)
    }

    // MARK: - Workspace edits

    func testWorkspaceEditPreservesMultiLinePrefixAndSuffix() {
        let edit = LSPTextEdit(
            range: LSPRange(
                start: LSPPosition(line: 0, character: 4),
                end: LSPPosition(line: 1, character: 3)
            ),
            newText: "replacement"
        )

        let result = LSPWorkspaceEditApplier.apply([edit], to: "let foo\nbar baz\n")

        XCTAssertEqual(result, "let replacement baz\n")
    }

    func testWorkspaceEditUsesUTF16CharacterOffsets() {
        let edit = LSPTextEdit(
            range: LSPRange(
                start: LSPPosition(line: 0, character: 1),
                end: LSPPosition(line: 0, character: 3)
            ),
            newText: "b"
        )

        let result = LSPWorkspaceEditApplier.apply([edit], to: "a😀c")

        XCTAssertEqual(result, "abc")
    }
}
