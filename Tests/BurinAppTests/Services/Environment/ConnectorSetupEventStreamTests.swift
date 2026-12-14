@testable import BurinApp
import XCTest

final class ConnectorSetupEventStreamTests: XCTestCase {
    func testAcceptsOneMonotonicTerminalLifecycle() throws {
        let stream = ConnectorSetupEventStream(expectedConnector: "google_workspace")

        XCTAssertEqual(
            try stream.accept(line: event(sequence: 1)).get().status,
            .inProgress
        )
        XCTAssertEqual(
            try stream.accept(
                line: event(sequence: 2, stage: "ready", status: "succeeded")
            ).get().status,
            .succeeded
        )
        XCTAssertTrue(stream.hasTerminalEvent)
        XCTAssertEqual(
            try stream.accept(line: event(sequence: 3)).failure,
            .eventAfterTerminal
        )
    }

    func testRejectsWrongConnectorSequenceAndMalformedTerminalFields() throws {
        XCTAssertEqual(
            try ConnectorSetupEventStream(expectedConnector: "duffel")
                .accept(line: event(sequence: 1)).failure,
            .wrongConnector
        )

        let sequence = ConnectorSetupEventStream(expectedConnector: "google_workspace")
        XCTAssertNotNil(try? sequence.accept(line: try event(sequence: 2)).get())
        XCTAssertEqual(try sequence.accept(line: event(sequence: 2)).failure, .invalidSequence)

        XCTAssertEqual(
            try ConnectorSetupEventStream(expectedConnector: "google_workspace")
                .accept(line: event(sequence: 1, stage: "ready", status: "in_progress")).failure,
            .invalidTerminalEvent
        )
        XCTAssertEqual(
            try ConnectorSetupEventStream(expectedConnector: "google_workspace")
                .accept(line: event(sequence: 1, stage: "ready", status: "failed")).failure,
            .invalidTerminalEvent
        )
    }

    func testAcceptsActionableTerminalFailure() throws {
        let failure = try ConnectorSetupEventStream(expectedConnector: "google_workspace")
            .accept(
                line: event(
                    sequence: 1,
                    status: "failed",
                    recovery: "Try sign-in again."
                )
            )
            .get()

        XCTAssertEqual(failure.status, .failed)
        XCTAssertEqual(failure.recovery, "Try sign-in again.")
    }

    func testRejectsOversizedOrUnsafeProductCopyBeforePresentation() throws {
        let copy = String(repeating: "x", count: 2049)
        XCTAssertEqual(
            try ConnectorSetupEventStream(expectedConnector: "google_workspace")
                .accept(line: event(sequence: 1, message: copy)).failure,
            .oversizedCopy
        )
        XCTAssertEqual(
            try ConnectorSetupEventStream(expectedConnector: "google_workspace")
                .accept(line: event(sequence: 1, message: "Open browser.\nFake success")).failure,
            .unsafeCopy
        )
    }

    private func event(
        sequence: Int,
        stage: String = "waiting_for_user",
        status: String = "in_progress",
        message: String = "Finish sign-in in your browser.",
        recovery: String? = nil
    ) throws -> String {
        let terminalFailure = ["failed", "cancelled", "timed_out"].contains(status)
        let payload: [String: Any?] = [
            "schema": "harn.connector_setup.event.v1",
            "sequence": sequence,
            "connector": "google_workspace",
            "stage": stage,
            "status": status,
            "interaction": stage == "waiting_for_user" ? "browser" : "none",
            "message": message,
            "error_code": terminalFailure ? "unknown" : nil,
            "recovery": terminalFailure ? recovery : nil
        ]
        let data = try JSONSerialization.data(withJSONObject: payload.compactMapValues { $0 })
        let object = try JSONSerialization.jsonObject(with: data)
        let envelope: [String: Any?] = [
            "schemaVersion": 1,
            "ok": true,
            "data": object,
            "error": nil,
            "warnings": []
        ]
        let encoded = try JSONSerialization.data(withJSONObject: envelope.compactMapValues { $0 })
        guard let result = String(data: encoded, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return result
    }
}

private extension Result {
    var failure: Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}
