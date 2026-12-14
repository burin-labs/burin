//
//  ConversationLanguageConfigTests.swift
//  BurinCoreTests
//
//  The reply language reaches the pipeline as `pipeline_input.user_language`
//  ({code, name}), filled in by the one host handler every Swift route passes
//  through. The IDE registers its own pipeline_input callback, and the old env
//  overlay was never merged on the IDE turn path, so a saved Español still got
//  English replies; these exercise that handler, not a payload builder.
//

import XCTest
@testable import BurinCore

final class ConversationLanguageConfigTests: XCTestCase {
    private func deliveredLanguage(
        _ language: ConversationLanguage,
        hostPayload: HarnValue? = nil
    ) async throws -> ACPValue {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-language-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let context = AgentContext(projectRoot: root.path, task: "hola")
        let callbacks = HostCallbackRegistry()
        if let hostPayload {
            callbacks.register("host.runtime.pipeline_input") { _ in hostPayload }
        }
        context.hostCallbacks = callbacks
        context.config = AgentPipelineConfig(
            selectedModelId: "ollama-gemma4",
            selectedProvider: "ollama",
            conversationLanguage: language
        )
        let delegate = MinimalAgentDelegate()
        let server = HarnHostServer(
            context: context,
            environment: MinimalAgentEnvironment(projectRoot: root.path),
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        let delivered = try await server.handleHostInvoke(
            capability: "runtime", op: "pipeline_input", params: .object([:])
        )
        return delivered
    }

    /// The IDE's shape: a registered callback that knows nothing of language.
    func testSpanishReachesThePipelineThroughAHostWithItsOwnPayload() async throws {
        let language = try await deliveredLanguage(.spanish, hostPayload: .dict(["task": .string("hola")])).objectValue?["user_language"]
        XCTAssertEqual(language?.objectValue?["code"]?.stringValue, "es")
        XCTAssertEqual(
            language?.objectValue?["name"]?.stringValue,
            "Spanish",
            "the directive uses the English name; endonyms confuse models trained on English instructions"
        )
    }

    func testTheDefaultPayloadCarriesTheLanguageAndMatchesTheContract() async throws {
        let delivered = try await deliveredLanguage(.traditionalChinese)
        try SchemaContractAssertions.assertEncodableValue(delivered, matchesSchemaNamed: "llm_pipeline_input")
        let language = delivered.objectValue?["user_language"]
        XCTAssertEqual(language?.objectValue?["code"]?.stringValue, "zh-Hant")
        XCTAssertEqual(language?.objectValue?["name"]?.stringValue, "Traditional Chinese")
    }

    func testEnglishSendsNoLanguageSoThePromptPrefixStaysUnchanged() async throws {
        let language = try await deliveredLanguage(.english, hostPayload: .dict(["task": .string("hi")])).objectValue?["user_language"]
        XCTAssertNil(language)
    }

    /// The host owns the key: a route's stale value never outlives a change.
    func testTheConfiguredLanguageReplacesARoutesOwnValue() async throws {
        let stale = HarnValue.dict(["code": .string("fr"), "name": .string("French")])
        let spanish = try await deliveredLanguage(.spanish, hostPayload: .dict(["user_language": stale]))
        XCTAssertEqual(spanish.objectValue?["user_language"]?.objectValue?["code"]?.stringValue, "es")
        let english = try await deliveredLanguage(.english, hostPayload: .dict(["user_language": stale]))
        XCTAssertNil(english.objectValue?["user_language"])
    }

    func testRussianLocaleMatches() {
        XCTAssertEqual(ConversationLanguage.matching(localeIdentifier: "ru_RU"), .russian)
        XCTAssertEqual(ConversationLanguage.russian.pipelineInputValue,
                       .dict(["code": .string("ru"), "name": .string("Russian")]))
    }

    func testExplicitChineseScriptWinsOverRegionAndPrivateExtensions() {
        for region in ["TW", "HK", "MO"] {
            XCTAssertEqual(ConversationLanguage.matching(localeIdentifier: "zh-Hans-\(region)"), .simplifiedChinese)
            XCTAssertEqual(ConversationLanguage.matching(localeIdentifier: "zh-\(region)"), .traditionalChinese)
        }
        XCTAssertEqual(ConversationLanguage.matching(localeIdentifier: "zh-Hant-CN"), .traditionalChinese)
        XCTAssertEqual(ConversationLanguage.matching(localeIdentifier: "zh-CN-x-hant"), .simplifiedChinese)
        XCTAssertNil(ConversationLanguage.matching(localeIdentifier: "zh-Latn-CN"))
    }

    func testSystemDefaultResolvesAgainstSuppliedLocaleChain() {
        // The enum's resolver maps Locale.preferredLanguages to a concrete
        // supported language. We exercise the chain directly so the test
        // doesn't depend on the macOS host's actual locale.
        XCTAssertEqual(
            ConversationLanguage.resolved(from: .system, preferredLanguages: ["fr-CA"]),
            .french
        )
        XCTAssertEqual(
            ConversationLanguage.resolved(from: .system, preferredLanguages: ["zh-Hant-TW"]),
            .traditionalChinese
        )
        XCTAssertEqual(
            ConversationLanguage.resolved(from: .system, preferredLanguages: ["zh-CN"]),
            .simplifiedChinese
        )
        XCTAssertEqual(
            ConversationLanguage.resolved(from: .system, preferredLanguages: ["klingon", "en-GB"]),
            .english,
            "unknown locales must skip; English is the documented fallback"
        )
    }
}
