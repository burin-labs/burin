//
//  LSPServerRegistryTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class LSPServerRegistryTests: XCTestCase {

    // MARK: - Default configs

    func testSemanticServerContractSurvivesResourceProjectionAndEncoding() throws {
        let configs = LSPServerRegistry.loadConfigs(homeDirectory: "/tmp/test-home", bundledHarnLSPPath: nil)
        let rust = try XCTUnwrap(configs.first { $0.languageId == "rust" })
        XCTAssertEqual(rust.semantic?.readiness, .quiescent)
        XCTAssertEqual(rust.semantic?.configurationSections, ["rust-analyzer"])
        let profile = try XCTUnwrap(rust.semantic)
        let roundTrip = try JSONDecoder().decode(LSPLanguageConfig.self, from: JSONEncoder().encode(rust))
        XCTAssertEqual(roundTrip.semantic, profile, "a shared config writer must retain the readiness contract")
        let typescript = try XCTUnwrap(configs.first { $0.languageId == "typescript" })
        XCTAssertEqual(typescript.semantic?.readiness, .projectLoaded)
    }

    func testDefaultConfigsIncludeCommonLanguages() {
        let configs = LSPServerRegistry.defaultConfigs()
        let langIds = configs.map(\.languageId)
        XCTAssertTrue(langIds.contains("swift"))
        XCTAssertTrue(langIds.contains("typescript"))
        XCTAssertTrue(langIds.contains("python"))
        XCTAssertTrue(langIds.contains("go"))
        XCTAssertTrue(langIds.contains("rust"))
    }

    func testEveryCatalogLanguageHasABuiltinServerRoute() {
        let languages = LanguageConfigRegistry.loadFromResources()
        XCTAssertFalse(languages.isEmpty, "the source language catalog must load before checking coverage")
        let registry = LSPServerRegistry()
        let serverLanguageAliases = ["shell": "bash"]
        let missing = languages.filter { language in
            let expectedId = serverLanguageAliases[language.id] ?? language.id
            return !language.extensions.contains {
                registry.configuration(forExtension: $0)?.languageId == expectedId
            }
        }
        XCTAssertTrue(
            missing.isEmpty,
            "languages with no built-in LSP route: \(missing.map(\.id).sorted().joined(separator: ", "))"
        )
    }

    func testAmbiguousHeaderExtensionHasOneDefaultLanguage() {
        let registry = LSPServerRegistry()
        XCTAssertEqual(registry.configuration(forExtension: "h")?.languageId, "c")
        XCTAssertEqual(registry.configuration(forExtension: "hh")?.languageId, "cpp")
        XCTAssertEqual(registry.configuration(forExtension: "hxx")?.languageId, "cpp")
    }

    func testLoadConfigsResolvesPathPlaceholdersFromResource() throws {
        let configs = LSPServerRegistry.loadConfigs(
            homeDirectory: "/tmp/test-home",
            bundledHarnLSPPath: nil
        )

        let typescript = try XCTUnwrap(configs.first(where: { $0.languageId == "typescript" }))
        XCTAssertTrue(typescript.candidates.contains(where: { $0.path == "/tmp/test-home/.npm-global/bin/typescript-language-server" }))

        let harn = try XCTUnwrap(configs.first(where: { $0.languageId == "harn" }))
        XCTAssertFalse(harn.candidates.contains(where: { $0.path == "$BUNDLED_HARN_LSP" }))
        XCTAssertTrue(harn.candidates.contains(where: { $0.path == "/tmp/test-home/.cargo/bin/harn-lsp" }))
    }

    // MARK: - Resolution

    func testResolveReturnsNilForUnknownExtension() {
        let registry = LSPServerRegistry()
        XCTAssertNil(registry.resolve(forExtension: "cobol"))
    }

    func testResolveReturnsNilWhenNoExecutableFound() {
        let config = LSPLanguageConfig(
            languageId: "fakeLang",
            serverName: "Fake Server",
            candidates: [.init("/nonexistent/path/fake-server")],
            arguments: ["--stdio"],
            fileExtensions: ["fake"]
        )
        let registry = LSPServerRegistry(configs: [config])
        XCTAssertNil(registry.resolve(forExtension: "fake"))
    }

    func testResolveWithExistingExecutable() {
        // /usr/bin/true exists on all macOS systems
        let config = LSPLanguageConfig(
            languageId: "testLang",
            serverName: "Test Server",
            candidates: [.init("/usr/bin/true")],
            arguments: ["--flag"],
            fileExtensions: ["test"]
        )
        let registry = LSPServerRegistry(configs: [config])
        let resolved = registry.resolve(forExtension: "test")
        XCTAssertNotNil(resolved)
        XCTAssertEqual(resolved?.languageId, "testLang")
        XCTAssertEqual(resolved?.executablePath, "/usr/bin/true")
        XCTAssertEqual(resolved?.arguments, ["--flag"])
    }

    func testResolvePicksFirstAvailableCandidate() {
        let config = LSPLanguageConfig(
            languageId: "testLang",
            serverName: "Test Server",
            candidates: [
                .init("/nonexistent/first"),
                .init("/usr/bin/true"),
                .init("/usr/bin/false")
            ],
            arguments: [],
            fileExtensions: ["test"]
        )
        let registry = LSPServerRegistry(configs: [config])
        let resolved = registry.resolve(forExtension: "test")
        XCTAssertEqual(resolved?.executablePath, "/usr/bin/true")
    }

    func testResolveMergesExtraArgs() {
        let config = LSPLanguageConfig(
            languageId: "testLang",
            serverName: "Test Server",
            candidates: [.init("/usr/bin/true", extraArgs: ["--extra"])],
            arguments: ["--base"],
            fileExtensions: ["test"]
        )
        let registry = LSPServerRegistry(configs: [config])
        let resolved = registry.resolve(forExtension: "test")
        XCTAssertEqual(resolved?.arguments, ["--extra", "--base"])
    }

    func testTrustedProjectPrefersItsPinnedServer() throws {
        let root = URL(fileURLWithPath: WorkspaceTrustStore.normalizedProjectRoot(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("burin-lsp-project-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("node_modules/.bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let server = bin.appendingPathComponent("typescript-language-server")
        try FileManager.default.createSymbolicLink(at: server, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))

        let trusted = LSPServerRegistry.forProject(
            root.path, workspaceTrust: .trusted, installedExtensions: []
        )
        XCTAssertEqual(trusted.resolve(forExtension: "ts")?.executablePath, server.path)

        let untrusted = LSPServerRegistry.forProject(
            root.path, workspaceTrust: .untrusted, installedExtensions: []
        )
        XCTAssertEqual(untrusted.supportedExtensions, [], "No server may start in an untrusted folder.")
        XCTAssertNil(untrusted.resolve(forExtension: "ts"))
    }

    func testLocalPythonInterpreterIsNotMistakenForPylsp() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-lsp-python-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent(".venv/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let interpreter = bin.appendingPathComponent("python3")
        try FileManager.default.createSymbolicLink(
            at: interpreter, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true")
        )

        let registry = LSPServerRegistry.forProject(
            root.path, workspaceTrust: .trusted, installedExtensions: []
        )
        XCTAssertNotEqual(registry.resolve(forExtension: "py")?.executablePath, interpreter.path)
    }

    func testTrustedProjectCanAddProprietaryLanguageWithoutChangingCode() throws {
        let root = URL(fileURLWithPath: WorkspaceTrustStore.normalizedProjectRoot(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("burin-lsp-custom-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let configDir = root.appendingPathComponent(".burin", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let server = root.appendingPathComponent("vendor-lsp")
        try FileManager.default.createSymbolicLink(at: server, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let config = """
        [{"languageId":"vendor","serverName":"Vendor LSP","candidates":[{"path":"$PROJECT_ROOT/vendor-lsp"}],"arguments":["--stdio"],"fileExtensions":[".vendor"]}]
        """
        try config.write(to: configDir.appendingPathComponent("lsp-servers.json"), atomically: true, encoding: .utf8)

        let trusted = LSPServerRegistry.forProject(
            root.path, workspaceTrust: .trusted, installedExtensions: []
        )
        XCTAssertEqual(trusted.resolve(forExtension: "vendor")?.executablePath, server.path)
        XCTAssertEqual(trusted.resolve(forExtension: ".vendor")?.arguments, ["--stdio"])

        let untrusted = LSPServerRegistry.forProject(
            root.path, workspaceTrust: .untrusted, installedExtensions: []
        )
        XCTAssertNil(untrusted.resolve(forExtension: "vendor"))
    }

    func testEnrichedToolchainOnlyActivatesValidatedInstalledServer() throws {
        let root = URL(fileURLWithPath: WorkspaceTrustStore.normalizedProjectRoot(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("burin-lsp-metadata-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("packages/vendor/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let server = bin.appendingPathComponent("vendor-lsp")
        try FileManager.default.createSymbolicLink(at: server, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let clangd = bin.appendingPathComponent("clangd")
        try FileManager.default.createSymbolicLink(at: clangd, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))

        var metadata = DirectoryMetadata()
        metadata.set(MetadataNamespace.toolchain, "languageServers", .list([
            .dict([
                "languageId": .string("vendor"),
                "command": .string("vendor-lsp"),
                "arguments": .list([.string("--stdio")]),
                "fileExtensions": .list([.string("vendor")])
            ]),
            .dict([
                "languageId": .string("unsafe"),
                "command": .string("sh -c whoami"),
                "fileExtensions": .list([.string("unsafe")])
            ]),
            .dict([
                "languageId": .string("invalidArgs"),
                "command": .string("vendor-lsp"),
                "arguments": .list([.string("--stdio\n--unexpected")]),
                "fileExtensions": .list([.string("invalid")])
            ]),
            .dict([
                "languageId": .string("cpp"),
                "command": .string("clangd"),
                "fileExtensions": .list([.string("cpp")])
            ])
        ]))
        var store = DirectoryMetadataStore()
        store.entries["packages/vendor"] = metadata
        try store.save(to: alias.path)

        let trusted = LSPServerRegistry.forProject(
            root.path, workspaceTrust: .trusted, installedExtensions: []
        )
        XCTAssertEqual(trusted.resolve(forExtension: "vendor")?.executablePath, server.path)
        XCTAssertEqual(trusted.resolve(forExtension: "vendor")?.arguments, ["--stdio"])
        XCTAssertNil(trusted.configuration(forExtension: "unsafe"))
        XCTAssertNil(trusted.configuration(forExtension: "invalid"))
        XCTAssertEqual(trusted.resolve(forExtension: "cpp")?.arguments, ["--background-index"])

        metadata.set(MetadataNamespace.toolchain, "languageServers", .list(["--stdio", "--tcp"].map { argument in
            .dict(["languageId": .string("vendor"), "command": .string("vendor-lsp"),
                   "arguments": .list([.string(argument)]), "fileExtensions": .list([.string("vendor")])])
        }))
        store.entries["packages/vendor"] = metadata
        try store.save(to: alias.path)
        XCTAssertNil(LSPServerRegistry.forProject(root.path, workspaceTrust: .trusted,
                                                  installedExtensions: []).resolve(forExtension: "vendor"))

        metadata.setNamespace(MetadataNamespace.toolchain, ["languageServers": .list([])])
        store.entries["packages/vendor"] = metadata
        try store.save(to: alias.path)
        let rescanned = LSPServerRegistry.forProject(
            root.path, workspaceTrust: .trusted, installedExtensions: []
        )
        XCTAssertNil(rescanned.resolve(forExtension: "vendor"))

        let untrusted = LSPServerRegistry.forProject(
            root.path, workspaceTrust: .untrusted, installedExtensions: []
        )
        XCTAssertNil(untrusted.resolve(forExtension: "vendor"))
    }

    func testSiblingPackagesResolveTheirOwnDiscoveredServer() throws {
        let root = URL(fileURLWithPath: WorkspaceTrustStore.normalizedProjectRoot(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("burin-lsp-scopes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var store = DirectoryMetadataStore()
        for name in ["first", "second"] {
            let bin = root.appendingPathComponent("packages/\(name)/bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try Data().write(to: bin.deletingLastPathComponent().appendingPathComponent("source.vendor"))
            let sibling = root.appendingPathComponent("packages/\(name)-sibling")
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            try Data().write(to: sibling.appendingPathComponent("source.vendor"))
            try FileManager.default.createSymbolicLink(
                at: bin.appendingPathComponent("\(name)-lsp"),
                withDestinationURL: URL(fileURLWithPath: "/usr/bin/true")
            )
            var metadata = DirectoryMetadata()
            metadata.set(MetadataNamespace.toolchain, "languageServers", .list([.dict([
                "languageId": .string("vendor"), "command": .string("\(name)-lsp"),
                "fileExtensions": .list([.string("vendor")])
            ])]))
            store.entries["packages/\(name)"] = metadata
        }
        try store.save(to: root.path)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let registry = LSPServerRegistry.forProject(alias.path, workspaceTrust: .trusted, installedExtensions: [])
        for name in ["first", "second"] {
            let package = root.appendingPathComponent("packages/\(name)").path
            let source = alias.appendingPathComponent("packages/\(name)/source.vendor").path
            let candidates = registry.resolveCandidates(forExtension: "vendor", sourcePath: source)
            XCTAssertEqual(candidates.count, 1)
            XCTAssertEqual(candidates.first?.executablePath, package + "/bin/\(name)-lsp")
            XCTAssertEqual(candidates.first?.workspaceRoot, package)
            XCTAssertEqual(candidates.first?.contains(path: source), true)
            let unsaved = alias.appendingPathComponent("packages/\(name)/new/unsaved.vendor").path
            XCTAssertEqual(registry.resolveCandidates(forExtension: "vendor", sourcePath: unsaved), candidates)
            XCTAssertEqual(candidates.first?.contains(path: unsaved), true)
            XCTAssertEqual(candidates.first?.contains(path: alias.appendingPathComponent("packages/\(name)-sibling/source.vendor").path), false)
        }
        XCTAssertTrue(registry.resolveCandidates(forExtension: "vendor", sourcePath: root.path + "/other.vendor").isEmpty)

        var configured = LSPLanguageConfig(languageId: "vendor", serverName: "direct",
            candidates: [.init("/usr/bin/true")], arguments: [], fileExtensions: ["vendor"])
        configured.scopeRoot = alias.appendingPathComponent("packages/first").path
        let direct = LSPServerRegistry(configs: [configured])
        XCTAssertEqual(direct.resolveCandidates(forExtension: "vendor",
            sourcePath: root.path + "/packages/first/source.vendor").count, 1)
        XCTAssertTrue(direct.resolveCandidates(forExtension: "vendor",
            sourcePath: root.path + "/packages/first-sibling/source.vendor").isEmpty)
    }

    // MARK: - Extension lookup

    func testExtensionForLanguageId() {
        let registry = LSPServerRegistry()
        XCTAssertEqual(registry.extensionForLanguageId("swift"), "swift")
        XCTAssertEqual(registry.extensionForLanguageId("typescript"), "ts")
        XCTAssertNil(registry.extensionForLanguageId("nonexistent"))
    }

    func testMultipleExtensionsMapToSameConfig() {
        let registry = LSPServerRegistry()
        // Both ts and tsx should resolve to typescript
        XCTAssertEqual(registry.configuration(forExtension: "ts")?.languageId, "typescript")
        XCTAssertEqual(registry.configuration(forExtension: "tsx")?.languageId, "typescript")
        let tsResolved = registry.resolve(forExtension: "ts")
        let tsxResolved = registry.resolve(forExtension: "tsx")
        XCTAssertEqual(tsResolved?.languageId, tsxResolved?.languageId)
    }

    // MARK: - Available languages

    func testAvailableLanguagesDeduplicates() {
        // JS and TS share the same server — should only appear once each
        let registry = LSPServerRegistry()
        let available = registry.availableLanguages()
        let counts = Dictionary(grouping: available, by: { $0 }).mapValues(\.count)
        for (_, count) in counts {
            XCTAssertEqual(count, 1, "Each language should appear at most once")
        }
    }
}
