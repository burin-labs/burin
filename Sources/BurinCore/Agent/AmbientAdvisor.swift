//
//  AmbientAdvisor.swift
//  BurinCore
//
//  Deterministic policy for the opt-in ambient advisor surface.
//

import Foundation

public enum AmbientAdvisorTipAction: String, Codable, Equatable, Sendable {
    case openContextWorkbench = "open_context_workbench"
    case openProblemsPanel = "open_problems_panel"
}

public struct AmbientAdvisorSignal: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let message: String
    public let actionTitle: String
    public let action: AmbientAdvisorTipAction
    public let source: String
    public let confidence: Double
    public let priority: Int

    public init(
        id: String,
        title: String,
        message: String,
        actionTitle: String,
        action: AmbientAdvisorTipAction,
        source: String,
        confidence: Double,
        priority: Int
    ) {
        self.id = id
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
        self.source = source
        self.confidence = min(1, max(0, confidence))
        self.priority = priority
    }

    func tip(createdAt: Date) -> AmbientAdvisorTip {
        AmbientAdvisorTip(
            id: id,
            title: title,
            message: message,
            actionTitle: actionTitle,
            action: action,
            source: source,
            confidence: confidence,
            priority: priority,
            createdAt: createdAt
        )
    }
}

public struct AmbientAdvisorTip: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let message: String
    public let actionTitle: String
    public let action: AmbientAdvisorTipAction
    public let source: String
    public let confidence: Double
    public let priority: Int
    public let createdAt: Date

    public init(
        id: String,
        title: String,
        message: String,
        actionTitle: String,
        action: AmbientAdvisorTipAction,
        source: String,
        confidence: Double,
        priority: Int,
        createdAt: Date
    ) {
        self.id = id
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
        self.source = source
        self.confidence = confidence
        self.priority = priority
        self.createdAt = createdAt
    }
}

public struct AmbientAdvisorConfig: Codable, Equatable, Sendable {
    public let confidenceThreshold: Double
    public let cooldownSeconds: TimeInterval
    public let userActivityQuietPeriodSeconds: TimeInterval

    public init(
        confidenceThreshold: Double = 0.86,
        cooldownSeconds: TimeInterval = 10 * 60,
        userActivityQuietPeriodSeconds: TimeInterval = 8
    ) {
        self.confidenceThreshold = min(1, max(0, confidenceThreshold))
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.userActivityQuietPeriodSeconds = max(0, userActivityQuietPeriodSeconds)
    }

    public static let `default` = AmbientAdvisorConfig()
}

public struct AmbientAdvisorEvaluationInput: Equatable, Sendable {
    public let enabled: Bool
    public let now: Date
    public let agentIsProcessing: Bool
    public let lastUserActivityAt: Date?
    public let lastPresentedAt: Date?
    public let dismissedTipIDs: Set<String>
    public let signals: [AmbientAdvisorSignal]

    public init(
        enabled: Bool,
        now: Date,
        agentIsProcessing: Bool,
        lastUserActivityAt: Date? = nil,
        lastPresentedAt: Date? = nil,
        dismissedTipIDs: Set<String> = [],
        signals: [AmbientAdvisorSignal]
    ) {
        self.enabled = enabled
        self.now = now
        self.agentIsProcessing = agentIsProcessing
        self.lastUserActivityAt = lastUserActivityAt
        self.lastPresentedAt = lastPresentedAt
        self.dismissedTipIDs = dismissedTipIDs
        self.signals = signals
    }
}

public enum AmbientAdvisorSuppressionReason: String, Codable, Equatable, Sendable {
    case disabled
    case agentBusy = "agent_busy"
    case activeUserInput = "active_user_input"
    case cooldown
    case noGroundedSignal = "no_grounded_signal"
    case belowConfidenceThreshold = "below_confidence_threshold"
    case dismissed
}

public struct AmbientAdvisorEvaluation: Equatable, Sendable {
    public let tip: AmbientAdvisorTip?
    public let suppressionReason: AmbientAdvisorSuppressionReason?
    public let latencyMs: Double

    public init(
        tip: AmbientAdvisorTip?,
        suppressionReason: AmbientAdvisorSuppressionReason?,
        latencyMs: Double
    ) {
        self.tip = tip
        self.suppressionReason = suppressionReason
        self.latencyMs = latencyMs
    }
}

public enum AmbientAdvisorEvaluator {
    public static func evaluate(
        _ input: AmbientAdvisorEvaluationInput,
        config: AmbientAdvisorConfig = .default
    ) -> AmbientAdvisorEvaluation {
        let start = ContinuousClock.now
        let result = evaluateWithoutLatency(input, config: config)
        let elapsed = start.duration(to: .now)
        return AmbientAdvisorEvaluation(
            tip: result.tip,
            suppressionReason: result.suppressionReason,
            latencyMs: elapsed.milliseconds
        )
    }

