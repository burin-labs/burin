import XCTest
@testable import BurinCore

final class DayPlanReminderTests: XCTestCase {

    private func sampleItem(
        id: String = "s1",
        root: String = "/Users/dev/projects/burin-code",
        risk: DayPlanRiskClass = .medium,
        cost: DayPlanCostClass = .standard,
        status: DayPlanStepStatus = .pending,
        deps: [String] = [],
        files: [String] = [],
        summary: String = "Do the thing"
    ) -> DayPlanItem {
        DayPlanItem(
            id: id,
            root: URL(fileURLWithPath: root, isDirectory: true),
            fileScope: files,
            riskClass: risk,
            dependencies: deps,
            estimatedCostClass: cost,
            status: status,
            summary: summary
        )
    }

    func test_reminderSpec_uses_session_scoped_dedupe_tagged_compaction_surviving_contract() {
        let plan = DayPlan(objective: "Ship the release", items: [sampleItem()], generatedAt: Date())
        let spec = DayPlanReminder.reminderSpec(plan)
        XCTAssertEqual(spec.tags, ["day_plan"])
        XCTAssertEqual(spec.dedupeKey, "day_plan", "status changes must replace, not stack")
        XCTAssertEqual(spec.propagate, .session, "must re-inject each turn for the session")
        XCTAssertTrue(spec.preserveOnCompact, "the plan must survive compaction on long runs")
        XCTAssertNil(spec.ttlTurns, "persists until cleared")
        XCTAssertEqual(spec.roleHint, .ephemeralCache, "volatile plan state must not invalidate the stable provider prefix")
    }

    func test_planArtifact_maps_items_to_harnPlanSteps_with_sidecar_metadata_in_content() {
        let plan = DayPlan(
            objective: "Land live day-plan hand-off",
            items: [
                sampleItem(id: "a", risk: .high, cost: .expensive, status: .completed, summary: "Wire the listener"),
                sampleItem(
                    id: "b",
                    root: "/Users/dev/projects/edge-proxy",
                    deps: ["a"],
                    files: ["gateway.rs"],
                    summary: "Port endpoint"
                )
            ],
            generatedAt: Date()
        )
        guard case let .object(artifact) = DayPlanReminder.planArtifact(plan) else {
            return XCTFail("expected object")
        }
        XCTAssertEqual(artifact["_type"], .string("plan_artifact"))
        XCTAssertEqual(artifact["schema_version"], .string("harn.plan.v1"))
        guard case let .array(steps)? = artifact["steps"] else {
            return XCTFail("expected steps")
        }
        XCTAssertEqual(steps.count, 2)
        guard case let .object(firstStep) = steps[0],
              case let .object(secondStep) = steps[1] else {
            return XCTFail("expected step objects")
        }
        XCTAssertEqual(firstStep["id"], .string("a"))
        XCTAssertEqual(
            firstStep["content"],
            .string("Wire the listener\nSidecar: root: /Users/dev/projects/burin-code; risk: high; cost: expensive")
        )
        XCTAssertEqual(firstStep["status"], .string("completed"))
        XCTAssertEqual(firstStep["priority"], .null)
        XCTAssertNil(firstStep["sidecar"])
        XCTAssertEqual(
            secondStep["content"],
            .string(
                """
                Port endpoint
                Sidecar: root: /Users/dev/projects/edge-proxy; risk: medium; cost: standard; deps: a; files: gateway.rs
                """
            )
        )
        XCTAssertNil(secondStep["sidecar"])

        let body = DayPlanReminder.reminderBody(plan)
        XCTAssertTrue(body.contains(#""schema_version" : "harn.plan.v1""#))
        XCTAssertTrue(body.contains(#""status" : "completed""#))
        XCTAssertTrue(body.contains("Sidecar: root:"))
        XCTAssertTrue(body.contains("edge-proxy"))
        XCTAssertFalse(body.contains(#""sidecar""#))
    }

    func test_reminderBody_handles_empty_plan() {
        let body = DayPlanReminder.reminderBody(DayPlan(objective: "", items: [], generatedAt: Date()))
        XCTAssertTrue(body.contains(#""steps" : ["#))
        XCTAssertTrue(body.contains(#""summary" : """#))
    }

    func test_statusUpdates_extracts_canonical_steps_and_singleStepShorthand() {
        let artifact: ACPValue = .object([
            "steps": .array([
                .object(["id": .string("s1"), "status": .string("completed")]),
                .object(["id": .string("s2"), "status": .string("started")])
            ])
        ])
        XCTAssertEqual(DayPlanReminder.statusUpdates(from: artifact), [
            "s1": .completed,
            "s2": .inProgress
        ])

        let shorthand: ACPValue = .object(["id": .string("s3"), "status": .string("blocked")])
        XCTAssertEqual(DayPlanReminder.statusUpdates(from: shorthand), ["s3": .blocked])
    }
}
