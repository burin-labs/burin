import XCTest
@testable import BurinCore

final class HarnPromptFailureNoticeTests: XCTestCase {
    func testDispatchFaultUsesRuntimeRecoveryWhileParseFailureKeepsModelRecovery() throws {
        let error = HarnVMError.rpcError(
            code: -32000,
            message: "agent_loop: tool_caller result missing `tool_name`",
            data: .object([
                "schema": .string("harn.acp.prompt_error.v1"),
                "terminalClass": .string("agent_loop_protocol_failure"),
                "provider": .string("dispatch-route-canary")
            ])
        )
        let typed = try XCTUnwrap(error.promptErrorData)
        let terminal = outcome(.runtimeError, reason: "empty_provider_request", terminalClass: .agentLoopProtocolFailure)
        for notice in [HarnPromptFailureNotice.message(for: typed), HarnPromptFailureNotice.message(for: terminal)] {
            XCTAssertTrue(notice.contains("agent runtime"), notice)
            XCTAssertTrue(notice.contains("Restart"), notice)
            XCTAssertTrue(notice.contains("diagnostics"), notice)
            XCTAssertFalse(notice.contains("model"), notice)
            XCTAssertFalse(notice.contains("tool_name"), notice)
            XCTAssertFalse(notice.contains("dispatch-route-canary"), notice)
        }
        let malformed = HarnPromptFailureNotice.message(
            for: outcome(.runtimeError, reason: "malformed output", terminalClass: .parseDropped)
        )
        XCTAssertTrue(malformed.contains("choose a model"), malformed)
        XCTAssertFalse(malformed.contains("Restart"), malformed)
    }

    func testEveryTypedStopKeepsBoundaryDiagnosticsOutOfThePrimaryNotice() throws {
        XCTAssertFalse(HarnAgentTerminalClass.allCases.isEmpty)
        for terminalClass in HarnAgentTerminalClass.allCases + [.init(rawValue: "future_terminal_class")] {
            let error = HarnVMError.rpcError(
                code: -32000,
                message: "boundary-diagnostic-canary HTTP 401 [auth_failure]",
                data: .object([
                    "schema": .string("harn.acp.prompt_error.v1"),
                    "terminalClass": .string(terminalClass.rawValue)
                ])
            )
            let typed = try XCTUnwrap(error.promptErrorData)
            let terminal = outcome(.providerError, reason: "boundary-diagnostic-canary", terminalClass: terminalClass)
            for notice in [HarnPromptFailureNotice.message(for: typed), HarnPromptFailureNotice.message(for: terminal)] {
                XCTAssertEqual(notice, TurnStopNotices.notice(for: terminalClass).transcript)
                XCTAssertFalse(notice.isEmpty)
                XCTAssertFalse(notice.contains("boundary-diagnostic-canary"), terminalClass.rawValue)
                XCTAssertFalse(notice.contains("HTTP 401"), terminalClass.rawValue)
                XCTAssertFalse(notice.contains("auth_failure"), terminalClass.rawValue)
            }
        }
    }

    func testProviderContentPolicyUsesTypedFactsOnBothPromptBoundaries() throws {
        let payload = ACPValue.object([
            "schema": .string("harn.acp.prompt_error.v1"),
            "terminalClass": .string("provider_content_policy"),
            "kind": .string("terminal"),
            "reason": .string("content_policy")
        ])
        let error = HarnVMError.rpcError(code: 400, message: "invalid key, timeout, retry", data: payload)
        let typed = try XCTUnwrap(error.promptErrorData)
        let terminal = outcome(.providerError, reason: "invalid key, timeout, retry", terminalClass: .providerContentPolicy)

        for notice in [HarnPromptFailureNotice.message(for: typed), HarnPromptFailureNotice.message(for: terminal)] {
            XCTAssertEqual(notice, "The model provider refused this request under its content policy. Change the request or choose a model.")
        }
    }

