import BurinCore
import Foundation
import XCTest
@testable import BurinApp

@MainActor
final class MergeCaptainSupervisionContractTests: XCTestCase {
    func testSupervisionEnvelopeDecodesTypedLifecycleWithoutDictionaryBridge() throws {
        let envelope = try JSONDecoder().decode(
            MergeCaptainSupervisionEnvelope.self,
            from: Self.supervisionEnvelope(state: "failed")
        )

        XCTAssertEqual(envelope.schemaVersion, 1)
        XCTAssertEqual(envelope.persona, "merge_captain")
        XCTAssertEqual(envelope.lifecycle.state, .failed)
        XCTAssertEqual(MergeCaptainLifecycle(envelope: envelope.lifecycle).state, .failed)
    }

    func testSupervisionEnvelopeRejectsWrongSchemaVersion() throws {
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                MergeCaptainSupervisionEnvelope.self,
                from: Self.supervisionEnvelope(schemaVersion: 2)
            )
        )
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                MergeCaptainSupervisionEnvelope.self,
                from: Self.supervisionEnvelope(prCount: 1)
            )
        )
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                MergeCaptainSupervisionEnvelope.self,
                from: Self.supervisionEnvelope(byStateJSON: "{\"idle\": 1}")
            )
        )
    }

    func testLifecycleActionEnvelopeRejectsCrossedProtocolFields() throws {
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                MergeCaptainLifecycleActionEnvelope.self,
                from: Self.lifecycleEnvelope(action: "resume", persona: "other")
            )
        )
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                MergeCaptainLifecycleActionEnvelope.self,
                from: Self.lifecycleEnvelope(action: "restart")
            )
        )
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                MergeCaptainLifecycleActionEnvelope.self,
                from: Self.lifecycleEnvelope(action: "pause", state: "running")
            )
        )
    }

    func testSupervisionEnvelopeRejectsCrossedDerivedProjections() throws {
        let projections = [
            (
                "pendingApprovalsJSON",
                """
                [{"kind":"other","kind_label":"Approval","repo":"example-org/example-repo",\
                "pr_number":1,"pr_title":"Crossed","approval_state":"needs_human",\
                "classification_state":"blocked","classification_action":"wait",\
                "classification_reason":"crossed"}]
                """
            ),
            (
                "repairWorkersJSON",
                """
                [{"repo":"example-org/example-repo","pr_number":1,"pr_title":"Crossed",\
                "bundle_kind":null,"status":null,"approval_state":null,"blocking_actions":[],\
                "validation_errors":[],"output_summary":null}]
                """
            ),
            (
                "receiptsJSON",
                """
                [{"repo":"example-org/example-repo","pr_number":1,"pr_title":"Crossed",\
                "final_outcome":"merged","classification_state":"queued",\
                "classification_action":"wait","observed_at_ms":1}]
                """
            )
        ]
        for (key, value) in projections {
            var fields = Self.emptyProjectionFields
            fields[key] = value
            XCTAssertThrowsError(
                try JSONDecoder().decode(
                    MergeCaptainSupervisionEnvelope.self,
                    from: Self.supervisionEnvelope(projections: fields)
                ),
                "Expected crossed \(key) to fail"
            )
        }
    }

    func testLifecycleStoreConsumesTypedActionEnvelope() async throws {
        let store = MergeCaptainSupervisionStore(
            projectRoot: { nil },
            invoker: StubMergeCaptainPipelineInvoker(data: Self.lifecycleEnvelope(action: "pause"))
        )

        await store.pause()

        XCTAssertEqual(store.lifecycle?.state, .paused)
        XCTAssertNil(store.lastError)
    }

    func testLifecycleStoreRejectsResponseForDifferentRequestedAction() async throws {
        let store = MergeCaptainSupervisionStore(
            projectRoot: { nil },
            invoker: StubMergeCaptainPipelineInvoker(
                data: Self.lifecycleEnvelope(action: "resume", state: "running")
            )
        )

        await store.pause()

        XCTAssertNil(store.lifecycle)
        XCTAssertNotNil(store.lastError)
    }

    private static let emptyProjectionFields = [
        "pendingApprovalsJSON": "[]",
        "repairWorkersJSON": "[]",
        "receiptsJSON": "[]"
    ]

    private static func supervisionEnvelope(
        schemaVersion: Int = 1,
        state: String = "idle",
        prCount: Int = 0,
        byStateJSON: String = "{}",
        projections: [String: String] = emptyProjectionFields
    ) -> Data {
        Data(
            """
            {
              "schema_version": \(schemaVersion),
              "persona": "merge_captain",
              "lifecycle": \(lifecycleJSON(state: state)),
              "sweep": {
                "_type": "merge_sweep_summary",
                "version": 1,
                "persona": "merge_captain",
                "sweep_id": "contract-test",
                "started_at": 1,
                "finished_at": 2,
                "pr_count": \(prCount),
                "by_state": \(byStateJSON),
                "by_action": {},
                "by_repo": {},
                "receipts": []
              },
              "pending_approvals": \(projections["pendingApprovalsJSON"] ?? "[]"),
              "repair_workers": \(projections["repairWorkersJSON"] ?? "[]"),
              "receipts": \(projections["receiptsJSON"] ?? "[]")
            }
            """.utf8
        )
    }

    private static func lifecycleEnvelope(
        action: String,
        persona: String = "merge_captain",
        state: String = "paused"
    ) -> Data {
        Data(
            """
            {
              "schema_version": 1,
              "persona": "\(persona)",
              "action": "\(action)",
              "lifecycle": \(lifecycleJSON(state: state))
            }
            """.utf8
        )
    }

    private static func lifecycleJSON(state: String) -> String {
        """
        {
          "state": "\(state)",
          "last_run": null,
          "next_scheduled_run": null,
          "queued_events": 0,
          "disabled_events": 0,
          "active_lease_id": null,
          "last_error": null,
          "remaining_today_usd": 12.0,
          "exhausted": false
        }
        """
    }
}

private struct StubMergeCaptainPipelineInvoker: MergeCaptainPipelineInvoker {
    let data: Data

    func invoke(
        action _: String,
        projectRoot _: String?
    ) async -> Result<Data, HarnPipelineInvocationError> {
        .success(data)
    }
}
