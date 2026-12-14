import Foundation
import XCTest
@testable import BurinApp
@testable import BurinCore

final class FirstRunProviderDetectorTests: XCTestCase {
    func testDetectsLocalServersAndProviderEnvironmentKeys() async throws {
        let client = StubFirstRunHTTPClient(responses: [
            "http://127.0.0.1:11434/api/tags": (200, #"{"models":[{"name":"qwen2.5-coder:7b"}]}"#),
            "http://127.0.0.1:1234/v1/models": (200, #"{"data":[{"id":"lmstudio-community/qwen"}]}"#)
        ])
        let detector = FirstRunProviderDetector(
            environment: [
                "ANTHROPIC_API_KEY": "sk-ant-test",
                "OPENAI_API_KEY": "sk-test",
                "OPENROUTER_API_KEY": "sk-or-test",
                "GEMINI_API_KEY": "gemini-test",
                "GROQ_API_KEY": "groq-test",
                "DEEPSEEK_API_KEY": "deepseek-test",
                "VERCEL_AI_GATEWAY_API_KEY": "vercel-test"
            ],
            httpClient: client
        )

        let detections = await detector.detect()

        XCTAssertTrue(detections.contains {
            $0.source == .ollama && $0.provider == .ollama && $0.modelID == "qwen2.5-coder:7b"
        })
        XCTAssertTrue(detections.contains {
            $0.source == .lmStudio && $0.provider == .local && $0.baseURL == "http://127.0.0.1:1234"
        })
        XCTAssertTrue(detections.contains {
            $0.source == .environment && $0.provider == .anthropic && $0.requiresRemoteConsent
        })
        XCTAssertTrue(detections.contains {
            $0.source == .environment && $0.provider == .openai && $0.requiresRemoteConsent
        })
        XCTAssertTrue(detections.contains {
            $0.source == .environment && $0.provider == .openrouter && $0.requiresRemoteConsent
        })
        XCTAssertTrue(detections.contains {
            $0.source == .environment && $0.provider == .vercelAIGateway
                && $0.envKey == "VERCEL_AI_GATEWAY_API_KEY" && $0.requiresRemoteConsent
        })
        XCTAssertTrue(detections.contains {
            $0.source == .environment && $0.provider == .gemini
                && $0.envKey == "GEMINI_API_KEY" && $0.requiresRemoteConsent
        })
        XCTAssertTrue(detections.contains {
            $0.source == .environment && $0.provider == .groq && $0.requiresRemoteConsent
        })
        XCTAssertTrue(detections.contains {
            $0.source == .environment && $0.provider == .deepseek && $0.requiresRemoteConsent
        })
    }

    /// Gemini accepts either variable. Someone who set only the Google one
    /// must still be detected, or first run silently tells them they have no
    /// provider while a working key sits in their environment.
    func testDetectsGeminiThroughItsGoogleAlternativeVariable() async {
        let detector = FirstRunProviderDetector(
            environment: ["GOOGLE_API_KEY": "google-test"],
            httpClient: StubFirstRunHTTPClient(responses: [:])
        )

        let detections = await detector.detect()

        XCTAssertTrue(detections.contains {
            $0.source == .environment && $0.provider == .gemini && $0.envKey == "GOOGLE_API_KEY"
        })
    }

    func testIgnoresUnavailableLocalServers() async {
        let detector = FirstRunProviderDetector(
            environment: [:],
            httpClient: StubFirstRunHTTPClient(responses: [:])
        )

        let detections = await detector.detect()

        XCTAssertTrue(detections.isEmpty)
    }
}

private struct StubFirstRunHTTPClient: FirstRunHTTPClient {
    let responses: [String: (status: Int, body: String)]

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url,
              let response = responses[url.absoluteString] else {
            throw URLError(.cannotConnectToHost)
        }
        let http = HTTPURLResponse(
            url: url,
            statusCode: response.status,
            httpVersion: nil,
            headerFields: nil
        )!
        return (Data(response.body.utf8), http)
    }
}