    func testManagedSpendPauseUsesItsOwnRemedyOnBothPromptBoundaries() throws {
        let payload = ACPValue.object([
            "schema": .string("harn.acp.prompt_error.v1"),
            "terminalClass": .string("managed_spend_paused"),
            "kind": .string("terminal"),
            "reason": .string("managed_spend_paused"),
            "provider": .string("gateway"),
            "model": .string("model")
        ])
        let error = HarnVMError.rpcError(code: 429, message: "billing limit", data: payload)
        let typed = try XCTUnwrap(error.promptErrorData)
        let terminal = outcome(.providerError, reason: "opaque", terminalClass: .managedSpendPaused)

        for notice in [HarnPromptFailureNotice.message(for: typed), HarnPromptFailureNotice.message(for: terminal)] {
            XCTAssertTrue(notice.contains("provider or gateway paused this request"), notice)
            XCTAssertTrue(notice.contains("Check your provider account"), notice)
            XCTAssertFalse(notice.contains("burincode.com"), notice)
            XCTAssertFalse(notice.contains("provider key"), notice)
            XCTAssertFalse(notice.contains("Update Burin"), notice)
            XCTAssertFalse(notice.contains("Add credit"), notice)
        }

        let billing = HarnPromptFailureNotice.message(
            for: outcome(.providerError, reason: "opaque", terminalClass: .providerBilling)
        )
        XCTAssertTrue(billing.contains("Add credit"), billing)
        XCTAssertFalse(billing.contains("gateway paused"), billing)
    }

    func testManagedAllowanceUsesTheServiceRemedyOnBothPromptBoundaries() throws {
        let remedy = "Your gateway allowance is used up. Ask your gateway admin: mailto:billing@example.com"
        let payload = ACPValue.object([
            "schema": .string("harn.acp.prompt_error.v1"),
            "terminalClass": .string("managed_allowance_unavailable"),
            "reason": .string("managed_allowance_unavailable"),
            "message": .string(remedy),
            "detail": .string("HTTP 402 transport diagnostic"),
            "provider": .string("gateway")
        ])
        let error = HarnVMError.rpcError(code: 402, message: "billing limit", data: payload)
        let typed = try XCTUnwrap(error.promptErrorData)
        var terminal = outcome(.providerError, reason: "managed_allowance_unavailable", terminalClass: .managedAllowanceUnavailable)
        terminal.message = remedy
        terminal.detail = "HTTP 402 transport diagnostic"
        XCTAssertEqual(HarnPromptFailureNotice.message(for: typed), "\(remedy) (gateway)")
        XCTAssertEqual(HarnPromptFailureNotice.message(for: terminal), remedy)
        XCTAssertEqual(TurnStopNotices.notice(for: .providerBilling, sourceMessage: remedy).transcript,
                       TurnStopNotices.notice(for: .providerBilling).transcript)
    }

    func testConfiguredPolicyRefusalDoesNotClaimAMissingTool() throws {
        let payload = ACPValue.object([
            "schema": .string("harn.acp.prompt_error.v1"),
            "terminalClass": .string("tool_policy_rejected"),
            "category": .string("egress_blocked"),
            "reason": .string("policy_denied"),
            "code": .string("inference_boundary.local_only"),
            "provider": .string("fireworks"),
            "model": .string("accounts/fireworks/models/gpt-oss-120b")
        ])
        let error = HarnVMError.rpcError(code: -32000, message: "opaque", data: payload)
        let typed = try XCTUnwrap(error.promptErrorData)
        let terminal = outcome(.runtimeError, reason: "opaque", terminalClass: .toolPolicyRejected)

        for notice in [HarnPromptFailureNotice.message(for: typed), HarnPromptFailureNotice.message(for: terminal)] {
            XCTAssertEqual(notice, "The request was blocked by a configured policy. Review the applicable settings or permissions before retrying.")
            XCTAssertFalse(notice.contains("Restart"))
            XCTAssertFalse(notice.contains("required tool"))
            XCTAssertFalse(notice.contains("fireworks"))
            XCTAssertFalse(notice.contains("local_only"))
        }
    }

    func testUnavailableHostBridgeKeepsTheRequiredToolRemedy() {
        let terminal = outcome(.runtimeError, reason: "opaque", terminalClass: .hostBridgeUnimplemented)
        XCTAssertEqual(
            HarnPromptFailureNotice.message(for: terminal),
            "The current runtime cannot provide a required tool. Restart the agent runtime, then resend the message."
        )
    }

