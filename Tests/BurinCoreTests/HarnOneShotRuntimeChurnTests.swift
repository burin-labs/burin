import AcceptanceSupport
import CSQLite
import XCTest
@testable import BurinCore

/// The file tree's caption scan runs one-shot pipelines back to back. Each run
/// must reuse the process's staged runtime package and end without Harn
/// recording a stop.
final class HarnOneShotRuntimeChurnTests: XCTestCase {
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    /// A stop requested while a prompt runs must still be delivered and recorded.
    func testOneShotRunsShareOneRuntimePackageAndRecordNoStop() async throws {
        let bin = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("one-shot-burst-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        try "# Sample\n".write(to: projectRoot.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let environment = ["HARN_SECRET_PROVIDERS": "env", "BURIN_SKIP_KEYCHAIN": "1"]

        let ownPID = ProcessInfo.processInfo.processIdentifier
        func ownedPackages() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
                .filter { HarnBundledRuntimePackage.owner(ofDirectoryNamed: $0) == .process(ownPID) })
        }

        let runner = LightweightPipelineRunner(projectRoot: projectRoot.path, extraEnvironment: environment)
        for _ in 0..<3 {
            let result = try await runner.run(
                pipeline: "infra/path-blurbs",
                input: .dict(["paths": .list([.dict(["path": .string("README.md"), "kind": .string("file")])])]),
                timeout: 20
            )
            XCTAssertNotNil(result, "each run must still return its result")
        }
        // One process-owned package, still in place for the next run.
        XCTAssertEqual(try ownedPackages().count, 1, "runs must share one package")
        XCTAssertEqual(try recordedSessionCancels(in: projectRoot), 0, "a finished run must not record a stop")

        // Positive control: the same reader sees a real stop.
        let slow = projectRoot.appendingPathComponent("slow.harn")
        try "pipeline default(harness: Harness) {\n  harness.clock.sleep_ms(15000)\n}\n"
            .write(to: slow, atomically: true, encoding: .utf8)
        let turn = HarnAgentTurn(
            binaryPath: bin,
            config: HarnVMConfig(
                timeoutSeconds: 30,
                extraEnvironment: HarnVMBridge.runtimeEnvironment(
                    projectRoot: projectRoot.path,
                    baseEnvironment: environment
                )
            )
        )
        _ = try? await turn.run(.init(
            pipelinePath: slow.path,
            task: "slow",
            projectRoot: projectRoot.path,
            onPromptDispatched: { [turn] in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { turn.cancel() }
            }
        ))
        XCTAssertGreaterThan(try recordedSessionCancels(in: projectRoot), 0, "a stop during a prompt must be recorded")
    }
}

/// `session/cancel` control outcomes Harn recorded in the project's event log.
private func recordedSessionCancels(in projectRoot: URL) throws -> Int {
    let path = projectRoot.appendingPathComponent(".harn/events.sqlite").path
    guard FileManager.default.fileExists(atPath: path) else { return 0 }
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
        sqlite3_close(db)
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    let sql = "SELECT count(*) FROM events WHERE CAST(payload AS TEXT) LIKE '%\"method\":\"session/cancel\"%'"
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
        throw NSError(domain: "events.sqlite", code: 1, userInfo: [
            NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))
        ])
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadCorruptFile) }
    return Int(sqlite3_column_int64(statement, 0))
}
