import XCTest
@testable import LSPClient

final class LanguageServerClientLifecycleTests: XCTestCase {

    func testReferencesOnStoppedServerCannotImpersonateMeasuredZero() async {
        let client = LanguageServerClient(config: LanguageServerConfig(
            languageId: "lifecycle-test",
            executablePath: "/usr/bin/false",
            arguments: [],
            fileExtensions: ["vendor"]
        ))
        do {
            _ = try await client.references(uri: "file:///tmp/a.vendor", line: 0, character: 0)
            XCTFail("a stopped server must not report an empty reference set")
        } catch LSPError.notRunning {
            // A failed query is distinct from a measured zero.
        } catch {
            XCTFail("expected LSPError.notRunning, got \(error)")
        }
    }

    /// A server binary that launches and then exits immediately must leave the
    /// client fully torn down — not half-started with a spinning read-loop Task
    /// and an orphaned/zombie process. `start()` spawns the child and the read
    /// loop before it can detect the failure, so its failure path has to cancel
    /// the Task and clear the process.
    func testStartCleansUpWhenServerExitsImmediately() async {
        let config = LanguageServerConfig(
            languageId: "lifecycle-test",
            executablePath: "/usr/bin/false",
            arguments: [],
            fileExtensions: ["lifecycle-test"],
            requestTimeout: 0.5
        )
        let client = LanguageServerClient(config: config)

        do {
            try await client.start(projectRoot: NSTemporaryDirectory())
            XCTFail("start() should throw when the server exits immediately")
        } catch {
            // Expected: the server is gone before/at initialization.
        }

        let processIdentifier = await client.processIdentifier
        XCTAssertNil(
            processIdentifier,
            "a failed start must clear the process, not leak it"
        )
        let running = await client.isRunning
        XCTAssertFalse(
            running,
            "a failed start must not report the client as running"
        )
    }
}
