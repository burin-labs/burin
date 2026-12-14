import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BurinCore

final class ProviderHealthcheckTests: XCTestCase {

    func testVercelAIGatewayHealthcheckRequestComesFromCatalog() throws {
        let built = try unwrapSuccess(
            ProviderHealthcheck.makeHealthcheckRequest(
                providerName: "vercel_ai_gateway",
                apiKey: "vercel-test",
                registry: ProviderRegistry.bundledCatalogRegistry(),
                environment: [:]
            )
        )

        XCTAssertEqual(built.provider.displayName, "Vercel AI Gateway")
        XCTAssertEqual(built.request.httpMethod, "GET")
        XCTAssertEqual(built.request.url?.absoluteString, "https://ai-gateway.vercel.sh/v1/models")
        XCTAssertEqual(built.request.value(forHTTPHeaderField: "Authorization"), "Bearer vercel-test")
    }

    func testAnthropicHealthcheckRequestComesFromCatalog() throws {
        let built = try unwrapSuccess(
            ProviderHealthcheck.makeHealthcheckRequest(
                providerName: "anthropic",
                apiKey: "sk-ant-test",
                registry: ProviderRegistry.bundledCatalogRegistry(),
                environment: [:]
            )
        )

        XCTAssertEqual(built.provider.displayName, "Anthropic")
        XCTAssertEqual(built.request.httpMethod, "POST")
        XCTAssertEqual(
            built.request.url?.absoluteString,
            "https://api.anthropic.com/v1/messages/count_tokens"
        )
        XCTAssertEqual(built.request.value(forHTTPHeaderField: "x-api-key"), "sk-ant-test")
        XCTAssertEqual(built.request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertEqual(built.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(
            String(data: built.request.httpBody ?? Data(), encoding: .utf8),
            #"{"model":"claude-sonnet-4-6","messages":[{"role":"user","content":"x"}]}"#
        )
    }

    func testCatalogHealthcheckUsesProviderBaseURLOverride() throws {
        let registry = ProviderRegistry(tomlContent: """
        [providers.together]
        display_name = "Together AI"
        base_url = "https://api.together.xyz/v1"
        base_url_env = "TOGETHER_AI_BASE_URL"
        auth_style = "bearer"
        auth_env = "TOGETHER_AI_API_KEY"

        [providers.together.healthcheck]
        method = "GET"
        path = "/models"
        """)

        let built = try unwrapSuccess(
            ProviderHealthcheck.makeHealthcheckRequest(
                providerName: "together",
                apiKey: "tog-test",
                registry: registry,
                environment: ["TOGETHER_AI_BASE_URL": "https://proxy.example/v1"]
            )
        )

        XCTAssertEqual(built.request.httpMethod, "GET")
        XCTAssertEqual(built.request.url?.absoluteString, "https://proxy.example/v1/models")
        XCTAssertEqual(built.request.value(forHTTPHeaderField: "Authorization"), "Bearer tog-test")
    }

    func testCatalogHealthcheckUsesProviderRegionOverride() throws {
        let registry = ProviderRegistry(tomlContent: """
        [providers.fixture]
        display_name = "Fixture"
        base_url = "https://global.example.test/v1"
        base_url_env = "FIXTURE_BASE_URL"
        region_env = "FIXTURE_REGION"
        auth_style = "bearer"
        auth_env = "FIXTURE_API_KEY"

        [providers.fixture.regions.eu]
        base_url = "https://eu.example.test/v1"

        [providers.fixture.healthcheck]
        method = "GET"
        path = "/models"
        """)

        let regional = try unwrapSuccess(
            ProviderHealthcheck.makeHealthcheckRequest(
                providerName: "fixture",
                apiKey: "fixture-key",
                registry: registry,
                environment: ["FIXTURE_REGION": "eu"]
            )
        )
        XCTAssertEqual(regional.request.url?.absoluteString, "https://eu.example.test/v1/models")
        XCTAssertEqual(regional.request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")

        let explicitBaseURL = try unwrapSuccess(
            ProviderHealthcheck.makeHealthcheckRequest(
                providerName: "fixture",
                apiKey: "fixture-key",
                registry: registry,
                environment: [
                    "FIXTURE_BASE_URL": "https://proxy.example.test/v1",
                    "FIXTURE_REGION": "eu"
                ]
            )
        )
        XCTAssertEqual(explicitBaseURL.request.url?.absoluteString, "https://proxy.example.test/v1/models")
    }

    func testUnsupportedCatalogAuthStyleFailsBeforeNetwork() {
        let registry = ProviderRegistry(tomlContent: """
        [providers.bedrock]
        display_name = "Bedrock"
        base_url = "https://bedrock.example"
        auth_style = "aws_sigv4"

        [providers.bedrock.healthcheck]
        method = "GET"
        path = "/models"
        """)

        let result = ProviderHealthcheck.makeHealthcheckRequest(
            providerName: "bedrock",
            apiKey: "",
            registry: registry,
            environment: [:]
        )

        switch result {
        case .success:
            XCTFail("expected unsupported auth style to fail before building a request")
        case .failure(let healthcheck):
            XCTAssertFalse(healthcheck.valid)
            XCTAssertEqual(healthcheck.provider, "Bedrock")
            XCTAssertEqual(healthcheck.message, "Unsupported catalog auth style: aws_sigv4")
        }
    }

    private func unwrapSuccess(
        _ result: ProviderHealthcheck.HealthcheckRequestBuildResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> ProviderHealthcheck.BuiltHealthcheckRequest {
        switch result {
        case .success(let value):
            return value
        case .failure(let healthcheck):
            XCTFail("expected success, got \(healthcheck.message)", file: file, line: line)
            throw TestFailure.unexpectedFailure
        }
    }

    private enum TestFailure: Error {
        case unexpectedFailure
    }
}
