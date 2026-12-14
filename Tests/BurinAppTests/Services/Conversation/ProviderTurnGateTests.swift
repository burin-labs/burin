import Foundation
import XCTest
import AcceptanceSupport
@testable import BurinApp
@testable import BurinCore

@MainActor
final class ProviderTurnGateTests: XCTestCase {
    private enum Phase: Sendable, Equatable {
        case prepareLocalModel
        case observeLocalModel
        case providerPreflight
    }

    func testFixtureTurnInvokesNoLiveProviderOperation() async {
        let phases = MutexBox<[Phase]>(initialState: [])
        let gate = ProviderTurnGate(
            modelSource: .fixture,
            live: recordingOperations(phases: phases, blocker: "must not run")
        )

        await gate.prepareLocalModel(startTime: Date())
        let blocker = await gate.preflightProvider(route: route, environment: [:]) { _ in nil }

        XCTAssertNil(blocker)
        XCTAssertEqual(phases.withLock { $0 }, [])
    }

    func testLiveTurnInvokesPreparationThenPreflightAndReturnsBlocker() async {
        let phases = MutexBox<[Phase]>(initialState: [])
        let gate = ProviderTurnGate(
            modelSource: .liveProvider,
            live: recordingOperations(phases: phases, blocker: "provider unavailable")
        )

        await gate.prepareLocalModel(startTime: Date())
        let blocker = await gate.preflightProvider(route: route, environment: [:]) { _ in nil }

        XCTAssertEqual(blocker, "provider unavailable")
        XCTAssertEqual(phases.withLock { $0 }, [.prepareLocalModel, .observeLocalModel, .providerPreflight])
    }

    private func recordingOperations(
        phases: MutexBox<[Phase]>,
        blocker: String
    ) -> ProviderTurnGate.LiveOperations {
        .init(
            prepareLocalModel: { _ in
                phases.withLock { $0.append(.prepareLocalModel) }
            },
            observeOllama: { _, _ in
                phases.withLock { $0.append(.observeLocalModel) }
                return .available
            },
            preflightProvider: { _, _ in
                phases.withLock { $0.append(.providerPreflight) }
                return blocker
            }
        )
    }

    private var route: HarnLLMEnvironment.Route {
        .init(modelID: "devstral-small-2:24b", catalogProvider: "ollama", runtimeProvider: "ollama",
              supply: .local, explanation: "local test")
    }

