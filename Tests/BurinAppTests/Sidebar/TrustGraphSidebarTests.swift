import XCTest
@testable import BurinApp

final class TrustGraphSidebarTests: XCTestCase {
    func testDecodeAndFilterPredicateCoversEveryTierAndOutcome() throws {
        let records = try TrustRecordSummary.decode(from: Self.allTiersAndOutcomesJSON)

        XCTAssertEqual(records.count, 8)
        XCTAssertEqual(Set(records.map(\.autonomyTier)), Set(TrustRecordSummary.AutonomyTier.allCases))
        XCTAssertEqual(Set(records.map(\.outcome)), Set(TrustRecordSummary.Outcome.allCases))

        let filtered = records.filter {
            $0.matches(
                selectedTiers: [.shadow, .actWithApproval],
                selectedOutcomes: [.success, .denied]
            )
        }

        XCTAssertEqual(Set(filtered.map(\.id)), Set(["tier-shadow", "tier-approval", "outcome-denied"]))
        XCTAssertTrue(records.allSatisfy {
            $0.matches(selectedTiers: [], selectedOutcomes: [])
        })
    }

    // MARK: - Fixtures

    private static let allTiersAndOutcomesJSON = """
    [
      {
        "schema": "opentrustgraph/v0",
        "record_id": "tier-shadow",
        "agent": "planner",
        "action": "trust.shadow",
        "approver": null,
        "outcome": "success",
        "trace_id": "trace-1",
        "autonomy_tier": "shadow",
        "timestamp": "2026-04-19T18:00:00Z",
        "cost_usd": null,
        "metadata": {}
      },
      {
        "schema": "opentrustgraph/v0",
        "record_id": "tier-suggest",
        "agent": "planner",
        "action": "trust.suggest",
        "approver": null,
        "outcome": "failure",
        "trace_id": "trace-1",
        "autonomy_tier": "suggest",
        "timestamp": "2026-04-19T18:01:00Z",
        "cost_usd": null,
        "metadata": {}
      },
      {
        "schema": "opentrustgraph/v0",
        "record_id": "tier-approval",
        "agent": "planner",
        "action": "trust.approval",
        "approver": "operator",
        "outcome": "denied",
        "trace_id": "trace-2",
        "autonomy_tier": "act_with_approval",
        "timestamp": "2026-04-19T18:02:00Z",
        "cost_usd": 0.12,
        "metadata": {}
      },
      {
        "schema": "opentrustgraph/v0",
        "record_id": "tier-auto",
        "agent": "planner",
        "action": "trust.auto",
        "approver": null,
        "outcome": "timeout",
        "trace_id": "trace-2",
        "autonomy_tier": "act_auto",
        "timestamp": "2026-04-19T18:03:00Z",
        "cost_usd": 0.18,
        "metadata": {}
      },
      {
        "schema": "opentrustgraph/v0",
        "record_id": "outcome-success",
        "agent": "reviewer",
        "action": "outcome.success",
        "approver": null,
        "outcome": "success",
        "trace_id": "trace-3",
        "autonomy_tier": "suggest",
        "timestamp": "2026-04-19T18:04:00Z",
        "cost_usd": null,
        "metadata": {}
      },
      {
        "schema": "opentrustgraph/v0",
        "record_id": "outcome-failure",
        "agent": "reviewer",
        "action": "outcome.failure",
        "approver": null,
        "outcome": "failure",
        "trace_id": "trace-3",
        "autonomy_tier": "act_auto",
        "timestamp": "2026-04-19T18:05:00Z",
        "cost_usd": null,
        "metadata": {}
      },
      {
        "schema": "opentrustgraph/v0",
        "record_id": "outcome-denied",
        "agent": "reviewer",
        "action": "outcome.denied",
        "approver": null,
        "outcome": "denied",
        "trace_id": "trace-4",
        "autonomy_tier": "shadow",
        "timestamp": "2026-04-19T18:06:00Z",
        "cost_usd": null,
        "metadata": {}
      },
      {
        "schema": "opentrustgraph/v0",
        "record_id": "outcome-timeout",
        "agent": "reviewer",
        "action": "outcome.timeout",
        "approver": null,
        "outcome": "timeout",
        "trace_id": "trace-4",
        "autonomy_tier": "act_with_approval",
        "timestamp": "2026-04-19T18:07:00Z",
        "cost_usd": null,
        "metadata": {}
      }
    ]
    """
}
