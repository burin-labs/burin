import Foundation
import AcceptanceSupport
import XCTest
@testable import BurinCore

extension HarnVMBridgeIntegrationTests {
    func testEffectiveCatalogUsesRuntimeOverlayPrecedenceWithoutExecutingPipeline() async throws {
        let config = HarnVMConfig(timeoutSeconds: 30)
        let launcher = try XCTUnwrap(HarnVMBridge.findRuntimeLauncher(config: config))
        let pipeline = try XCTUnwrap(HarnVMBridge.resolvePipeline(
            named: "mode/auto", projectRoot: packageRootURL().path
        ))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("effective-catalog-\(UUID().uuidString)", isDirectory: true)
        let configRoot = root.appendingPathComponent("config", isDirectory: true)
        let harnConfig = configRoot.appendingPathComponent("harn", isDirectory: true)
        try FileManager.default.createDirectory(at: harnConfig, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let explicit = root.appendingPathComponent("explicit.toml")
        try """
        [aliases.catalog-explicit-control]
        id = "catalog/explicit"
        provider = "openai"
        """.write(to: explicit, atomically: true, encoding: .utf8)
        try """
        [aliases.catalog-home-control]
        id = "catalog/home"
        provider = "ollama"
        """.write(to: harnConfig.appendingPathComponent("providers.toml"), atomically: true, encoding: .utf8)

        func load(explicitPath: String) async throws -> HarnProviderCatalog {
            let bridge = HarnAgentTurn(launcher: launcher, config: HarnVMConfig(
                timeoutSeconds: 30,
                extraEnvironment: [
                    "HOME": root.path,
                    "XDG_CONFIG_HOME": configRoot.path,
                    "HARN_PROVIDERS_CONFIG": explicitPath
                ],
                privacyProfilePath: root.appendingPathComponent("privacy.json").path
            )).bridge
            defer { bridge.close() }
            let data = try await bridge.initializeProviderCatalog(pipelinePath: pipeline, agentMode: "agent")
            XCTAssertFalse(bridge.isRunning, "Successful initialization must close its child")
            XCTAssertNil(bridge.sessionId, "Catalog loading must not create a model session")
            return try JSONDecoder().decode(HarnProviderCatalog.self, from: data)
        }

        let selected = try await load(explicitPath: explicit.path)
        XCTAssertFalse(selected.providers.isEmpty, "A real runtime artifact must contain providers")
        XCTAssertTrue(selected.aliases.contains { $0.name == "catalog-explicit-control" })
        XCTAssertFalse(selected.aliases.contains { $0.name == "catalog-home-control" })
        let fallback = try await load(explicitPath: root.appendingPathComponent("missing.toml").path)
        XCTAssertTrue(fallback.aliases.contains { $0.name == "catalog-home-control" })
        XCTAssertFalse(fallback.aliases.contains { $0.name == "catalog-explicit-control" })
    }
}
