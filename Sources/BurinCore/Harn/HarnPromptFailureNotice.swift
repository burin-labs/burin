import Foundation

/// One-line IDE presentation of Harn's typed terminal facts. Harn owns the
/// classification; Burin owns the product remedy and route label.
public enum HarnPromptFailureNotice {
    /// Product remedy for the bridge failures a user can actually fix, keyed
    /// off the typed case rather than the failure prose. Returns nil for
    /// failures whose remedy is not a setup step, so the caller falls through
    /// to its generic formatting.
    ///
    /// Both cases below mean the same thing to the user: this build was
    /// launched from source without the Harn runtime, so the fetch step never
    /// ran. Burin refuses rather than downloading anything unprompted.
    public static func message(for error: HarnVMError) -> String? {
        switch error {
        case .bundledRuntimeMissing, .binaryNotFound:
            return runtimeMissingMessage
        default:
            return nil
        }
    }

    /// The one message for "this build has no agent runtime", wherever that is
    /// discovered: by the preflight guard before a turn starts, or by the bridge
    /// during one. Non-optional so a caller that already knows the condition can
    /// state it without unwrapping into a second, drifting sentence.
    public static let runtimeMissingMessage =
        "Burin's agent runtime is not installed in this build. \(runtimeSetupRemedy)"

    /// Chats run on Burin's own program and on nothing else.
    public static var ownProgramMissingMessage: String {
        ownProgramMissingMessage(isFromSource: LaunchOrigin.isFromSource)
    }

    static func ownProgramMissingMessage(isFromSource: Bool) -> String {
        "The program that Burin's chats run on is missing, so this chat can't start. " + (isFromSource
            ? "Run `make swift-build` in your Burin checkout, then restart Burin." : "Reinstall Burin, then reopen it.")
    }

    /// What the user is told when a turn ends on its own terms but leaves
    /// nothing to read.
    ///
    /// This is not a Harn failure — the run finished naturally — so it carries
    /// no remedy about the runtime. It exists because the alternative was
    /// silence: the prompt was accepted, the turn ran, and the conversation
    /// showed no reply and no error (bc#6931).
    public static let emptyResponseMessage =
        "The agent finished without writing a reply. Retry the task, or open the transcript to see what it did."

    /// The one step that produces a complete agent runtime for this build.
    ///
    /// Shared with the readiness surface so a runtime problem found before the
    /// turn and one found during it name the same fix.
    public static var runtimeSetupRemedy: String {
        runtimeSetupRemedy(isFromSource: LaunchOrigin.isFromSource)
    }

    public static func runtimeSetupRemedy(isFromSource: Bool) -> String {
        if isFromSource {
            return "Run `make setup` in your Burin checkout, then restart Burin."
        }
        return "Reinstall Burin, then reopen it."
    }

    /// Product presentation of the typed terminal outcome Harn attaches to a
    /// completed `session/prompt` whose turn did not finish naturally.
    ///
    /// This is the sibling of the `HarnACPPromptErrorData` overload below. Both
    /// describe a failed turn; they differ only in which side of the JSON-RPC
    /// boundary the failure landed on. When Harn ships `terminalClass` on the
    /// success-path outcome, this uses the same table as the error path. When
    /// the class is missing and the reason is a placeholder such as
    /// `exception`, a captured `iteration_info` provider error is the
    /// remaining cause — never the placeholder itself.
    public static func message(
        for outcome: HarnAgentTerminalOutcome,
        lastProviderError: String? = nil,
        keyRejection: HarnKeyRejection? = nil,
        budgetStop: HarnAgentEventBudgetExhausted? = nil
    ) -> String {
        failure(
            for: outcome, lastProviderError: lastProviderError, keyRejection: keyRejection, budgetStop: budgetStop
        ).message
    }

    /// `message(for:lastProviderError:keyRejection:)` with its remedy.
    public static func failure(
        for outcome: HarnAgentTerminalOutcome,
        lastProviderError: String? = nil,
        keyRejection: HarnKeyRejection? = nil,
        budgetStop: HarnAgentEventBudgetExhausted? = nil
    ) -> HarnTurnFailure {
        if let terminalClass = outcome.terminalClass {
            // The outcome's `reason` is the wider `auth` category, so the failed
            // call decides whether the provider actually refused the key.
            if terminalClass == .providerMisconfigured, let keyRejection {
                return keyRejected(provider: keyRejection.provider, model: nil)
            }
            return failure(
                forClass: terminalClass,
                provider: nil,
                model: nil,
                reason: HarnLlmErrorReason(rawValue: outcome.reason),
                sourceMessage: outcome.message
            )
        }
        if let captured = capturedProviderNotice(for: outcome, lastProviderError: lastProviderError) {
            return captured
        }
        if outcome.kind == .policyBudget {
            // `reason` names the limit; the event only adds its numbers, and
            // only if it is about that limit.
            let stop = budgetStop.flatMap { [$0.limit, $0.budgetKind].contains(outcome.reason) ? $0 : nil }
            let remedies: [TurnRemedy] = switch TurnStopNotices.budgetCeilingKinds[outcome.reason] {
            case "spend": [.spendingLimit]
            // The provider failed several times in a row; that is no limit of the run.
            case nil: outcome.reason == "circuit_breaker" ? [.otherModel] : []
            default: [.otherModel]
            }
            return HarnTurnFailure(
                message: TurnStopNotices.budgetCeilingSentence(kind: outcome.reason, stop: stop), remedies: remedies
            )
        }
        return HarnTurnFailure(
            message: message(forKnownOutcome: outcome),
            remedies: endsAnotherModelMayAvoid.contains(outcome.kind) ? [.otherModel] : []
        )
    }

