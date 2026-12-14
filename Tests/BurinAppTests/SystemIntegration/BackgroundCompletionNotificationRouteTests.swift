import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class BackgroundCompletionNotificationRouteTests: XCTestCase {
    func testCompletionClickTargetsTheRecordedRunAmongTwoSessions() {
        let first = entry(path: "/tmp/one/run.json", project: "/tmp/one")
        let second = entry(path: "/tmp/two/run.json", project: "/tmp/two")
        let info = [
            "workflow_notification_id": second.id.uuidString,
            "session_id": second.id.uuidString,
            "project_root": second.projectRoot
        ]

        let action = BackgroundCompletionNotificationRoute.action(
            userInfo: info,
            entries: [first, second],
            sessionIDFromRunRecord: { path, project in
                XCTAssertEqual(path, "/tmp/two/run.json")
                XCTAssertEqual(project, "/tmp/two")
                return "canonical-second"
            }
        )

        XCTAssertEqual(action, .openCanonicalSession(id: "canonical-second", projectPath: "/tmp/two"))
        XCTAssertEqual(action?.requestedProjectPath, "/tmp/two")
    }

    func testMismatchedOrMissingRunNeverOpensAnotherConversation() {
        let first = entry(path: "/tmp/one/run.json", project: "/tmp/one")
        let second = entry(path: nil, project: "/tmp/two")
        let info = [
            "workflow_notification_id": second.id.uuidString,
            "session_id": second.id.uuidString,
            "project_root": second.projectRoot
        ]
        let resolve: (String, String) -> String? = { _, _ in
            XCTFail("A missing run record must not be inspected")
            return "canonical-first"
        }

        XCTAssertNil(BackgroundCompletionNotificationRoute.action(
            userInfo: info,
            entries: [first, second],
            sessionIDFromRunRecord: resolve
        ))
        XCTAssertNil(BackgroundCompletionNotificationRoute.action(
            userInfo: info.merging(["project_root": "/tmp/one"]) { _, new in new },
            entries: [first, second],
            sessionIDFromRunRecord: resolve
        ))
        XCTAssertNil(BackgroundCompletionNotificationRoute.action(
            userInfo: ["workflow_notification_id": first.id.uuidString],
            entries: [first, second],
            sessionIDFromRunRecord: resolve
        ))
    }

    func testFailedCompletionCanOpenItsPersistedRun() {
        let failed = entry(path: "/tmp/failed/run.json", project: "/tmp/failed", state: .failed)
        let info = [
            "workflow_notification_id": failed.id.uuidString,
            "session_id": failed.id.uuidString,
            "project_root": failed.projectRoot
        ]

        XCTAssertEqual(
            BackgroundCompletionNotificationRoute.action(
                userInfo: info,
                entries: [failed],
                sessionIDFromRunRecord: { _, _ in "canonical-failed" }
            ),
            .openCanonicalSession(id: "canonical-failed", projectPath: "/tmp/failed")
        )
    }

    func testPersonaScopedRunOpensTheParentWorkspaceConversation() {
        let workspace = "/tmp/repo"
        let executionScope = "/tmp/repo/packages/auth"
        let runRecord = "\(executionScope)/run.json"
        let persona = entry(path: runRecord, project: workspace)
        let info = [
            "workflow_notification_id": persona.id.uuidString,
            "session_id": persona.id.uuidString,
            "project_root": workspace
        ]

        let action = BackgroundCompletionNotificationRoute.action(
            userInfo: info,
            entries: [persona],
            sessionIDFromRunRecord: { path, project in
                XCTAssertEqual(path, runRecord)
                XCTAssertEqual(project, workspace)
                return "canonical-persona"
            }
        )
        XCTAssertEqual(action, .openCanonicalSession(id: "canonical-persona", projectPath: workspace))

        let conversation = SavedConversation(history: SavedConversationHistory(
            source: .harnProjection,
            harnSessionId: "canonical-persona",
            workspaceRoot: workspace
        ))
        XCTAssertEqual(BackgroundCompletionNotificationRoute.conversationID(
            for: "canonical-persona",
            projectRoot: action?.requestedProjectPath ?? "",
            in: [conversation]
        ), conversation.id)
    }

    func testCanonicalSessionMapsToTheExactConversation() {
        let first = SavedConversation(history: SavedConversationHistory(
            source: .harnProjection,
            harnSessionId: "canonical-first",
            workspaceRoot: "/tmp/one"
        ))
        let second = SavedConversation(history: SavedConversationHistory(
            source: .harnProjection,
            harnSessionId: "canonical-second",
            workspaceRoot: "/tmp/two"
        ))

        XCTAssertEqual(
            BackgroundCompletionNotificationRoute.conversationID(
                for: "canonical-second",
                projectRoot: "/tmp/two",
                in: [first, second]
            ),
            second.id
        )
        XCTAssertNil(BackgroundCompletionNotificationRoute.conversationID(
            for: "missing",
            projectRoot: "/tmp/two",
            in: [first, second]
        ))
        XCTAssertNil(BackgroundCompletionNotificationRoute.conversationID(
            for: "canonical-second",
            projectRoot: "/tmp/one",
            in: [first, second]
        ))
    }

    private func entry(
        path: String?, project: String, state: HarnSessionState = .finished
    ) -> HarnSessionEntry {
        HarnSessionEntry(
            kind: .agentLoop,
            label: "Agent run",
            projectRoot: project,
            state: state,
            runRecordPath: path
        )
    }
}
