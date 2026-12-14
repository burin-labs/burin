import Foundation
import XCTest
@testable import BurinCore

final class HarnInferenceAdmissionClientTests: XCTestCase {
    func testPreviewUsesTypedRequestAndKeepsDeniedDistinctFromUnknown() async throws {
        for status in ["admitted", "denied", "unknown"] {
            let client = HarnInferenceAdmissionClient(binaryResolver: { "/harn" }, runner: { binary, arguments, directory, environment, timeout in
                XCTAssertEqual(binary, "/harn")
                XCTAssertEqual(Array(arguments.prefix(3)), ["provider", "admission", "--request"])
                let request = try JSONDecoder().decode(
                    HarnInferenceAdmissionRequest.self, from: Data(arguments[3].utf8)
                )
                XCTAssertEqual(request.provider, "openai")
                XCTAssertEqual(request.model, "selected-model")
                XCTAssertEqual(request.boundary?.reach, .localOnly)
                XCTAssertEqual(request.boundary?.allowTrainingDiscounts, false)
                XCTAssertEqual(timeout, 5)
                XCTAssertEqual(directory, "/tmp")
                XCTAssertEqual(environment, ["HOME": "/tmp"])
                return SubprocessDrainResult(
                    exitCode: 0,
                    stdout: """
                    {"schema":"harn.llm.inference-admission/v1","provider":"openai","model":"selected-model","status":"\(status)","training_control_planned":false,"data_posture":"default","effective_boundary":{"reach":"local_only","allow_training_discounts":false}}
                    """, stderr: ""
                )
            })
            let snapshot = try await client.preview(
                provider: "openai", model: "selected-model", privacy: PrivacyProfile(),
                environment: ["HOME": "/tmp"], directory: "/tmp"
            )
            XCTAssertEqual(snapshot.status.rawValue, status)
        }
    }

    func testFailedMalformedAndMismatchedResponsesCannotAdmit() async {
        let responses: [SubprocessDrainResult] = [
            .init(exitCode: 1, stdout: "", stderr: "private diagnostic"),
            .init(exitCode: 0, stdout: "{}", stderr: ""),
            .init(exitCode: 0, stdout: """
            {"schema":"harn.llm.inference-admission/v1","provider":"openai","model":"selected-model","status":"admitted","training_control_planned":false,"data_posture":"default"}
            """, stderr: ""),
            .init(exitCode: 0, stdout: """
            {"schema":"harn.llm.inference-admission/v1","provider":"other","model":"selected-model","status":"admitted","training_control_planned":false,"data_posture":"default"}
            """, stderr: ""),
            .init(exitCode: 0, stdout: """
            {"schema":"other-schema","provider":"openai","model":"selected-model","status":"admitted","training_control_planned":false,"data_posture":"default"}
            """, stderr: "")
        ]
        for response in responses {
            let client = HarnInferenceAdmissionClient(
                binaryResolver: { "/harn" }, runner: { _, _, _, _, _ in response }
            )
            do {
                _ = try await client.preview(
                    provider: "openai", model: "selected-model", privacy: PrivacyProfile(),
                    environment: [:], directory: "/tmp"
                )
                XCTFail("An unmeasured or mismatched response must not admit inference")
            } catch { }
        }
    }

    func testExplicitOverlayPathsAreResolvedBeforeEitherChildChangesDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let overlay = directory.appendingPathComponent("providers.toml")
        try "[providers.ollama]\nbase_url = 'https://remote.invalid'\n".write(to: overlay, atomically: true, encoding: .utf8)
        let resolved = HarnVMBridge.normalizedProviderConfigurationPaths(
            ["HARN_PROVIDERS_CONFIG": "providers.toml", "HARN_HOST_PROVIDERS_CONFIG": overlay.path],
            relativeTo: directory.path
        )
        XCTAssertEqual(resolved["HARN_PROVIDERS_CONFIG"], overlay.path)
        XCTAssertEqual(resolved["HARN_HOST_PROVIDERS_CONFIG"], overlay.path)
        let source = try String(contentsOfFile: resolved["HARN_PROVIDERS_CONFIG"]!, encoding: .utf8)
        XCTAssertTrue(source.contains("https://remote.invalid"))
        XCTAssertEqual(
            HarnVMBridge.normalizedProviderConfigurationPaths(resolved, relativeTo: "/unrelated-staged-pipeline"),
            resolved
        )
    }

    func testRoutingProjectionPreservesEndpointsWithoutCredentialsOrTelemetry() {
        let provider = ProviderRegistry.shared.providers().first { $0.baseURLEnvKey != nil }!
        let endpointKey = provider.baseURLEnvKey!
        let authKey = HarnVMBridge.providerAuthEnvironmentKeys.first!
        let environment = HarnVMBridge.inferenceAdmissionEnvironment(
            extra: [endpointKey: "https://private-route.invalid", authKey: "credential-sentinel"],
            privacy: PrivacyProfile(),
            baseEnvironment: ["HOME": "/tmp", "OTEL_EXPORTER_OTLP_HEADERS": "telemetry-sentinel"]
        )
        XCTAssertEqual(environment[endpointKey], "https://private-route.invalid")
        XCTAssertEqual(environment["HOME"], "/tmp")
        XCTAssertNil(environment[authKey])
        XCTAssertNil(environment["OTEL_EXPORTER_OTLP_HEADERS"])
        XCTAssertEqual(environment[PrivacyProfile.hostBoundaryEnvironmentKey], PrivacyProfile().hostBoundaryJSON)
    }
}