    func testNetworkErrorReasonNamesTheConnectionAndTheActualRoute() throws {
        let payload = ACPValue.object([
            "schema": .string("harn.acp.prompt_error.v1"),
            "terminalClass": .string("provider_unavailable"),
            "kind": .string("transient"),
            "reason": .string("network_error"),
            "provider": .string("fireworks"),
            "model": .string("accounts/fireworks/models/gpt-oss-120b")
        ])
        let error = HarnVMError.rpcError(code: 429, message: "rate limited", data: payload)
        let typed = try XCTUnwrap(error.promptErrorData)

        let notice = HarnPromptFailureNotice.message(for: typed)
        XCTAssertTrue(notice.contains("could not reach the model provider"))
        XCTAssertTrue(notice.contains("network connection"))
        XCTAssertTrue(notice.contains("fireworks/accounts/fireworks/models/gpt-oss-120b"))
        XCTAssertFalse(notice.contains("rate limit"))
    }

    /// The two arms this replaced keyed on `tool_contract_unsupported` and
    /// `provider_degraded`, which Harn emits at no revision. Both now fall
    /// through to the terminal-class presentation, which is the honest answer
    /// for a value the taxonomy does not contain (bc#7727).
    func testAValueHarnNeverEmitsFallsThroughToTheTerminalClassNotice() throws {
        let payload = ACPValue.object([
            "schema": .string("harn.acp.prompt_error.v1"),
            "terminalClass": .string("provider_unavailable"),
            "kind": .string("provider_degraded"),
            "provider": .string("openrouter"),
            "model": .string("qwen/qwen3-coder-next")
        ])
        let error = HarnVMError.rpcError(code: -32000, message: "opaque", data: payload)
        let typed = try XCTUnwrap(error.promptErrorData)

        let notice = HarnPromptFailureNotice.message(for: typed)
        XCTAssertFalse(notice.contains("degraded"))
        XCTAssertTrue(notice.contains("openrouter/qwen/qwen3-coder-next"))
    }

    func testUnknownErrorPayloadIsNotTreatedAsTypedHarnData() {
        let error = HarnVMError.rpcError(
            code: -32000,
            message: "opaque",
            data: .object(["terminalClass": .string("provider_unavailable")])
        )
        XCTAssertNil(error.promptErrorData)
    }

    func testMissingBundledRuntimeNamesTheSetupCommandInsteadOfTheInternalFailure() throws {
        let notice = try XCTUnwrap(HarnPromptFailureNotice.message(for: .bundledRuntimeMissing))

        XCTAssertTrue(notice.contains("make setup"))
        XCTAssertTrue(notice.contains("agent runtime is not installed"))
        // The diagnostic vocabulary stays in `errorDescription`; a user reading
        // the transcript never sees it.
        XCTAssertFalse(notice.lowercased().contains("projection"))
        XCTAssertFalse(notice.lowercased().contains("harn-package-state"))
    }

    func testMissingHarnBinaryShareTheSameSetupRemedy() throws {
        XCTAssertEqual(
            HarnPromptFailureNotice.message(for: .binaryNotFound),
            HarnPromptFailureNotice.message(for: .bundledRuntimeMissing)
        )
    }

    func testFailuresWithoutASetupRemedyFallThroughToGenericFormatting() {
        XCTAssertNil(HarnPromptFailureNotice.message(for: .cancelled))
        XCTAssertNil(HarnPromptFailureNotice.message(for: .encodingFailed))
        XCTAssertNil(
            HarnPromptFailureNotice.message(for: .runtimePackagePreparationFailed("disk full"))
        )
    }

    func testDiagnosticDescriptionStillNamesTheAbsentPackageState() throws {
        let description = try XCTUnwrap(HarnVMError.bundledRuntimeMissing.errorDescription)

        XCTAssertTrue(description.contains("harn-package-state"))
    }

    // MARK: - Terminal outcomes on a completed prompt

    private func outcome(
        _ kind: HarnAgentTerminalKind,
        reason: String,
        owner: HarnAgentTerminalOwner = .unknown,
        terminalClass: HarnAgentTerminalClass? = nil
    ) -> HarnAgentTerminalOutcome {
        HarnAgentTerminalOutcome(
            kind: kind,
            reason: reason,
            owner: owner,
            terminalClass: terminalClass
        )
    }

    func testNoTerminalKindRendersItsWireVocabularyToTheUser() {
        // The regression this replaces presented "Agent stopped (policy_budget):
        // max_iterations" — the protocol's own strings, verbatim, in primary UI.
        for kind in HarnAgentTerminalKind.allCases {
            let notice = HarnPromptFailureNotice.message(
                for: outcome(kind, reason: "max_iterations")
            )
            XCTAssertFalse(
                notice.contains(kind.rawValue),
                "\(kind.rawValue) leaked its wire string into the presented message"
            )
            XCTAssertFalse(notice.contains("Agent stopped"))
        }
    }

