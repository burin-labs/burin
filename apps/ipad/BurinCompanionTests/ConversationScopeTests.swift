import BurinCompanionKit
import Network
import XCTest
@testable import BurinCompanion

final class ConversationScopeTests: XCTestCase {
    @MainActor
    func testConnectionSummaryCannotProjectStaleWorkAsCurrentConnectionState() {
        let session = CompanionSession()
        let host = CompanionSession.Host(name: "Test Mac", endpoint: .hostPort(host: "localhost", port: 1234))
        session.receive(.projects(ProjectList(projects: [ProjectSummary(id: "A", name: "A", isBusy: false)], selectedID: "A")), host: host)
        session.transcript = TranscriptSnapshot(projectID: "A", conversationTitle: "A", isRunning: true, entries: [], status: "Preparing modules")
        session.link = .reconnecting("Test Mac")
        XCTAssertEqual(session.connectionSummary, session.link.status)
        session.link = .failed("Connection lost")
        XCTAssertEqual(session.connectionSummary, "Connection lost")
        session.link = .connected(host: "Test Mac", workspace: "A")
        XCTAssertEqual(session.connectionSummary, "Preparing modules")
        session.transcript.isRunning = false
        XCTAssertEqual(session.connectionSummary, String(localized: "Ready"))
    }

    @MainActor
    func testSwitchingProjectsClearsConversationAndRejectsAllLateConversationFrames() throws {
        let session = CompanionSession()
        let host = CompanionSession.Host(name: "Test Mac", endpoint: .hostPort(host: "localhost", port: 1234))
        let projects = ["A", "B"].map { ProjectSummary(id: $0, name: $0, isBusy: false) }
        session.receive(.projects(ProjectList(projects: projects, selectedID: "A")), host: host)
        let transcriptA = TranscriptSnapshot(projectID: "A", conversationTitle: "A", isRunning: true, entries: [])
        let questionA = Question(projectID: "A", id: "a", text: "A?", options: [])
        session.receive(.transcript(transcriptA), host: host)
        session.receive(.question(questionA), host: host)
        XCTAssertEqual(session.transcript, transcriptA)
        XCTAssertEqual(session.question, questionA)

        session.selectProject("B")
        XCTAssertFalse(session.transcript.isRunning)
        XCTAssertNil(session.question)
        let transcriptB = TranscriptSnapshot(projectID: "B", conversationTitle: "B", isRunning: false, entries: [])
        let questionB = Question(projectID: "B", id: "b", text: "B?", options: [])
        session.receive(.transcript(transcriptB), host: host)
        session.receive(.question(questionB), host: host)
        for stale in [CompanionMessage.transcript(transcriptA), .question(questionA), .questionCleared(QuestionCleared(projectID: "A"))] {
            // Decode the wire frame before entering the real receive path.
            session.receive(try CompanionMessage.decode(stale.encoded()), host: host)
            XCTAssertEqual(session.transcript, transcriptB)
            XCTAssertEqual(session.question, questionB)
        }
        session.receive(.questionCleared(QuestionCleared(projectID: "B")), host: host)
        XCTAssertNil(session.question)
    }

    @MainActor
    func testMacSelectedProjectClearsThePreviousConversationBeforeItsSnapshotArrives() {
        let session = CompanionSession()
        let host = CompanionSession.Host(name: "Test Mac", endpoint: .hostPort(host: "localhost", port: 1234))
        let projects = ["A", "B"].map { ProjectSummary(id: $0, name: $0, isBusy: false) }
        session.receive(.projects(ProjectList(projects: projects, selectedID: "A")), host: host)
        session.receive(.transcript(TranscriptSnapshot(projectID: "A", conversationTitle: "A", isRunning: true, entries: [])), host: host)
        session.receive(.question(Question(projectID: "A", id: "a", text: "A?", options: [])), host: host)
        session.receive(.projects(ProjectList(projects: projects, selectedID: "B")), host: host)
        XCTAssertEqual(session.transcript.projectID, "B")
        XCTAssertFalse(session.transcript.isRunning)
        XCTAssertNil(session.question)
    }
}