    private static func evaluateWithoutLatency(
        _ input: AmbientAdvisorEvaluationInput,
        config: AmbientAdvisorConfig
    ) -> (tip: AmbientAdvisorTip?, suppressionReason: AmbientAdvisorSuppressionReason?) {
        guard input.enabled else {
            return (nil, .disabled)
        }
        guard !input.agentIsProcessing else {
            return (nil, .agentBusy)
        }
        if let lastUserActivityAt = input.lastUserActivityAt,
           input.now.timeIntervalSince(lastUserActivityAt) < config.userActivityQuietPeriodSeconds {
            return (nil, .activeUserInput)
        }
        if let lastPresentedAt = input.lastPresentedAt,
           input.now.timeIntervalSince(lastPresentedAt) < config.cooldownSeconds {
            return (nil, .cooldown)
        }
        guard !input.signals.isEmpty else {
            return (nil, .noGroundedSignal)
        }

        let eligible = input.signals.filter { signal in
            signal.confidence >= config.confidenceThreshold
                && !input.dismissedTipIDs.contains(signal.id)
        }
        guard let top = eligible.max(by: signalRanksLower) else {
            if input.signals.allSatisfy({ input.dismissedTipIDs.contains($0.id) }) {
                return (nil, .dismissed)
            }
            return (nil, .belowConfidenceThreshold)
        }

        return (top.tip(createdAt: input.now), nil)
    }

    private static func signalRanksLower(_ lhs: AmbientAdvisorSignal, _ rhs: AmbientAdvisorSignal) -> Bool {
        if lhs.confidence != rhs.confidence {
            return lhs.confidence < rhs.confidence
        }
        if lhs.priority != rhs.priority {
            return lhs.priority < rhs.priority
        }
        return lhs.id > rhs.id
    }
}

public enum AmbientAdvisorSignals {
    public static func make(
        contextReadiness: ProjectContextReadiness?,
        diagnosticErrorCount: Int,
        diagnosticWarningCount _: Int,
        activeFilePath: String?
    ) -> [AmbientAdvisorSignal] {
        var signals: [AmbientAdvisorSignal] = []
        if diagnosticErrorCount > 0 {
            signals.append(diagnosticsSignal(errorCount: diagnosticErrorCount, activeFilePath: activeFilePath))
        }
        if let contextReadiness {
            signals.append(contentsOf: contextSignals(from: contextReadiness))
        }
        return signals
    }

    private static func diagnosticsSignal(
        errorCount: Int,
        activeFilePath: String?
    ) -> AmbientAdvisorSignal {
        let fileHint = activeFilePath.map { URL(fileURLWithPath: $0).lastPathComponent }
        let target = fileHint.map { " while \($0) is open" } ?? ""
        let plural = errorCount == 1 ? "" : "s"
        return AmbientAdvisorSignal(
            id: "editor.diagnostics.errors",
            title: "Check blocking diagnostics",
            message: "\(errorCount) error\(plural) are reported\(target). Open Problems before starting the next agent turn.",
            actionTitle: "Open Problems",
            action: .openProblemsPanel,
            source: "Editor diagnostics",
            confidence: 0.95,
            priority: 100
        )
    }

    private static func contextSignals(from readiness: ProjectContextReadiness) -> [AmbientAdvisorSignal] {
        var signals: [AmbientAdvisorSignal] = []
        if readiness.contextDigestDrift.driftCount > 0 || readiness.hasStaleComponents {
            let driftCount = readiness.contextDigestDrift.driftCount
            let staleCount = readiness.staleComponents.count
            let detail = driftCount > 0
                ? "\(driftCount) directory context record\(driftCount == 1 ? "" : "s") drifted"
                : "\(staleCount) context component\(staleCount == 1 ? "" : "s") are stale"
            signals.append(
                AmbientAdvisorSignal(
                    id: "context.readiness.refresh",
                    title: "Refresh project context",
                    message: "\(detail). Review the context workbench before relying on a new agent run.",
                    actionTitle: "Review Context",
                    action: .openContextWorkbench,
                    source: "Project context readiness",
                    confidence: 0.93,
                    priority: 90
                )
            )
        }
        if readiness.hasGaps {
            let promptLibrarianGap = readiness.components
                .first { $0.id == ContextArtifactKind.promptLibrarian.componentId }?
                .gaps
                .first
            signals.append(
                AmbientAdvisorSignal(
                    id: promptLibrarianGap == nil
                        ? "context.readiness.gaps"
                        : "context.prompt_librarian.pending_review",
                    title: promptLibrarianGap == nil ? "Complete project context" : "Review prompt librarian notes",
                    message: promptLibrarianGap ?? readiness.gaps.prefix(2).joined(separator: " "),
                    actionTitle: "Open Context",
                    action: .openContextWorkbench,
                    source: promptLibrarianGap == nil ? "Project context readiness" : "Prompt librarian",
                    confidence: promptLibrarianGap == nil ? 0.9 : 0.92,
                    priority: promptLibrarianGap == nil ? 80 : 85
                )
            )
        }
        return signals
    }
}

