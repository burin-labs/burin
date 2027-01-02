import Foundation

/// Schema of the completion gate's receipt, published on the agent stream.
public let harnCompletionReceiptSchema = "burin.completion_receipt.v1"

/// What the completion gate's receipt says about the work.
public enum HarnReceiptCompletion: String, Sendable, Equatable {
    /// The work was checked and is done.
    case complete
    /// The work was checked and is not done.
    case incomplete
    /// Nothing established a verdict. Never a pass.
    case unverified
}

/// Required-check facts projected from the existing completion receipt.
public struct HarnRequiredCheck: Sendable, Equatable, Codable {
    public let name: String
    public let observed: String
    public let reason: String

    init?(value: ACPValue) {
        guard let fields = value.objectValue,
              let name = fields["name"]?.stringValue, !name.isEmpty,
              let observed = fields["observed"]?.stringValue, !observed.isEmpty,
              let reason = fields["reason"]?.stringValue else { return nil }
        self.name = name
        self.observed = observed
        self.reason = reason
    }
}

/// The completion gate's verdict, read the way every surface reads it.
///
/// The gate publishes its receipt (`burin.completion_receipt.v1`) as a typed
/// checkpoint on the agent stream. Headless and the TUI read the same receipt
/// through `burin_tui_headless::completion_verdict`; this is the IDE's reader.
/// Both are checked against `spec/completion-receipt-verdicts.json`, so the
/// rule cannot drift between the Rust and Swift surfaces.
public struct HarnCompletionReceiptVerdict: Sendable, Equatable {
    public let stopDecisionReported: Bool
    public let completion: HarnReceiptCompletion
    /// Whether the gate refused the turn, distinct from whether verification
    /// ran. A refused turn is not finished even when it changed no files.
    public let rejected: Bool
    /// Whether the run wrote to the workspace.
    public let workLanded: Bool
    /// Nil means the inventory was absent or malformed, distinct from a measured empty list.
    public let requiredChecks: [HarnRequiredCheck]?
    /// Whether the last run of a check is still red.
    public let hasFailedCheck: Bool

    /// Gate reasons that mean no usable verdict exists, rather than an adverse
    /// one. A required check that ran and refused is absent on purpose.
    static let verdictMissingReasons: Set<String> = [
        "missing_verification",
        "declared_verifier_missing",
        "verifier_green_before_any_write",
        "verifier_unavailable",
        "required_checks_unmeasured"
    ]

    public init(
        completion: HarnReceiptCompletion, rejected: Bool, workLanded: Bool,
        requiredChecks: [HarnRequiredCheck]? = nil, hasFailedCheck: Bool = false, stopDecisionReported: Bool = true
    ) {
        self.completion = completion
        self.rejected = rejected
        self.workLanded = workLanded
        self.requiredChecks = requiredChecks
        self.hasFailedCheck = hasFailedCheck
        self.stopDecisionReported = stopDecisionReported
    }

    /// Read a receipt. `nil` when it carries no gate verdict.
    public init?(receipt: [String: ACPValue]) {
        guard let session = receipt["product_session"]?.objectValue,
              let anyVerificationRan = session["any_verification_ran"]?.boolValue,
              let gatePassed = receipt["gate_passed"]?.boolValue
        else {
            return nil
        }
        let reason = receipt["gate_reason"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let accepted = receipt["stop_decision"]?.objectValue?["accepted"]?.boolValue
        let completion: HarnReceiptCompletion
        if !anyVerificationRan {
            completion = .unverified
        } else if gatePassed {
            completion = .complete
        } else if let reason, Self.verdictMissingReasons.contains(reason) {
            completion = .unverified
        } else {
            completion = .incomplete
        }
        self.init(
            completion: completion,
            rejected: accepted == false,
            workLanded: session["saw_write"]?.boolValue ?? false,
            requiredChecks: receipt["required_checks"]?.arrayValue.flatMap { values in
                let checks = values.compactMap(HarnRequiredCheck.init(value:))
                return checks.count == values.count ? checks : nil
            },
            hasFailedCheck: receipt["failed_check"]?.stringValue?.isEmpty == false,
            stopDecisionReported: accepted != nil
        )
    }

    /// Read the receipt a typed checkpoint carries, or `nil` for any other checkpoint.
    public init?(checkpoint: [String: ACPValue]) {
        guard checkpoint["schema"]?.stringValue == harnCompletionReceiptSchema else { return nil }
        self = Self(receipt: checkpoint)
            ?? Self(completion: .unverified, rejected: false, workLanded: false, stopDecisionReported: false)
    }
}

/// How the IDE ends a turn that finished its work.
public enum HarnNaturalTurnEnd: Equatable, Sendable {
    /// Finished, and nothing contradicts it.
    case completed
    /// Finished, but no test or verifier checked the changes. Done, with one
    /// quiet caveat; not a failure.
    case unchecked
    /// Finished with changes, but the checks that ran did not pass. The
    /// warning stays visible; it is not a refusal.
    case unverified(String)
    /// The completion gate did not accept the work.
    case notFinished(String)

    static let notFinishedMessage =
        "Not finished: Burin's completion checks did not accept this turn's work."
    static let checksFailedMessage = "Changes made; the checks that ran did not pass."
    static let unreportedDecisionMessage =
        "Burin did not receive a completion result for this turn. Please try again."

    /// `completion_unverified` reasons that mean the work landed and only the
    /// check is missing: the gate spent its refusals, or a prose edit had no
    /// project verifier to run.
    static let uncheckedCompletionReasons: Set<String> = [
        "veto_budget_exhausted",
        "document_write_without_project_verifier"
    ]

    /// Whether a run that ended on this terminal finished its work.
    public static func finishedWork(_ terminal: HarnAgentTerminalOutcome?) -> Bool {
        terminal?.kind == .natural || isUncheckedCompletion(terminal)
    }

    static func isUncheckedCompletion(_ terminal: HarnAgentTerminalOutcome?) -> Bool {
        guard let terminal, terminal.kind == .completionUnverified else { return false }
        return uncheckedCompletionReasons.contains(terminal.reason)
    }

    /// Decide from the run's terminal and the gate's latest receipt.
    public init(terminal: HarnAgentTerminalOutcome?, receipt: HarnCompletionReceiptVerdict?) {
        if Self.isUncheckedCompletion(terminal) {
            self = receipt?.hasFailedCheck == true ? .unverified(Self.checksFailedMessage) : .unchecked
            return
        }
        self.init(receipt: receipt)
    }

    /// Decide from the gate's latest receipt this turn, when there was one.
    public init(receipt: HarnCompletionReceiptVerdict?) {
        if receipt?.stopDecisionReported == false {
            self = .notFinished(Self.unreportedDecisionMessage)
            return
        }
        if receipt?.rejected == true {
            self = .notFinished(Self.notFinishedMessage)
            return
        }
        switch receipt?.completion {
        case .incomplete where receipt?.workLanded == true:
            self = .unverified(Self.checksFailedMessage)
        case .unverified where receipt?.workLanded == true:
            self = .unchecked
        default:
            self = .completed
        }
    }
}
