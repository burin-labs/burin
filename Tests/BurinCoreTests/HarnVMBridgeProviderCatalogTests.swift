import Foundation
import XCTest
@testable import BurinCore

final class HarnVMBridgeProviderCatalogTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let log: URL
        let bridge: HarnVMBridge
    }

    func testInitializationReadsRawCatalogWithoutSessionOrCredentials() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bridge = fixture.bridge
        let data = try await bridge.initializeProviderCatalog(pipelinePath: "/tmp/catalog-test.harn")
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(catalog["futureMetadata"] as? [String: String], ["owner": "harn"])
        let log = try requests(in: fixture.log)
        XCTAssertEqual(log.compactMap { $0["method"] as? String }, [
            "initialize", HarnProtocolConstants.harnProviderCatalogMethod
        ])
        let environment = try XCTUnwrap(log.first?["environment"] as? [String: String])
        XCTAssertNil(environment["OPENAI_API_KEY"])
        XCTAssertNil(environment["HARN_SECRET_PROVIDERS"])
        XCTAssertEqual(environment["HARN_PROVIDERS_CONFIG"], "/tmp/catalog-overlay.toml")
        XCTAssertFalse(bridge.isRunning)
        let exit = await bridge.waitForExit(timeout: 4)
        XCTAssertEqual(exit, 0)
    }

    func testInvalidCatalogClosesChildAndFreshOwnerRecovers() async throws {
        let rejected = try makeFixture(result: "[]")
        defer { try? FileManager.default.removeItem(at: rejected.root) }
        do {
            _ = try await rejected.bridge.initializeProviderCatalog(pipelinePath: "/tmp/catalog-test.harn")
            XCTFail("A positional catalog must be refused")
        } catch HarnVMError.encodingFailed {} catch { throw error }
        XCTAssertFalse(rejected.bridge.isRunning)
        let recovered = try makeFixture()
        defer { try? FileManager.default.removeItem(at: recovered.root) }
        _ = try await recovered.bridge.initializeProviderCatalog(pipelinePath: "/tmp/catalog-test.harn")
        recovered.bridge.close()
        _ = await recovered.bridge.waitForExit(timeout: 4)
    }

    func testDuplicateInitializationDoesNotCloseOriginalOwner() async throws {
        let fixture = try makeFixture(result: "None")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bridge = fixture.bridge
        let original = Task { try await bridge.initializeProviderCatalog(pipelinePath: "/tmp/catalog-test.harn") }
        _ = try await jsonRPCRequest(in: fixture.log, method: HarnProtocolConstants.harnProviderCatalogMethod)
        let cancelledDuplicate = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await bridge.initializeProviderCatalog(pipelinePath: "/tmp/catalog-test.harn")
        }
        do {
            _ = try await cancelledDuplicate.value
            XCTFail("A cancelled second caller must not return a catalog")
        } catch HarnVMError.cancelled {} catch { throw error }
        XCTAssertTrue(bridge.isRunning, "A cancelled second caller must not close the first caller's child")
        do {
            _ = try await bridge.initializeProviderCatalog(pipelinePath: "/tmp/catalog-test.harn")
            XCTFail("A bridge must launch only once")
        } catch HarnVMError.processAlreadyStarted {} catch { throw error }
        XCTAssertTrue(bridge.isRunning)
        XCTAssertEqual(try requests(in: fixture.log).count, 2)
        original.cancel()
        do {
            _ = try await original.value
            XCTFail("The original owner should cancel normally")
        } catch HarnVMError.cancelled {} catch { throw error }
    }

    func testCancellationDuringCatalogRequestClosesChild() async throws {
        let fixture = try makeFixture(result: "None")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bridge = fixture.bridge
        let task = Task { try await bridge.initializeProviderCatalog(pipelinePath: "/tmp/catalog-test.harn") }
        _ = try await jsonRPCRequest(in: fixture.log, method: HarnProtocolConstants.harnProviderCatalogMethod)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled initialization must not return a catalog")
        } catch HarnVMError.cancelled {} catch { throw error }
        XCTAssertFalse(bridge.isRunning)
        XCTAssertEqual(try requests(in: fixture.log).count, 2)
    }

    private func makeFixture(
        result: String = #"{"providers": [], "futureMetadata": {"owner": "harn"}}"#
    ) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("harn-catalog-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("requests.jsonl")
        let script = root.appendingPathComponent("host.py")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let logLiteral = try XCTUnwrap(String(bytes: encoder.encode(log.path), encoding: .utf8))
        try """
        import json, os, sys
        catalog = \(result)
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            request["environment"] = {
                key: os.environ[key] for key in
                ["OPENAI_API_KEY", "HARN_SECRET_PROVIDERS", "HARN_PROVIDERS_CONFIG"]
                if key in os.environ
            }
            with open(\(logLiteral), "a") as log:
                log.write(json.dumps(request) + "\\n")
            if request["method"] == "initialize":
                result = {"agentCapabilities": {}}
            else:
                if catalog is None:
                    continue
                result = catalog
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let bridge = makeHarnTestBridge(binaryPath: "/usr/bin/python3", config: HarnVMConfig(
            timeoutSeconds: 10,
            launchArgumentsPrefix: [script.path],
            extraEnvironment: [
                "OPENAI_API_KEY": "synthetic-catalog-must-not-inherit",
                "HARN_SECRET_PROVIDERS": "synthetic",
                "HARN_PROVIDERS_CONFIG": "/tmp/catalog-overlay.toml"
            ]
        ))
        addTeardownBlock { bridge.close() }
        return Fixture(root: root, log: log, bridge: bridge)
    }

    private func requests(in log: URL) throws -> [[String: Any]] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map { line in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }
}