    /// Every limit used to read "ran out of steps"; only the spending limit has a setting.
    func testALimitStopNamesItsLimitAndOffersTheSettingForSpending() {
        var stop = HarnAgentEventBudgetExhausted(maxIterations: 25)
        stop.limit = "total_cost"
        stop.limitValue = 1
        stop.sessionCostUsd = 0.98
        func failure(_ reason: String, _ stop: HarnAgentEventBudgetExhausted?) -> HarnTurnFailure {
            HarnPromptFailureNotice.failure(for: outcome(.policyBudget, reason: reason, owner: .policy), budgetStop: stop)
        }
        XCTAssertEqual(
            failure("total_cost", stop),
            HarnTurnFailure(message: "Stopped at the $1.00 session limit ($0.98 spent). Raise the limit to continue.", remedies: [.spendingLimit])
        )
        XCTAssertEqual(failure("total_budget_usd", nil), HarnTurnFailure(message: "Stopped at a limit.", remedies: [.spendingLimit]))
        XCTAssertEqual(
            failure("max_iterations", HarnAgentEventBudgetExhausted(maxIterations: 25, budgetKind: "max_iterations")),
            HarnTurnFailure(message: "Stopped after 25 steps. Say continue to give it more.", remedies: [.otherModel])
        )
        // An earlier stop at another limit lends this one no numbers.
        XCTAssertEqual(failure("max_iterations", stop).message, "Stopped at a limit.")
        XCTAssertEqual(failure("llm_tokens", stop).message, "Stopped at the token limit for one message.")
        for reason in ["unpriced_call", "llm_tokens", "deadline", "circuit_breaker", "max_verify_attempts"] {
            XCTAssertEqual(failure(reason, stop).remedies, reason == "max_verify_attempts" ? [] : [.otherModel], reason)
            XCTAssertFalse(failure(reason, stop).message.contains("steps"), reason)
        }
    }

    /// Another model is offered where it can help, and nowhere else.
    func testWhichStopsOfferAnotherModel() {
        for kind in HarnAgentTerminalKind.allCases where kind != .policyBudget {
            let helps = [.policyNoProgress, .policyThrash, .completionUnverified, .providerError].contains(kind)
            let remedies = HarnPromptFailureNotice.failure(for: outcome(kind, reason: "")).remedies
            XCTAssertEqual(remedies, helps ? [.otherModel] : [], kind.rawValue)
        }
        let noHelp: Set<HarnAgentTerminalClass> = [
            .resourceBusy, .toolPolicyRejected, .hostBridgeUnimplemented, .agentLoopProtocolFailure, .genericThrow
        ]
        for terminalClass in HarnAgentTerminalClass.allCases {
            let stop = outcome(.providerError, reason: "", terminalClass: terminalClass)
            let remedies = HarnPromptFailureNotice.failure(for: stop).remedies
            XCTAssertEqual(remedies.contains(.otherModel), !noHelp.contains(terminalClass), terminalClass.rawValue)
        }
    }

    func testAProviderFailureNamesTheProviderAndARetryPath() {
        let notice = HarnPromptFailureNotice.message(
            for: outcome(.providerError, reason: "error", owner: .provider)
        )

        XCTAssertTrue(notice.contains("model provider"))
        XCTAssertTrue(notice.contains("retry"))
    }

    func testAPlaceholderExceptionReasonIsNotPresentedAsTheCause() {
        let notice = HarnPromptFailureNotice.message(
            for: outcome(.unknown, reason: "exception")
        )

        XCTAssertEqual(notice, TurnStopNotices.notice(for: .genericThrow).transcript)
        XCTAssertFalse(notice.contains("exception"))
        XCTAssertFalse(notice.contains("unknown"))
    }

