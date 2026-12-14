import XCTest
@testable import BurinApp
@testable import BurinCore

/// Regression cover for bc#6651: the first prompt on `main` died with Harn
/// reporting "No LLM providers configured", because the host handed the session
/// an environment carrying no provider credential at all.
///
/// bc#6646 narrowed credential staging to the selected provider unless the
/// escalation ladder is armed. That is right when the selected provider is
/// keyed. When it is not, the narrow set is *empty*, and since the ACP
/// environment grant is fixed at `session/new` the turn can never recover — a
/// configuration that ran the day before stops running. Before bc#6646 the
/// unconditional catalog fan-out incidentally supplied some other keyed
/// provider, which is what kept those setups working.
@MainActor
final class ProviderEnvironmentFallbackTests: XCTestCase {

    private let anthropicModel = "claude-haiku-4-5-20251001"

    /// Resolves a credential for exactly one provider, named at init.
    private func resolver(
        keyedProvider: String,
        envKey: String
    ) -> HarnLLMEnvironment.ProviderCredentialResolver {
        { provider, _, _ in
            provider.name.caseInsensitiveCompare(keyedProvider) == .orderedSame
                ? .init(envKey: envKey, value: "synthetic-value", supply: .saved)
                : nil
        }
    }

    /// The defect, stated as the product claim: a machine that holds a usable
    /// provider key must be able to run a turn, even when the selected provider
    /// is not the keyed one.
    func testUnkeyedSelectedProviderStillYieldsAUsableProviderEnvironment() async {
        let env = await HarnLLMEnvironment.build(
            providerName: "anthropic",
            modelName: anthropicModel,
            includeEscalationCandidates: false,
            credentialProjector: PassThroughCredentialProjector(),
            credentialResolver: resolver(keyedProvider: "openai", envKey: "OPENAI_API_KEY")
        )

        XCTAssertNotNil(
            env["OPENAI_API_KEY"],
            "A keyed provider must reach the session, or Harn starts the turn with nothing to dispatch to (bc#6651)."
        )
    }

    /// The fast path must stay fast: when the selected provider IS keyed, the
    /// host still declares only that one. This is the whole point of bc#6646 —
    /// one keychain item instead of one per provider the machine holds.
    func testKeyedSelectedProviderStaysNarrow() async {
        let env = await HarnLLMEnvironment.build(
            providerName: "anthropic",
            modelName: anthropicModel,
            includeEscalationCandidates: false,
            credentialProjector: PassThroughCredentialProjector(),
            credentialResolver: { provider, _, _ in
                // Every provider is keyed, so a widened set would be obvious.
                .init(
                    envKey: provider.authEnvKeys.first ?? "\(provider.name.uppercased())_API_KEY",
                    value: "synthetic-value",
                    supply: .saved
                )
            }
        )

        let credentialKeys = env.keys.filter { $0.hasSuffix("_API_KEY") }
        XCTAssertEqual(
            credentialKeys.count,
            1,
            "The selected provider resolved, so nothing should have widened. Got: \(credentialKeys.sorted())"
        )
        XCTAssertNotNil(env["ANTHROPIC_API_KEY"])
    }

    /// A local provider needs no key at all. Resolving zero credentials for it
    /// is correct, not a failure, and must not trigger the widening — otherwise
    /// someone running Ollama pays the whole catalog's keychain prompts for a
    /// key they never needed.
    func testLocalProviderResolvingNoCredentialDoesNotWiden() async {
        let env = await HarnLLMEnvironment.build(
            providerName: "ollama",
            modelName: "qwen3.6",
            includeEscalationCandidates: false,
            credentialProjector: PassThroughCredentialProjector(),
            credentialResolver: resolver(keyedProvider: "openai", envKey: "OPENAI_API_KEY")
        )

        XCTAssertNil(
            env["OPENAI_API_KEY"],
            "A local provider is runnable without a key; widening for it restages the catalog for nothing."
        )
    }

    /// Arming already widens, so the fallback must not double-apply or change
    /// what an armed run declares.
    func testArmedRunIsUnaffected() async {
        let env = await HarnLLMEnvironment.build(
            providerName: "anthropic",
            modelName: anthropicModel,
            includeEscalationCandidates: true,
            credentialProjector: PassThroughCredentialProjector(),
            credentialResolver: resolver(keyedProvider: "openai", envKey: "OPENAI_API_KEY")
        )

        XCTAssertNotNil(env["OPENAI_API_KEY"])
    }
}

/// Projects credentials to references without staging anything, so these tests
/// never touch a helper process or the system keychain.
private struct PassThroughCredentialProjector: HarnProviderCredentialProjecting {
    func references(for credentials: [String: String]) -> [String: String] {
        credentials.mapValues { _ in "harn-secret://test" }
    }
}