    private static let endsAnotherModelMayAvoid: Set<HarnAgentTerminalKind> = [
        .policyNoProgress, .policyThrash, .completionUnverified, .providerError
    ]

    private static func message(forKnownOutcome outcome: HarnAgentTerminalOutcome) -> String {
        switch outcome.kind {
        case .natural:
            return "The task finished."
        case .userCancelled:
            return "The task was stopped."
        case .policyNoProgress:
            return "The task stopped making progress. Retry with a more specific goal."
        case .policyGuardrail:
            return "A safety rule stopped this task."
        case .policyStop:
            return "The task ended before it finished the goal. Retry the task."
        case .completionUnverified:
            return """
                The task said it was done, but Burin could not confirm the work. \
                Review the changes, then retry.
                """
        case .policyThrash:
            return """
                The task kept redoing the same work without getting closer. \
                Retry with a more specific goal.
                """
        case .providerError:
            return """
                The model provider could not finish this task. Check the provider \
                connection or switch models, then retry.
                """
        case .runtimeError:
            return TurnStopNotices.runtimeExit.transcript
        case .suspended:
            return "The task is paused and waiting to resume."
        case .unknown:
            return TurnStopNotices.notice(for: .genericThrow).transcript
        default:
            return "The task stopped in a way this version of Burin does not recognize. Update Burin, then retry."
        }
    }

    public static func message(for data: HarnACPPromptErrorData) -> String {
        failure(for: data).message
    }

    /// `message(for:)` with its remedy.
    public static func failure(for data: HarnACPPromptErrorData) -> HarnTurnFailure {
        if data.errorReason == .authFailure {
            return keyRejected(provider: data.provider, model: data.model)
        }
        return failure(forClass: data.terminalClass, provider: data.provider, model: data.model, reason: data.errorReason, sourceMessage: data.message)
    }

    private static func keyRejected(provider: String?, model: String?) -> HarnTurnFailure {
        let name = provider.flatMap { id in
            ProviderRegistry.shared.provider(named: id)?.displayName ?? id
        }
        return presented(TurnStopNotices.keyRejected(provider: name), route: routeLabel(provider: provider, model: model))
    }

    private static func failure(
        forClass terminalClass: HarnAgentTerminalClass,
        provider: String?,
        model: String?,
        reason: HarnLlmErrorReason? = nil,
        sourceMessage: String? = nil
    ) -> HarnTurnFailure {
        let notice = reason == .networkError
            ? TurnStopNotices.connectionFailure
            : TurnStopNotices.notice(for: terminalClass, sourceMessage: sourceMessage)
        let failure = presented(notice, route: routeLabel(provider: provider, model: model))
        // The sentence names no model, but one with a larger window helps.
        return terminalClass == .contextOverflow
            ? HarnTurnFailure(message: failure.message, remedies: [.otherModel]) : failure
    }

    private static func capturedProviderNotice(
        for outcome: HarnAgentTerminalOutcome,
        lastProviderError: String?
    ) -> HarnTurnFailure? {
        guard outcome.kind == .unknown || outcome.kind == .providerError else { return nil }
        guard let lastProviderError, !lastProviderError.isEmpty else { return nil }
        let lower = lastProviderError.lowercased()
        if lower.contains("missing api key") || lower.contains("no llm providers configured") {
            return failure(forClass: .providerMisconfigured, provider: nil, model: nil)
        }
        return HarnTurnFailure(message: """
            The model provider could not finish this task. Check the provider \
            connection or switch models, then retry.
            """, remedies: [.otherModel])
    }

    private static func routeLabel(provider: String?, model: String?) -> String? {
        let parts = [provider, model]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    private static func presented(_ notice: TurnStopNotice, route: String?) -> HarnTurnFailure {
        let message = notice.showRoute ? route.map { "\(notice.transcript) (\($0))" } : nil
        return HarnTurnFailure(
            message: message ?? notice.transcript,
            remedies: (notice.opensKeySettings ? [.providerKeys] : []) + (notice.offersModels ? [.otherModel] : [])
        )
    }
}

/// What a person can do about what ended a turn.
public enum TurnRemedy: Sendable, Equatable {
    case providerKeys
    case spendingLimit
    case otherModel
}

/// How a failed turn reads, and what helps, so a surface can offer those steps
/// as controls.
public struct HarnTurnFailure: Sendable, Equatable {
    public let message: String
    public let remedies: [TurnRemedy]

    public init(message: String, remedies: [TurnRemedy] = []) {
        self.message = message
        self.remedies = remedies
    }
}
