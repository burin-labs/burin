import XCTest
import BurinCore
@testable import BurinApp

/// A missing provider credential is the failure that cost a first-run user their first
/// turn. These pin that it is now reported before a turn starts, in product
/// vocabulary, and that a usable route is left alone.
final class ModelAccessReadinessTests: XCTestCase {
    private func route(
        supply: HarnLLMEnvironment.Supply,
        provider: String = "openai",
        model: String = "gpt-5-codex"
    ) -> HarnLLMEnvironment.Route {
        HarnLLMEnvironment.Route(
            modelID: model,
            catalogProvider: provider,
            runtimeProvider: provider,
            supply: supply,
            explanation: "test"
        )
    }

    private func evaluate(_ route: HarnLLMEnvironment.Route) async -> ReadinessOutcome {
        let projected = route
        return await ModelAccessReadiness(routeProjection: { projected }).evaluate()
    }

    func testEverySupplyThatCanServeATurnIsLeftAlone() async {
        let direct = await evaluate(route(supply: .direct))
        XCTAssertEqual(direct, .ok)
        let local = await evaluate(route(supply: .local, provider: "ollama"))
        XCTAssertEqual(local, .ok)
    }

    func testAnUnavailableSupplyBlocksBeforeTheTurnAndNamesTheFix() async throws {
        let outcome = await evaluate(route(supply: .unavailable))

        let blocker = try XCTUnwrap(outcome.blocker)
        XCTAssertFalse(blocker.summary.contains("gpt-5-codex"))
        XCTAssertTrue(blocker.summary.contains("provider key before a turn"))
        XCTAssertTrue(blocker.remedy.contains("OpenAI"))
        XCTAssertTrue(blocker.remedy.contains("Models & keys"))
    }

    func testTheBlockingMessageCarriesNoProviderJargon() async throws {
        let outcome = await evaluate(route(supply: .unavailable))
        let blocker = try XCTUnwrap(outcome.blocker)

        // The terminal wording the user saw instead — env var names, config
        // paths, and the offline escape hatch — is diagnostic, not product copy.
        for jargon in ["OPENAI_API_KEY", "LLM_PROVIDER", "llm.toml", "HARN_LLM_PROVIDER", "env var"] {
            XCTAssertFalse(
                blocker.message.contains(jargon),
                "\(jargon) belongs in the trace, not in the message that replaces a turn"
            )
        }
    }

    func testTheRouteFactsAreKeptForTheTraceSurface() async throws {
        let outcome = await evaluate(route(supply: .unavailable))
        let blocker = try XCTUnwrap(outcome.blocker)
        let diagnostic = try XCTUnwrap(blocker.diagnostic)

        XCTAssertTrue(diagnostic.contains("supply=Unavailable"))
        XCTAssertTrue(diagnostic.contains("provider=openai"))
        XCTAssertTrue(diagnostic.contains("model=gpt-5-codex"))
    }

    func testAnEmptySelectionStillProducesAReadableSentence() async throws {
        let outcome = await evaluate(route(supply: .unavailable, provider: "", model: ""))
        let blocker = try XCTUnwrap(outcome.blocker)

        XCTAssertTrue(blocker.summary.hasPrefix("The selected model "), blocker.summary)
        XCTAssertFalse(blocker.remedy.contains("add a  key"))
    }
}
