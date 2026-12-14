import Foundation
import XCTest
@testable import BurinCore

final class ACPStdioClientTests: XCTestCase {
    private func makeClient(script: String) throws -> (ACPStdioClient, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-stdio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("child.sh")
        try script.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        let client = try ACPStdioClient(
            label: "Test client", executable: path.path, arguments: [],
            currentDirectory: dir.path, environment: ["PATH": "/usr/bin:/bin"]
        )
        return (client, dir)
    }

    func testExitSummaryCarriesStatusAndRedactedStderr() async throws {
        let (client, dir) = try makeClient(script: """
        #!/bin/sh
        IFS= read -r line
        printf 'Authorization: Bearer provider-secret-key\\n' >&2
        exit 3
        """)
        defer { client.close(); try? FileManager.default.removeItem(at: dir) }

        do {
            _ = try await client.sendRequest(method: "ping", params: .object([:]), timeoutSeconds: 10)
            XCTFail("a child that exits mid-request must throw")
        } catch ACPStdioClientError.processExited(let summary) {
            XCTAssertTrue(summary.contains("Test client exited with code 3."), summary)
            XCTAssertTrue(summary.contains("Authorization: Bearer [redacted]"), summary)
            XCTAssertFalse(summary.contains("provider-secret-key"), summary)
        }
    }

    func testRequestTimesOutWhenChildNeverAnswers() async throws {
        let (client, dir) = try makeClient(script: """
        #!/bin/sh
        while IFS= read -r line; do :; done
        """)
        defer { client.close(); try? FileManager.default.removeItem(at: dir) }

        do {
            _ = try await client.sendRequest(method: "hang", params: .object([:]), timeoutSeconds: 0.3)
            XCTFail("an unanswered request must time out")
        } catch ACPStdioClientError.timedOut(let method, _) {
            XCTAssertEqual(method, "hang")
        }
    }
}
