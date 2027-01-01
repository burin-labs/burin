import XCTest
import Combine
import BurinCore
import AcceptanceSupport
@testable import BurinApp

@MainActor
final class GhostTextAccountingTests: XCTestCase {
    func testNativeLoopbackCompletionKeepsSettledUsage() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["GHOST_COMPLETION_FIXTURE_ROOT"],
              let baseURL = environment["GHOST_FIXTURE_BASE_URL"] else {
            throw XCTSkip("Requires the local completion wire fixture")
        }
        let root = URL(fileURLWithPath: directory)
        guard let port = URLComponents(string: baseURL)?.port,
              (1...65535).contains(port),
              baseURL == "http://127.0.0.1:\(port)",
              environment["OPENAI_BASE_URL"] == baseURL,
              environment["OPENAI_API_KEY"] == "local-fixture-no-credential",
              let configuredPath = environment["HARN_PROVIDERS_CONFIG"] else {
            XCTFail("The completion fixture requires its loopback endpoint and synthetic credential")
            return
        }
        let config = root.appendingPathComponent("providers.toml").resolvingSymlinksInPath()
        guard URL(fileURLWithPath: configuredPath).resolvingSymlinksInPath() == config,
              config.deletingLastPathComponent() == root.resolvingSymlinksInPath() else {
            XCTFail("The completion fixture requires its workspace provider configuration")
            return
        }
        let expectedConfig = """
        [providers.openai]
        base_url = "\(baseURL)"
        base_url_env = "OPENAI_BASE_URL"
        completion_endpoint = "/completions"
        auth_env = "OPENAI_API_KEY"

        """
        guard try String(contentsOf: config, encoding: .utf8) == expectedConfig else {
            XCTFail("The workspace provider configuration must route only to the completion fixture")
            return
        }
        let provider = HarnGhostTextProvider(
            projectRoot: root.path,
            route: CompletionModelRoute(provider: .openai, modelID: "gpt-4o-mini")
        )
        let result = await provider.complete(prefix: "function answer() { ", suffix: " }", language: "javascript", path: "answer.js")
        let completion = try XCTUnwrap(result)
        XCTAssertEqual(completion.suggestion, "return 42;")
        XCTAssertEqual(completion.usage.inputTokens, 1000)
        XCTAssertEqual(completion.usage.outputTokens, 4)
        XCTAssertEqual(completion.usage.cacheReadTokens, 100)
        XCTAssertEqual(completion.usage.completeCostUSD, 0.0001449)
        XCTAssertEqual(completion.usage.providerCallCount, 1)
        let recorder = InlineCompletionReplayRecorder(sessionID: "native-loopback", eventStore: InlineCompletionEventStore())
        recorder.recordModelUsage(
            provider: completion.provider, model: completion.model, usage: completion.usage,
            contextHash: "native-loopback", projectRoot: root.path
        )
        recorder.recordModelUsage(
            provider: completion.provider, model: completion.model, usage: nil,
            contextHash: "unreported-control", projectRoot: root.path
        )
    }

    func testCanceledProviderAttemptStillBlocksConfiguredCostCap() async throws {
        let suite = "GhostTextAccountingTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestUserDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        InlineCompletionPolicy.setCostCapPer1kUSD(0.01, defaults: defaults)
        InlineCompletionPolicy.setLatencyBudgetMs(500, defaults: defaults)
        let route = CompletionModelSettings.route(defaults: defaults)
        let cancellation = CompletionCancellation()
        let telemetry = GhostTextTelemetry()
        let recorder = InlineCompletionReplayRecorder(sessionID: "cancelled", eventStore: InlineCompletionEventStore())
        let service = GhostTextService(
            telemetry: telemetry, defaults: defaults, recorder: recorder,
            provider: CancellingCompletionProvider(
                modelID: route.modelID, providerName: route.providerName,
                cancel: { cancellation.cancel() }
            )
        )
        cancellation.service = service
        let accounted = expectation(description: "cancelled attempt accounted")
        let observation = telemetry.$snapshot.dropFirst().filter { $0.modelRequestCount == 1 }
            .prefix(1).sink { _ in accounted.fulfill() }
        defer { observation.cancel() }
        service.requestCompletion(content: "let x = ", cursorPosition: 8, filePath: "test.swift", projectRoot: root.path) { _ in
            XCTFail("cancelled request must not deliver a stale suggestion")
        }
        await fulfillment(of: [accounted], timeout: 2)
        XCTAssertEqual(cancellation.calls, 1)
        XCTAssertEqual(telemetry.snapshot.modelRequestCount, 1)
        XCTAssertEqual(telemetry.snapshot.shownCount, 0)
        XCTAssertEqual(telemetry.snapshot.unreportedCompletions, 1)
        XCTAssertTrue(InlineCompletionPolicy.isCostCapBlocking(defaults: defaults, telemetry: telemetry))
        let data = try Data(contentsOf: root.appendingPathComponent(".burin/usage.ndjson"))
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(row["event"] as? String, "unreported")
        XCTAssertNil(row["provider_call_count"])
        XCTAssertNil(row["input_tokens"])
        var refused = false
        service.requestCompletion(content: "let x = ", cursorPosition: 8, filePath: "test.swift", projectRoot: root.path) { result in
            XCTAssertNil(result)
            refused = true
        }
        XCTAssertTrue(refused)
        XCTAssertEqual(cancellation.calls, 1)
    }
}

@MainActor
private final class CompletionCancellation {
    weak var service: GhostTextService?
    var calls = 0

    func cancel() {
        calls += 1
        service?.cancel()
    }
}

private struct CancellingCompletionProvider: GhostTextProvider {
    let modelID: String
    let providerName: String
    let cancel: @MainActor @Sendable () -> Void

    func complete(prefix: String, suffix: String, language: String, path: String) async -> GhostTextCompletion? {
        await cancel()
        return nil
    }
}
