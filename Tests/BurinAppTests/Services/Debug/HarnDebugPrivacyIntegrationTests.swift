import Foundation
import AcceptanceSupport
import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class HarnDebugPrivacyIntegrationTests: XCTestCase {
    private func readEndpoint(from output: Pipe) throws -> String {
        var data = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }
            data.append(byte)
        }
        let endpoint = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(endpoint.hasPrefix("http://127.0.0.1:"))
        return endpoint
    }

    /// The debugger refuses a folder nobody trusted.
    private func trustedFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("debug-provider-privacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
        addTeardownBlock { @MainActor in
            WorkspaceTrustStore.shared.forget(projectRoot: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    func testSavedBoundaryGovernsTheRealDebuggerProviderRequest() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        _ = try SubprocessIntegrationTestSupport.requireResolved(HarnDebugAdapterLocator.locate(), named: "harn-dap")
        let root = try trustedFolder()
        let receipt = root.appendingPathComponent("requests.json")
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/privacy-model-server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", fixture.path, receipt.path, String(ProcessInfo.processInfo.processIdentifier)]
        let output = Pipe()
        server.standardOutput = output
        try server.run()
        defer {
            server.terminate()
            server.waitUntilExit()
        }
        let endpoint = try readEndpoint(from: output)
        let providers = root.appendingPathComponent("providers.toml")
        try "[providers.groq]\nbase_url = \"\(endpoint)/v1\"\nauth_style = \"none\"\n"
            .write(to: providers, atomically: true, encoding: .utf8)
        let previousProviders = ProcessInfo.processInfo.environment["HARN_HOST_PROVIDERS_CONFIG"]
        setenv("HARN_HOST_PROVIDERS_CONFIG", providers.path, 1)
        defer {
            if let previousProviders {
                setenv("HARN_HOST_PROVIDERS_CONFIG", previousProviders, 1)
            } else {
                unsetenv("HARN_HOST_PROVIDERS_CONFIG")
            }
        }

        let settings = root.appendingPathComponent("config.json")
        let pipeline = root.appendingPathComponent("privacy.harn")
        let manager = DebugManager.shared
        // The permitted case makes the same provider counter non-null before
        // the refused case must measure zero additional requests.
        for reach in [InferenceReach.anyHosted, .localOnly] {
            let profile = PrivacyProfile(inferenceReach: reach, allowTrainingDiscounts: true)
            try JSONEncoder().encode(["privacy": profile]).write(to: settings)
            let boundary = try SubprocessIntegrationTestSupport.harnStringLiteral(profile.hostBoundaryJSON)
            try """
            fn main(harness: Harness) {
              assert(harness.env.get("HARN_INFERENCE_BOUNDARY_JSON") == \(boundary), "DEBUG_PRIVACY_BOUNDARY_MISSING")
              harness.stdio.println("DEBUG_PRIVACY_BOUNDARY_REACHED")
              let result = harness.llm.call("privacy transport probe", nil, {
                provider: "groq", model: "llama-3.3-70b-versatile", max_tokens: 16, retries: 0, stream: false,
              })
              assert(result.text == "privacy transport fired", "MODEL_RESPONSE_MISSING")
              harness.stdio.println("DEBUG_PRIVACY_TRANSPORT_FIRED")
            }
            """.write(to: pipeline, atomically: true, encoding: .utf8)
            let before = try JSONDecoder().decode([String].self, from: Data(contentsOf: receipt)).count
            let priorOutputIDs = Set(manager.outputLog.map(\.id))
            let result = await manager.startHarn(
                filePath: pipeline.path, projectRoot: root.path, privacyProfilePath: settings.path
            )
            guard case .started = result else {
                return XCTFail("The canonical debugger launch was not reached: \(result)")
            }
            let terminal = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                !manager.isDebugging
            }, object: nil)
            await fulfillment(of: [terminal], timeout: 20)
            let text = manager.outputLog.filter { !priorOutputIDs.contains($0.id) }
                .map(\.text).joined(separator: "\n")
            let requests = try JSONDecoder().decode([String].self, from: Data(contentsOf: receipt))
            if reach == .anyHosted {
                XCTAssertEqual(Array(requests.dropFirst(before)), ["/v1/chat/completions"])
                XCTAssertTrue(text.contains("DEBUG_PRIVACY_BOUNDARY_REACHED"), text)
                XCTAssertTrue(text.contains("DEBUG_PRIVACY_TRANSPORT_FIRED"), text)
                XCTAssertFalse(text.contains("Error:"), text)
            } else {
                XCTAssertEqual(requests.count, before, "the debugger must refuse before provider transport")
                XCTAssertFalse(text.contains("DEBUG_PRIVACY_TRANSPORT_FIRED"), text)
                XCTAssertTrue(text.contains("inference_boundary.local_only"), text)
                XCTAssertFalse(text.contains("DEBUG_PRIVACY_BOUNDARY_MISSING"), text)
            }
            await manager.stopSession()
        }
    }
}
