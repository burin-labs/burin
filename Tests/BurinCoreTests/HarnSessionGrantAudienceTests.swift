import XCTest
@testable import BurinCore

final class HarnSessionGrantAudienceTests: XCTestCase {
    func testCredentialShapedNamesMatchTheSharedList() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("test-fixtures/credential-environment-names.json")
        let names = try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: fixture))
        let credential = try XCTUnwrap(names["credential"])
        let ordinary = try XCTUnwrap(names["ordinary"])
        XCTAssertFalse(credential.isEmpty)
        XCTAssertFalse(ordinary.isEmpty)
        for name in credential {
            let grant = HarnSessionEnvironmentPolicy.Grant(
                name: name, sourceEnvironmentVariable: name, exposedEnvironmentVariable: name
            )
            XCTAssertEqual(grant.acpSource["secret_env"]?["var"]?.stringValue, name)
            let inProcess = HarnSessionEnvironmentPolicy.Grant(
                name: name, sourceEnvironmentVariable: name, exposedEnvironmentVariable: name, audience: .inProcess
            )
            XCTAssertEqual(inProcess.acpSource["env"]?["var"]?.stringValue, name)
        }
        for name in ordinary {
            let grant = HarnSessionEnvironmentPolicy.Grant(
                name: name, sourceEnvironmentVariable: name, exposedEnvironmentVariable: name
            )
            XCTAssertEqual(grant.acpSource["env"]?["var"]?.stringValue, name)
        }
    }

    func testSessionNewKeepsProviderCredentialGrantsInProcess() throws {
        let providers = ProviderRegistry.bundledCatalogRegistry().providers()
        let providerKeys = providers.reduce(into: Set<String>()) { keys, provider in
            keys.formUnion(provider.credentialEnvironmentKeys)
        }
        let sdkKeys = Set(providers.flatMap(\.credentialEnvKeys))
        XCTAssertFalse(providerKeys.isEmpty, "the catalog must actually declare provider credentials")
        XCTAssertFalse(sdkKeys.isEmpty, "reach independent SDK credential inputs")
        let names = providerKeys.union([
            "HARN_LLM_MODEL", "CUSTOM_SETTING"
        ])
        let policy = HarnSessionEnvironmentPolicy.granting(environmentVariables: names)
        let params = HarnVMBridge.sessionNewParams(cwd: "/workspace", environmentPolicy: policy, workspaceCheckpoint: false)
        let grants = try XCTUnwrap(params["environmentPolicy"]?["grants"]?.arrayValue)
        let audiences = Dictionary(uniqueKeysWithValues: grants.compactMap { grant -> (String, String)? in
            guard let name = grant["source"]?["env"]?["var"]?.stringValue,
                  let audience = grant["expose_to"]?.stringValue else { return nil }
            return (name, audience)
        })

        XCTAssertEqual(audiences.count, names.count, "every declared grant must state its audience")
        for key in providerKeys {
            XCTAssertEqual(audiences[key], "in_process", "provider credential \(key) reached children")
        }
        XCTAssertEqual(audiences["HARN_LLM_MODEL"], "session")
        XCTAssertEqual(audiences["CUSTOM_SETTING"], "session")
    }

    func testTrustedHarnKeepsSDKInputsWithoutAdmittingRawAPIKeys() throws {
        let providers = ProviderRegistry.bundledCatalogRegistry().providers()
        let sdkKeys = Set(providers.flatMap(\.credentialEnvKeys))
        let apiKeys = Set(providers.flatMap(\.authEnvKeys))
        XCTAssertFalse(sdkKeys.isEmpty, "reach the catalog SDK contract")
        let apiKey = try XCTUnwrap(apiKeys.subtracting(sdkKeys).min())
        let sdkEnvironment = Dictionary(uniqueKeysWithValues: sdkKeys.map {
            ($0, "synthetic-sdk-\($0)")
        })
        var launch = sdkEnvironment
        launch[apiKey] = "synthetic-raw-api-key"
        let environment = HarnVMBridge.harnProcessEnvironment(extra: [:], baseEnvironment: launch)

        for (key, value) in sdkEnvironment {
            XCTAssertEqual(environment[key], value, "SDK input \(key) was stripped from trusted Harn")
        }
        XCTAssertNil(environment[apiKey], "raw API keys must still use the existing projection")
        XCTAssertTrue(sdkKeys.isSubset(of: HarnVMBridge.providerCredentialEnvironmentKeys))
    }
}
