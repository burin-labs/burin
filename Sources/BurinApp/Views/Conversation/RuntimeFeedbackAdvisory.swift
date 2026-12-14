//
//  RuntimeFeedbackAdvisory.swift
//  burin
//
//  IDE parity for the TUI's pace-cut-rule chip + runtime_feedback advisory
//  styling (mirrors the TUI's smart-timeout / pace-cut-rule work). The data
//  rides Harn's `feedbackInjected` agent event. Burin maps Harn's typed
//  `feedbackKind` onto a typed advisory so the conversation
//  renders a distinct icon/tint per kind instead of a generic warning, and so
//  the header can show a live pace chip. Legacy string classification remains
//  only as a compatibility fallback for warning paths that are not typed agent
//  events.
//

import BurinHostCoreBindings
import SwiftUI
import BurinCore

/// A runtime-feedback advisory the agent loop injected mid-turn. Burin maps
/// Harn's `feedbackInjected` kinds onto this closed set so the UI can render a
/// consistent icon/tint and drive the header pace chip.
enum RuntimeFeedbackAdvisoryKind: Equatable {
    /// Pace cut rule (smart-timeout) checking in: the loop is watching the
    /// remaining budget and nudging the model to converge.
    case paceCheck
    /// Decisive-write nudge: a turn ended narrating without authoring the
    /// required workspace write, so the loop pushed the model to act.
    case decisiveWrite
    /// Required-tool nudge: the task expects a specific tool the model has not
    /// yet reached for.
    case requiredToolNudge
    /// Deterministic loop/thrash detection tripped while the runtime lets the
    /// run continue.
    case loopStuck
    /// A stuck-repair detector moved the hard tail onto the configured stronger
    /// model while preserving the current transcript.
    case stuckEscalation
    /// A stuck-repair detector stopped the run with a calibrated handoff instead
    /// of spinning or declaring false success.
    case stuckHandoff
    /// Agent budget circuit breaker / budget exhausted: the run hit a spend or
    /// iteration ceiling the runtime guards.
    case budgetGuard
    /// Daemon watchdog tripped: a background agent stopped making progress and
    /// the watchdog flagged it.
    case watchdogTripped

    /// True when this advisory is a Harn reliability primitive (loop/thrash,
    /// budget guard, watchdog) rather than a mid-turn feedback nudge. Reliability
    /// advisories render through `ReliabilityAdvisoryView`; nudges render through
    /// `RuntimeFeedbackAdvisoryView`.
    var isReliabilityPrimitive: Bool {
        switch self {
        case .paceCheck, .decisiveWrite, .requiredToolNudge:
            return false
        case .loopStuck, .stuckEscalation, .stuckHandoff, .budgetGuard, .watchdogTripped:
            return true
        }
    }

    /// Classify a surfaced reliability banner (loop-stuck, budget guard,
    /// watchdog) into a typed kind, or `nil` when the banner is not a recognized
    /// reliability primitive. These banners come straight off Harn agent events
    /// (`loop_stuck`, `budget_circuit_breaker`, `budget_exhausted`,
    /// `daemon_watchdog_tripped`) via `HarnAgentEventParams.bannerMessage`, which
    /// prefixes the human title ("Agent loop appears stuck", "Stuck repair
    /// handoff", "Agent budget exhausted", …). We key on those stable title
    /// phrases. Surfacing these as
    /// typed, dismissible advisories — rather than an undifferentiated red
    /// "Warning:" — is the IDE editorial layer over the runtime guards. The
    /// classification never acts; it only labels.
    static func classifyReliability(banner: String) -> RuntimeFeedbackAdvisoryKind? {
        let lowered = banner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered.hasPrefix("stuck repair escalated") {
            return .stuckEscalation
        }
        if lowered.hasPrefix("stuck repair handoff") {
            return .stuckHandoff
        }
        if lowered.hasPrefix("agent loop appears stuck") || lowered.hasPrefix("loop_stuck") {
            return .loopStuck
        }
        if lowered.hasPrefix("agent budget circuit breaker")
            || lowered.hasPrefix("agent budget exhausted")
            || lowered.hasPrefix("budget_circuit_breaker")
            || lowered.hasPrefix("budget_exhausted") {
            return .budgetGuard
        }
        if lowered.hasPrefix("agent watchdog tripped") || lowered.hasPrefix("daemon_watchdog") {
            return .watchdogTripped
        }
        return nil
    }

    /// Classify a typed Harn agent event without inspecting rendered prose.
    /// This is the primary path for live `_harn/agentEvent` notifications.
    static func classify(event: HarnAgentEventParams) -> RuntimeFeedbackAdvisoryKind? {
        switch event.kind {
        case .feedbackInjected:
            return classify(feedbackKind: event.feedbackKind)
        case .loopStuck:
            let action = event.action?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if action == "escalate" || action == "escalated" {
                return .stuckEscalation
            }
            if action == "handoff" || action == "handoff_requested" || event.terminal {
                return .stuckHandoff
            }
            return .loopStuck
        case .budgetCircuitBreaker, .budgetExhausted:
            return .budgetGuard
        case .daemonWatchdogTripped:
            return .watchdogTripped
        default:
            return nil
        }
    }