    func testTurnObservesOnceThenReadinessAndWarmupUseThatRoute() async throws {
        let ready = expectation(description: "endpoint ready")
        let endpoint = try LocalModelEndpoint(ready: ready)
        defer { endpoint.stop() }
        await fulfillment(of: [ready], timeout: 5)
        let baseURL = try XCTUnwrap(endpoint.baseURL)
        try await ProviderRegistry.shared.prepareDefaultSelection()
        let manager = ConversationManager(defaults: try XCTUnwrap(TestUserDefaults.suite("ProviderTurnGateTests-\(UUID().uuidString)")))
        let environment = try runtimeEnvironment(manager: manager, baseURL: baseURL)
        let warmups = MutexBox<[(String, String)]>(initialState: [])
        manager.ollamaPreflightClient = .init(observe: OllamaPreflightClient.live.observe, preloadModel: { model, url in
            warmups.withLock { $0.append((model, url)) }
            await OllamaPreflight.preloadModel(model: model, baseURL: url)
        })
        let gate = ProviderTurnGate(modelSource: .liveProvider, live: .init(
            prepareLocalModel: { _ in }, observeOllama: manager.ollamaPreflightClient.observe,
            preflightProvider: { route, observed in await manager.preflightProviderError(route: route, observed: observed) }
        ))
        let tags = expectation(description: "held tags request")
        endpoint.expectTags(tags)
        let observations = MutexBox<[OllamaPreflight.Observation]>(initialState: [])
        let selected = route
        let returned = MutexBox<Bool>(initialState: false)
        let preflightReturned = expectation(description: "preflight returned before warmup finishes")
        let warmup = expectation(description: "warmup request held")
        endpoint.expectWarmup(warmup)
        let start = Date()
        let turn = Task {
            let blocker = await gate.preflightProvider(route: selected, environment: environment) { observed in
                observations.withLock { $0.append(observed!.outcome) }
                let result = await ModelAccessReadiness(routeProjection: { selected }, localObservation: observed).evaluate()
                return result.blocker?.message
            }
            returned.withLock { $0 = true }
            preflightReturned.fulfill()
            return blocker
        }
        await fulfillment(of: [tags], timeout: 5)
        XCTAssertEqual(endpoint.tagsCount, 1)
        XCTAssertFalse(returned.withLock { $0 }, "the held observation must be reached before readiness")
        endpoint.respond(status: 200, body: #"{"models":[{"name":"devstral-small-2:24b"}]}"#)
        await fulfillment(of: [preflightReturned, warmup], timeout: 5)
        endpoint.finishWarmup()
        let blocker = await turn.value
        XCTAssertNil(blocker)
        XCTAssertEqual(endpoint.tagsCount, 1, "readiness and preflight must not re-observe")
        XCTAssertEqual(observations.withLock { $0 }, [.available])
        XCTContext.runActivity(named: "Local model observation timing") { activity in
            let receipt = XCTAttachment(string: "tags=\(endpoint.tagsCount), elapsed=\(Date().timeIntervalSince(start))s including held response")
            receipt.lifetime = .keepAlways
            activity.add(receipt)
        }

        let nextTags = expectation(description: "changed model reobserved")
        endpoint.expectTags(nextTags)
        let changedRoute = HarnLLMEnvironment.Route(
            modelID: "missing-model", catalogProvider: "ollama", runtimeProvider: "ollama",
            supply: .local, explanation: "changed local model"
        )
        let next = Task {
            await gate.preflightProvider(route: changedRoute, environment: environment) { observed in
                let result = await ModelAccessReadiness(routeProjection: { changedRoute }, localObservation: observed).evaluate()
                return result.blocker?.message
            }
        }
        await fulfillment(of: [nextTags], timeout: 5)
        endpoint.respond(status: 200, body: #"{"models":[{"name":"devstral-small-2:24b"}]}"#)
        let changedBlocker = await next.value
        XCTAssertNotNil(changedBlocker)
        XCTAssertEqual(endpoint.tagsCount, 2)
        XCTAssertEqual(warmups.withLock { $0.first?.0 }, selected.modelID)
        XCTAssertEqual(warmups.withLock { $0.first?.1 }, baseURL)
        try await assertChangedEndpoint(gate: gate, manager: manager, selected: selected, originalURL: baseURL)
        XCTAssertEqual(warmups.withLock { $0.count }, 1, "failed observations must not warm a different route")
    }

    private func assertChangedEndpoint(
        gate: ProviderTurnGate, manager: ConversationManager, selected: HarnLLMEnvironment.Route, originalURL: String
    ) async throws {
        let otherReady = expectation(description: "changed endpoint ready")
        let other = try LocalModelEndpoint(ready: otherReady)
        defer { other.stop() }
        await fulfillment(of: [otherReady], timeout: 5)
        let otherURL = try XCTUnwrap(other.baseURL)
        let environment = try runtimeEnvironment(manager: manager, baseURL: otherURL)
        XCTAssertNotEqual(originalURL, otherURL)
        for status in [200, 503] {
            let observed = expectation(description: "changed endpoint observed with status \(status)")
            other.expectTags(observed)
            let lastObservation = MutexBox<OllamaPreflight.Observation?>(initialState: nil)
            let turn = Task {
                await gate.preflightProvider(route: selected, environment: environment) { observation in
                    lastObservation.withLock { $0 = observation?.outcome }
                    let result = await ModelAccessReadiness(routeProjection: { selected }, localObservation: observation).evaluate()
                    XCTAssertEqual(result.blocker == nil, status == 200, "unreadable and unavailable must remain distinct")
                    return result.blocker?.message
                }
            }
            await fulfillment(of: [observed], timeout: 5)
            other.respond(status: status, body: "{}")
            let blocker = await turn.value
            XCTAssertNotNil(blocker, "failed inventory reads must retain their recovery")
            switch lastObservation.withLock({ $0 }) {
            case .unknown(.some)?: XCTAssertEqual(status, 200)
            case .unavailable?: XCTAssertEqual(status, 503)
            default: XCTFail("failed endpoint observation must not authorize the old route")
            }
        }
        XCTAssertEqual(other.tagsCount, 2)
    }

    private func runtimeEnvironment(manager: ConversationManager, baseURL: String) throws -> [String: String] {
        let root = try makeTemporaryDirectory(prefix: "local-runtime-turn").path
        var environment = ["OLLAMA_HOST": baseURL]
        let config = manager.buildVMConfig(
            maxDuration: 300, projectRoot: root, llmEnvironment: &environment,
            executionPlan: .init(projectRoot: root, mode: .live, modelSource: .liveProvider,
                                 runtimeEnvironment: [:], runtimeError: nil)
        )
        let launched = HarnVMBridge.harnProcessEnvironment(
            extra: config.extraEnvironment, baseEnvironment: ["OLLAMA_HOST": "http://127.0.0.1:1"]
        )
        XCTAssertEqual(launched["OLLAMA_HOST"], baseURL, "launch must use the same frozen endpoint despite a different parent")
        return config.extraEnvironment
    }
}
