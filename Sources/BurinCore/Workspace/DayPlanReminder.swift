//
//  DayPlanReminder.swift
//  BurinCore
//
//  Maps a composed `DayPlan` onto Harn's canonical
//  `harn.plan.v1` artifact shape and reminder primitive so the active plan
//  rides along every turn of a long agent run without losing the plan after a
//  few iterations.
//

import Foundation

/// Bridges `DayPlan` -> `PlanArtifact` -> `ReminderSpec`. Pure + standalone so
/// it unit-tests without the IDE; the BurinApp hand-off observer
/// (`.handDayPlanToAgent`) builds the spec from this and passes it to
/// `ConversationManager.runAgentLoop(preSessionReminders:)`.
public enum DayPlanReminder {

    /// Tag + dedupe key the plan reminder is filed under. A second plan with
    /// this key replaces the first instead of stacking.
    public static let tag = "day_plan"

    /// Build the Harn-owned plan artifact shape. `riskClass` and
    /// `estimatedCostClass` stay in the step content's sidecar line; `priority`
    /// remains nil so it can keep its native scheduling semantics.
    public static func planArtifact(_ plan: DayPlan) -> ACPValue {
        .object([
            "_type": .string("plan_artifact"),
            "schema_version": .string("harn.plan.v1"),
            "id": .string(tag),
            "tool": .string("day_plan"),
            "title": .string("Active day plan"),
            "summary": .string(plan.objective.trimmingCharacters(in: .whitespacesAndNewlines)),
            "steps": .array(plan.items.map(planStep)),
            "assumptions": .array([]),
            "open_questions": .array([]),
            "verification_commands": .array([]),
            "approval": .object(["state": .string("unrequested")])
        ])
    }

    /// Render the plan artifact as JSON. This is the body the model sees each
    /// turn through `transcript.inject_reminder`, so no separate markdown
    /// parser or language-specific tagging is needed.
    public static func reminderBody(_ plan: DayPlan) -> String {
        let json = planArtifactJSON(plan)
        return """
        Active day plan. Use this harn.plan.v1 PlanArtifact as the current execution checklist.

        \(json)
        """
    }

    /// Build the session-scoped, dedupe-tagged, compaction-surviving reminder
    /// that carries the plan into the agent loop turn after turn.
    public static func reminderSpec(_ plan: DayPlan) -> ReminderSpec {
        ReminderSpec(
            contentOrigin: .host,
            id: tag,
            body: reminderBody(plan),
            tags: [tag],
            dedupeKey: tag,
            ttlTurns: nil,
            preserveOnCompact: true,
            propagate: .session,
            roleHint: .ephemeralCache
        )
    }

    /// Extract `{id,status}` updates from an emitted plan payload. Accepts the
    /// canonical `steps` array, first-order aliases (`plan` / `tasks`), and the
    /// single-step shorthand `emit_plan({id, status})` used by lightweight
    /// status updates.
    public static func statusUpdates(from value: ACPValue) -> [String: DayPlanStepStatus] {
        var updates: [String: DayPlanStepStatus] = [:]
        collectStatusUpdates(from: value, into: &updates)
        return updates
    }

    private static func planStep(_ item: DayPlanItem) -> ACPValue {
        .object([
            "id": .string(item.id),
            "content": .string(stepContent(item)),
            "status": .string(item.status.rawValue),
            "priority": .null
        ])
    }

    private static func stepContent(_ item: DayPlanItem) -> String {
        let summary = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = [summary.isEmpty ? "(untitled)" : summary]
        var annotations = [
            "root: \(item.root.path)",
            "risk: \(item.riskClass.rawValue)",
            "cost: \(item.estimatedCostClass.rawValue)"
        ]
        if !item.dependencies.isEmpty {
            annotations.append("deps: \(item.dependencies.joined(separator: ", "))")
        }
        if !item.fileScope.isEmpty {
            annotations.append("files: \(item.fileScope.joined(separator: ", "))")
        }
        lines.append("Sidecar: \(annotations.joined(separator: "; "))")
        return lines.joined(separator: "\n")
    }

    private static func planArtifactJSON(_ plan: DayPlan) -> String {
        guard let object = planArtifact(plan).jsonObject,
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys]
              ),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"_type":"plan_artifact","schema_version":"harn.plan.v1","steps":[]}"#
        }
        return text
    }

    private static func collectStatusUpdates(
        from value: ACPValue,
        into updates: inout [String: DayPlanStepStatus]
    ) {
        switch value {
        case .array(let items):
            for item in items {
                collectStatusUpdates(from: item, into: &updates)
            }
        case .object(let object):
            collectSingleStatusUpdate(from: object, into: &updates)
            for key in ["steps", "plan", "tasks"] {
                if let nested = object[key] {
                    collectStatusUpdates(from: nested, into: &updates)
                }
            }
        default:
            return
        }
    }

    private static func collectSingleStatusUpdate(
        from object: [String: ACPValue],
        into updates: inout [String: DayPlanStepStatus]
    ) {
        guard let id = object["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty,
              let rawStatus = object["status"]?.stringValue
        else {
            return
        }
        updates[id] = DayPlanStepStatus.tolerant(rawStatus)
    }
}