    /// Classify the semantic Harn feedback kind. Keep this exact-token based:
    /// new Harn feedback kinds should be added deliberately instead of being
    /// captured by broad substring matches.
    static func classify(feedbackKind: String?) -> RuntimeFeedbackAdvisoryKind? {
        guard let normalized = feedbackKind?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !normalized.isEmpty
        else {
            return nil
        }
        switch normalized {
        case "pace_check":
            return .paceCheck
        case "decisive_write", "decisive_write_required":
            return .decisiveWrite
        case "required_tool_nudge":
            return .requiredToolNudge
        default:
            return nil
        }
    }

    var iconName: String {
        switch self {
        case .paceCheck:
            return "speedometer"
        case .decisiveWrite:
            return "pencil.and.scribble"
        case .requiredToolNudge:
            return "wrench.and.screwdriver"
        case .loopStuck:
            return "arrow.triangle.2.circlepath"
        case .stuckEscalation:
            return "arrow.up.forward.circle"
        case .stuckHandoff:
            return "hand.raised"
        case .budgetGuard:
            return "gauge.with.dots.needle.0percent"
        case .watchdogTripped:
            return "exclamationmark.triangle"
        }
    }

    var tint: Color {
        switch self {
        case .paceCheck:
            // Amber — the pace cut rule is actively watching the budget.
            return .orange
        case .decisiveWrite:
            // Violet accent — a course-correction toward action.
            return BurinColors.accent
        case .requiredToolNudge:
            // Informational — a neutral prompt to reach for the expected tool.
            return BurinColors.info
        case .loopStuck:
            // Amber — attention warranted, but advisory, not a hard failure.
            return .orange
        case .stuckEscalation:
            return BurinColors.accent
        case .stuckHandoff:
            return .red
        case .budgetGuard, .watchdogTripped:
            return .red
        }
    }

    var label: String {
        switch self {
        case .paceCheck:
            return String(localized: "Pace check")
        case .decisiveWrite:
            return String(localized: "Decisive write")
        case .requiredToolNudge:
            return String(localized: "Tool nudge")
        case .loopStuck:
            return String(localized: "Loop detected")
        case .stuckEscalation:
            return String(localized: "Stuck escalated")
        case .stuckHandoff:
            return String(localized: "Handoff needed")
        case .budgetGuard:
            return String(localized: "Budget guard")
        case .watchdogTripped:
            return String(localized: "Watchdog")
        }
    }

}

/// Inline advisory bubble for a runtime-feedback injection. Renders a tinted,
/// icon-led note distinct from the plain "Warning:" assistant text so users can
/// tell a pace/decisive-write/tool nudge apart at a glance.
struct RuntimeFeedbackAdvisoryView: View {
    let kind: RuntimeFeedbackAdvisoryKind
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: kind.iconName)
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundColor(kind.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.label)
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(kind.tint)
                Text(text)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(kind.tint.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(kind.tint.opacity(0.25), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.label) advisory: \(text)")
    }
}

/// Inline advisory bubble for a Harn reliability primitive (deterministic
/// loop/thrash detection, budget circuit breaker, daemon watchdog). Distinct
/// from the runtime-feedback nudge bubble and from the plain "Warning:" text so
/// a user can tell a reliability event apart at a glance. The trailing note
/// makes the runtime contract explicit for advisory, escalation, and terminal
/// handoff variants.
struct ReliabilityAdvisoryView: View {
    let kind: RuntimeFeedbackAdvisoryKind
    let text: String

    private var guidance: String {
        switch kind {
        case .loopStuck:
            return "The runtime flagged a possible loop and is letting it continue. "
                + "Steer it by typing guidance, or stop the run — nothing was killed automatically."
        case .stuckEscalation:
            return "The runtime escalated the stuck repair tail to the configured stronger model."
        case .stuckHandoff:
            return "The run stopped with an honest handoff. "
                + "Escalate, take over, or continue from the current checkout."
        case .budgetGuard:
            return "The run reached a spend or iteration ceiling the runtime guards."
        case .watchdogTripped:
            return "A background agent stopped making progress and the watchdog flagged it."
        case .paceCheck, .decisiveWrite, .requiredToolNudge:
            return ""
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: kind.iconName)
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundColor(kind.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(kind.label)
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(kind.tint)
                if !text.isEmpty {
                    Text(text)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !guidance.isEmpty {
                    Text(guidance)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(kind.tint.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(kind.tint.opacity(0.3), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("AgentMode.ReliabilityAdvisory.\(kind.label)")
        .accessibilityLabel("\(kind.label) advisory: \(text). \(guidance)")
    }
}

/// The last measured model-call speed; live while a call streams.
struct InferenceSpeedChip: View {
    let speed: HarnACPInferenceSpeedUpdateMetaHarn?
    @ObservedObject var detail = StatusLineDetailStore.shared

    var body: some View {
        if detail.detail.shows(.inferenceSpeed), let label = speed?.label {
            Text(label.full)
                .font(.burin(BurinFontSize.caption))
                .monospacedDigit()
                .foregroundColor(.gray.opacity(0.6))
                .help(label.detail)
                .accessibilityIdentifier("AgentMode.InferenceSpeedChip")
                .accessibilityLabel("Model speed \(label.detail)")
        }
    }
}