public struct AmbientAdvisorEvalCase: Equatable, Sendable {
    public let id: String
    public let input: AmbientAdvisorEvaluationInput
    public let expectedTipID: String?

    public init(id: String, input: AmbientAdvisorEvaluationInput, expectedTipID: String?) {
        self.id = id
        self.input = input
        self.expectedTipID = expectedTipID
    }
}

public struct AmbientAdvisorEvalSummary: Equatable, Sendable {
    public let total: Int
    public let correct: Int
    public let truePositive: Int
    public let falsePositive: Int
    public let falseNegative: Int
    public let wrongTip: Int
    public let precisionAt1: Double
    public let silenceAccuracy: Double
    public let averageLatencyMs: Double
    public let maxLatencyMs: Double
}

public enum AmbientAdvisorOfflineEvaluator {
    public static func evaluate(
        cases: [AmbientAdvisorEvalCase],
        config: AmbientAdvisorConfig = .default
    ) -> AmbientAdvisorEvalSummary {
        var correct = 0
        var truePositive = 0
        var falsePositive = 0
        var falseNegative = 0
        var wrongTip = 0
        var noTipCases = 0
        var correctNoTipCases = 0
        var latencies: [Double] = []

        for evalCase in cases {
            let result = AmbientAdvisorEvaluator.evaluate(evalCase.input, config: config)
            latencies.append(result.latencyMs)
            let predicted = result.tip?.id
            if evalCase.expectedTipID == nil {
                noTipCases += 1
                if predicted == nil {
                    correct += 1
                    correctNoTipCases += 1
                } else {
                    falsePositive += 1
                }
                continue
            }
            guard let expected = evalCase.expectedTipID else { continue }
            if predicted == expected {
                correct += 1
                truePositive += 1
            } else if predicted == nil {
                falseNegative += 1
            } else {
                wrongTip += 1
            }
        }

        let predictedPositive = truePositive + falsePositive + wrongTip
        let precision = predictedPositive == 0 ? 1 : Double(truePositive) / Double(predictedPositive)
        let silenceAccuracy = noTipCases == 0 ? 1 : Double(correctNoTipCases) / Double(noTipCases)
        let latencyTotal = latencies.reduce(0, +)
        return AmbientAdvisorEvalSummary(
            total: cases.count,
            correct: correct,
            truePositive: truePositive,
            falsePositive: falsePositive,
            falseNegative: falseNegative,
            wrongTip: wrongTip,
            precisionAt1: precision,
            silenceAccuracy: silenceAccuracy,
            averageLatencyMs: latencies.isEmpty ? 0 : latencyTotal / Double(latencies.count),
            maxLatencyMs: latencies.max() ?? 0
        )
    }
}

public struct AmbientAdvisorMetricsSnapshot: Codable, Equatable, Sendable {
    public var shownCount: Int
    public var acceptedCount: Int
    public var dismissedCount: Int
    public var manualDisableCount: Int

    public init(
        shownCount: Int = 0,
        acceptedCount: Int = 0,
        dismissedCount: Int = 0,
        manualDisableCount: Int = 0
    ) {
        self.shownCount = shownCount
        self.acceptedCount = acceptedCount
        self.dismissedCount = dismissedCount
        self.manualDisableCount = manualDisableCount
    }

    public var acceptRate: Double {
        guard shownCount > 0 else { return 0 }
        return Double(acceptedCount) / Double(shownCount)
    }

    public var dismissRate: Double {
        guard shownCount > 0 else { return 0 }
        return Double(dismissedCount) / Double(shownCount)
    }

    public var manualDisableRate: Double {
        guard shownCount > 0 else { return 0 }
        return Double(manualDisableCount) / Double(shownCount)
    }
}

private extension Duration {
    var milliseconds: Double {
        let components = self.components
        return Double(components.seconds) * 1_000
            + Double(components.attoseconds) / 1_000_000_000_000_000
    }
}