    func testProviderSetupFailureShowsTheAffectedRouteWhenKnown() throws {
        let error = HarnVMError.rpcError(
            code: -32000,
            message: "private boundary detail",
            data: .object([
                "schema": .string("harn.acp.prompt_error.v1"),
                "terminalClass": .string("provider_misconfigured"),
                "provider": .string("anthropic"),
                "model": .string("claude-haiku-5-5")
            ])
        )
        let notice = HarnPromptFailureNotice.message(for: try XCTUnwrap(error.promptErrorData))
        XCTAssertTrue(notice.contains("a model for this request"), notice)
        XCTAssertTrue(notice.contains("anthropic/claude-haiku-5-5"), notice)
        XCTAssertFalse(notice.contains("No model is ready"), notice)
        XCTAssertFalse(notice.contains("private boundary detail"), notice)
    }

    func testATerminalClassOnTheSuccessPathUsesTheErrorPathCopy() {
        let notice = HarnPromptFailureNotice.message(
            for: outcome(
                .unknown,
                reason: "exception",
                terminalClass: .providerMisconfigured
            )
        )

        XCTAssertTrue(notice.contains("Burin couldn't use a model for this request"))
        XCTAssertFalse(notice.contains("No model is ready"))
        XCTAssertTrue(notice.contains("Models & keys"))
        XCTAssertFalse(notice.contains("exception"))
    }

    func testACapturedMissingKeyFromIterationInfoBecomesTheProviderSetupCopy() {
        let notice = HarnPromptFailureNotice.message(
            for: outcome(.unknown, reason: "exception"),
            lastProviderError: "Missing API key: set OPENAI_API_KEY in the environment"
        )

        XCTAssertTrue(notice.contains("Burin couldn't use a model for this request"))
        XCTAssertFalse(notice.contains("No model is ready"))
        XCTAssertFalse(notice.contains("OPENAI_API_KEY"))
        XCTAssertFalse(notice.contains("exception"))
    }

    func testARejectedKeyNamesTheProviderOnceAndOffersKeySettingsOnBothFailurePaths() throws {
        let error = HarnVMError.rpcError(
            code: -32000,
            message: "groq HTTP 401 Unauthorized [auth_failure]",
            data: .object([
                "schema": .string("harn.acp.prompt_error.v1"),
                "terminalClass": .string("provider_misconfigured"),
                "reason": .string("auth_failure"),
                "provider": .string("groq"),
                "model": .string("llama-4")
            ])
        )
        let terminal = outcome(.providerError, reason: "auth", terminalClass: .providerMisconfigured)
        let failures = [
            HarnPromptFailureNotice.failure(for: try XCTUnwrap(error.promptErrorData)),
            HarnPromptFailureNotice.failure(for: terminal, keyRejection: HarnKeyRejection(provider: "groq"))
        ]
        for failure in failures {
            let notice = failure.message
            XCTAssertTrue(notice.contains("rejected your API key"), notice)
            XCTAssertTrue(notice.localizedCaseInsensitiveContains("groq"), notice)
            XCTAssertFalse(notice.contains("HTTP 401"), notice)
            XCTAssertFalse(notice.hasSuffix(")"), "the sentence already names the provider: \(notice)")
            XCTAssertEqual(failure.remedies, [.providerKeys, .otherModel], notice)
        }
        XCTAssertEqual(
            HarnPromptFailureNotice.failure(for: outcome(.providerError, reason: "rate_limit", terminalClass: .rateLimited))
                .remedies,
            [.otherModel],
            "a remedy outside the key settings offers no way there"
        )
        XCTAssertFalse(
            HarnPromptFailureNotice.message(for: terminal).contains("rejected"),
            "the wider auth category alone does not prove the provider refused the key"
        )
    }

    func testAnUnclassifiedStopKeepsItsReasonInTheTypedOutcome() {
        let terminal = outcome(.unknown, reason: "host closed the stream")
        let notice = HarnPromptFailureNotice.message(for: terminal)
        XCTAssertEqual(notice, TurnStopNotices.notice(for: .genericThrow).transcript)
        XCTAssertFalse(notice.contains("host closed the stream"))
        XCTAssertEqual(terminal.reason, "host closed the stream")
    }

    func testAnUnclassifiedStopWithNoReasonStillTellsTheUserWhatToDo() {
        let notice = HarnPromptFailureNotice.message(for: outcome(.unknown, reason: "   "))

        XCTAssertEqual(notice, TurnStopNotices.notice(for: .genericThrow).transcript)
    }

