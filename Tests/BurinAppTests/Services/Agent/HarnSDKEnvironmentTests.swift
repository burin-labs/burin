import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class HarnSDKEnvironmentTests: XCTestCase {
    func testNativeSDKAssemblyReadsEveryInputWithoutAPIKeyStagingOrAmbientWrites() async throws {
        let sdk = try XCTUnwrap(ProviderRegistry.shared.providers().first {
            !$0.requiresAPIKey && Set($0.credentialEnvKeys).count >= 2
        }, "reach a catalog SDK provider with independent inputs")
        let keys = sdk.credentialEnvKeys
        let processKey = try XCTUnwrap(keys.first)
        let previous = keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        for key in keys { unsetenv(key) }
        defer {
            for (key, value) in previous {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-sdk-environment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(".env")
        let fileValues = Dictionary(uniqueKeysWithValues: keys.map { ($0, "synthetic-file-\($0)") })
        let contents = keys.map { "\($0)=synthetic-file-\($0)" }.joined(separator: "\n")
            + "\nUNDECLARED_SDK_SECRET=excluded\n"
        try contents.write(to: file, atomically: true, encoding: .utf8)
        let processValue = "synthetic-process-input"
        setenv(processKey, processValue, 1)
        let secrets = SecretsManager(envCandidates: [file.path], credentialClient: SDKNoCredentialClient())
        let projector = SDKRecordingProjector()

        let live = await HarnLLMEnvironment.resolve(
            providerName: sdk.name, modelName: "sdk-assembly-probe",
            secrets: secrets, credentialProjector: projector,
            credentialResolver: { _, _, _ in nil }
        )
        for key in keys {
            XCTAssertEqual(live.environment[key], key == processKey ? processValue : fileValues[key])
            XCTAssertEqual(ProcessInfo.processInfo.environment[key], key == processKey ? processValue : nil)
        }
        XCTAssertNil(live.environment["UNDECLARED_SDK_SECRET"])
        XCTAssertTrue(projector.credentials.isEmpty, "SDK inputs must not enter the API-key broker")
        XCTAssertEqual(live.environment["HARN_LLM_PROVIDER"], sdk.name)

        let fixture = await HarnLLMEnvironment.resolve(
            providerName: sdk.name, modelName: "sdk-assembly-probe", modelSource: .fixture,
            secrets: secrets, credentialProjector: projector,
            credentialResolver: { _, _, _ in nil }
        )
        for key in keys {
            XCTAssertNil(fixture.environment[key], "fixture sessions cannot use SDK credentials")
        }
        XCTAssertEqual(fixture.route.supply, .fixture)
        XCTAssertTrue(projector.credentials.isEmpty)

        let local = try XCTUnwrap(ProviderRegistry.shared.providers().first {
            $0.classification.lowercased() == "local" && $0.credentialEnvKeys.isEmpty
        })
        let unrelated = await HarnLLMEnvironment.resolve(
            providerName: local.name, modelName: "local-assembly-probe",
            secrets: secrets, credentialProjector: projector,
            credentialResolver: { _, _, _ in nil }
        )
        for key in keys {
            XCTAssertNil(unrelated.environment[key], "one-shot local sessions do not admit unrelated SDK inputs")
        }
    }
}

private final class SDKRecordingProjector: @unchecked Sendable, HarnProviderCredentialProjecting {
    private(set) var credentials: [String: String] = [:]

    func references(for credentials: [String: String]) -> [String: String] {
        self.credentials.merge(credentials) { _, value in value }
        return credentials.mapValues { _ in "harn-secret://test/sdk-probe" }
    }
}

@MainActor
private final class SDKNoCredentialClient: BurinCredentialProviding {
    func listAccounts() async -> [String] { [] }
    func get(_ account: String) async -> String? { nil }
    func set(_ account: String, value: String) async {}
    func setAndVerify(_ account: String, value: String) async -> Bool { false }
    func delete(_ account: String) async {}
}
