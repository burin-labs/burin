import XCTest

@testable import BurinCore

final class ExtensionStoreTests: XCTestCase {
    func testProjectRecommendationsLoadFromDisk() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let burin = (tmp as NSString).appendingPathComponent(".burin")
        try FileManager.default.createDirectory(atPath: burin, withIntermediateDirectories: true)
        try """
            { "recommendations": ["harn-latex", "harn-markdown"],
              "unwantedRecommendations": ["harn-legacy"] }
            """.write(
            toFile: (burin as NSString).appendingPathComponent("extensions.json"),
            atomically: true, encoding: .utf8)

        let recs = ProjectExtensionRecommendations.load(projectRoot: tmp)
        XCTAssertEqual(recs.recommendations, ["harn-latex", "harn-markdown"])
        XCTAssertEqual(recs.unwantedRecommendations, ["harn-legacy"])
    }

    func testProjectRecommendationsAbsentReturnsEmpty() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let recs = ProjectExtensionRecommendations.load(projectRoot: tmp)
        XCTAssertTrue(recs.recommendations.isEmpty)
        XCTAssertTrue(recs.unwantedRecommendations.isEmpty)
    }

    func testExtensionsJsonIsTrackedSharedContext() {
        let rule = BurinArtifactCatalog.sharedContextArtifacts.first {
            $0.relativePath == "extensions.json"
        }
        XCTAssertNotNil(rule, "extensions.json must be a checked-in sharedContext artifact")
        XCTAssertEqual(rule?.trackingClass, .sharedContext)
    }

    func testExtensionsStateRoundTrips() throws {
        let state = ExtensionsState(
            disabled: ["a"], recommendations: ["b"], unwantedRecommendations: ["c"])
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(ExtensionsState.self, from: data)
        XCTAssertEqual(decoded, state)
    }

    func testInstallManifestRoundTripsThroughLoadInstalled() throws {
        let tmp = try makeTempProject()
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let store = ExtensionStore(
            extensionsRoot: (tmp as NSString).appendingPathComponent("exts"),
            stateFile: (tmp as NSString).appendingPathComponent("extensions.json"))
        let metadata: [String: JSONValue] = [
            "extension": .object([
                "name": .string("harn-latex"), "version": .string("0.1.0"),
                "publisher": .string("Burin Labs")
            ]),
            "contributes": .array([
                .object([
                    "kind": .string("editor.language"), "id": .string("latex"),
                    "languageId": .string("latex")
                ])
            ])
        ]
        let dir = try store.installManifest(extensionId: "harn-latex", metadata: metadata)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: (dir as NSString).appendingPathComponent("manifest.json")))

        let installed = store.loadInstalled(firstPartyCheck: { $0.hasPrefix("harn-") })
        XCTAssertEqual(installed.count, 1)
        let ext = installed[0]
        XCTAssertEqual(ext.id, "harn-latex")
        XCTAssertTrue(ext.isFirstParty)
        XCTAssertTrue(ext.isEnabled)
        XCTAssertEqual(ext.contributions.count, 1)
        XCTAssertEqual(ext.contributions[0].kind, ContributionKind.language)
        XCTAssertEqual(ext.contributions[0].config["languageId"]?.stringValue, "latex")
        XCTAssertEqual(ext.identity?.publisher, "Burin Labs")
    }

    func testLSPConfigsFromLanguageContributions() {
        let ext = InstalledExtension(
            id: "harn-latex", identity: nil,
            contributions: [
                Contribution(
                    kind: ContributionKind.language, id: "latex",
                    config: [
                        "lsp": .string("texlab"),
                        "languageId": .string("latex"),
                        "extensions": .array([.string(".tex"), .string("sty")])
                    ])
            ],
            basePath: "/x", isFirstParty: true, isEnabled: true)
        let configs = LSPExtensionConfigs.fromInstalled(
            [ext], pathEnv: "/opt/homebrew/bin", home: "/Users/x")
        XCTAssertEqual(configs.count, 1)
        XCTAssertEqual(configs[0].languageId, "latex")
        XCTAssertEqual(configs[0].serverName, "texlab")
        // Leading dot normalized for the bare "sty".
        XCTAssertEqual(configs[0].fileExtensions, [".tex", ".sty"])
        XCTAssertTrue(configs[0].candidates.contains { $0.path == "/opt/homebrew/bin/texlab" })
    }

    func testDisabledOrServerlessLanguageContributesNoLSP() {
        let disabled = InstalledExtension(
            id: "x", identity: nil,
            contributions: [
                Contribution(
                    kind: ContributionKind.language, id: "l",
                    config: ["lsp": .string("svr"), "extensions": .array([.string(".x")])])
            ],
            basePath: "/x", isFirstParty: false, isEnabled: false)
        XCTAssertTrue(LSPExtensionConfigs.fromInstalled([disabled]).isEmpty)

        let serverless = InstalledExtension(
            id: "y", identity: nil,
            contributions: [
                Contribution(
                    kind: ContributionKind.language, id: "l",
                    config: ["extensions": .array([.string(".y")])])
            ],
            basePath: "/y", isFirstParty: false, isEnabled: true)
        XCTAssertTrue(LSPExtensionConfigs.fromInstalled([serverless]).isEmpty)
    }

    func testExtensionLanguageServerPathCanUseBundledOrAbsoluteToolchain() {
        func extensionWithServer(_ command: String) -> InstalledExtension {
            InstalledExtension(
                id: "vendor-language", identity: nil,
                contributions: [
                    Contribution(
                        kind: ContributionKind.language, id: "vendor",
                        config: [
                            "lsp": .string(command),
                            "extensions": .array([.string(".vendor")])
                        ])
                ],
                basePath: "/opt/burin/extensions/vendor-language",
                isFirstParty: false, isEnabled: true)
        }

        let bundled = LSPExtensionConfigs.fromInstalled([extensionWithServer("./bin/vendor-lsp")])
        XCTAssertEqual(bundled[0].candidates.map(\.path), ["/opt/burin/extensions/vendor-language/bin/vendor-lsp"])

        let windowsRelative = LSPExtensionConfigs.fromInstalled([extensionWithServer("bin\\vendor-lsp")])
        XCTAssertEqual(windowsRelative[0].candidates.map(\.path), bundled[0].candidates.map(\.path))

        let absolute = LSPExtensionConfigs.fromInstalled([extensionWithServer("/opt/vendor/bin/vendor-lsp")])
        XCTAssertEqual(absolute[0].candidates.map(\.path), ["/opt/vendor/bin/vendor-lsp"])

        let escaping = LSPExtensionConfigs.fromInstalled([extensionWithServer("../other/bin/vendor-lsp")])
        XCTAssertTrue(escaping[0].candidates.isEmpty)
    }

    func testInstalledVendorLanguageServerResolvesFromItsBundle() throws {
        let root = try makeTempProject()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let bin = (root as NSString).appendingPathComponent("bin")
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let executable = (bin as NSString).appendingPathComponent("vendor-lsp")
        try "#!/bin/sh\nexit 0\n".write(toFile: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)

        let ext = InstalledExtension(
            id: "vendor-language", identity: nil,
            contributions: [
                Contribution(
                    kind: ContributionKind.language, id: "vendor",
                    config: [
                        "lsp": .string("./bin/vendor-lsp"),
                        "extensions": .array([.string(".vendor")])
                    ])
            ],
            basePath: root, isFirstParty: false, isEnabled: true)
        let registry = LSPServerRegistry(configs: LSPExtensionConfigs.fromInstalled([ext]))
        XCTAssertEqual(registry.resolve(forExtension: ".vendor")?.executablePath, executable)
    }

    private func makeTempProject() throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("burin-ext-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}