    func testNewerTerminalVocabularyFailsForwardWithoutLeakingWireValues() {
        let outcomeNotice = HarnPromptFailureNotice.message(
            for: outcome(HarnAgentTerminalKind(rawValue: "newer_outcome"), reason: "opaque")
        )
        let classNotice = HarnPromptFailureNotice.message(
            for: outcome(
                .unknown,
                reason: "opaque",
                terminalClass: HarnAgentTerminalClass(rawValue: "newer_failure")
            )
        )

        for notice in [outcomeNotice, classNotice] {
            XCTAssertTrue(notice.contains("Update Burin"))
            XCTAssertTrue(notice.contains("retry"))
            XCTAssertFalse(notice.contains("newer_"))
        }
    }

    /// bc#7886: the three Harn-owned envelope fields are read through their
    /// generated types, not as wire spellings. The falsifier is the one the
    /// issue named — feed a value no pin lists and prove it arrives as a typed
    /// value carrying the wire string, rather than as an untyped `String?`
    /// nobody can tell apart from a known one.
    func testEnvelopeVocabulariesDecodeIntoTheirGeneratedTypes() throws {
        let payload = ACPValue.object([
            "schema": .string("harn.acp.prompt_error.v1"),
            "terminalClass": .string("provider_unavailable"),
            "category": .string("rate_limit"),
            "kind": .string("terminal"),
            "reason": .string("compaction_refused"),
            "provider": .string("openrouter"),
            "model": .string("qwen/qwen3-coder-next")
        ])
        let error = HarnVMError.rpcError(code: -32000, message: "opaque", data: payload)
        let typed = try XCTUnwrap(error.promptErrorData)

        XCTAssertEqual(typed.errorCategory, .rateLimit)
        XCTAssertEqual(typed.errorKind, .terminal)
        XCTAssertFalse(try XCTUnwrap(typed.errorCategory).isUnrecognized)
        XCTAssertFalse(try XCTUnwrap(typed.errorKind).isUnrecognized)

        // The unrecognized arm: preserved verbatim, and reported as such.
        let reason = try XCTUnwrap(typed.errorReason)
        XCTAssertTrue(reason.isUnrecognized)
        XCTAssertEqual(reason.rawValue, "compaction_refused")

        // And it takes no remedy arm, exactly as
        // `HarnLlmErrorReason::Unrecognized(_)` does on the Rust side: the
        // notice comes from the terminal class and never leaks the wire value.
        let notice = HarnPromptFailureNotice.message(for: typed)
        XCTAssertFalse(notice.contains("compaction_refused"))
        XCTAssertFalse(notice.contains("network connection"))
        XCTAssertTrue(notice.contains("openrouter/qwen/qwen3-coder-next"))
    }

    /// Absent fields must read as absent, never as a member of the vocabulary.
    /// Without this, a `nil` that decoded into some default would be
    /// indistinguishable from a value Harn actually sent.
    func testAbsentEnvelopeVocabulariesStayNil() throws {
        let payload = ACPValue.object([
            "schema": .string("harn.acp.prompt_error.v1"),
            "terminalClass": .string("provider_unavailable")
        ])
        let error = HarnVMError.rpcError(code: -32000, message: "opaque", data: payload)
        let typed = try XCTUnwrap(error.promptErrorData)

        XCTAssertNil(typed.errorCategory)
        XCTAssertNil(typed.errorKind)
        XCTAssertNil(typed.errorReason)
    }

    /// A turn that ends naturally with nothing to read used to say nothing at
    /// all (bc#6931). It is not a runtime failure, so it must not carry the
    /// runtime remedy — and it must still tell the reader what to do next.
    func testAnEmptyTurnReportsItselfWithoutBlamingTheRuntime() {
        let notice = HarnPromptFailureNotice.emptyResponseMessage

        XCTAssertFalse(notice.isEmpty)
        XCTAssertTrue(notice.contains("Retry the task"))
        XCTAssertTrue(notice.contains("transcript"))
        XCTAssertFalse(notice.contains(HarnPromptFailureNotice.runtimeSetupRemedy))
        // The same vocabulary bar every other first-session failure meets: no
        // internal filenames, scripts, exit codes, or environment variables.
        for needle in [".harn", "scripts/", "brew ", "exit ", "fatal:", "stderr", "SIGKILL"] {
            XCTAssertFalse(notice.contains(needle), "leaked \(needle): \(notice)")
        }
        XCTAssertNil(notice.range(of: "[A-Z][A-Z0-9]{3,}_[A-Z0-9_]+", options: .regularExpression))
    }
}
