import AcceptanceSupport
import BurinCore
import Foundation
import XCTest
@testable import BurinApp

@MainActor
final class NativeHistoryRetentionTests: XCTestCase {
    func testNativeStatusDecodesTheHeadlessEnvelopeAndNestedReceipt() async throws {
        let projectRoot = "/tmp/native-retention-status"
        let status = try await NativeHistoryRetention.status(
            projectRoot: projectRoot,
            binaryResolver: { "/tmp/burin-cli" },
            commandRunner: { _, arguments, requestedRoot, _, _ in
                XCTAssertEqual(
                    arguments,
                    [
                        "headless", "--project", projectRoot, "--print-json",
                        "sessions", "retention"
                    ]
                )
                XCTAssertEqual(requestedRoot, projectRoot)
                return BoundedCLIProcessResult(
                    output: """
                    {"retentionDays":14,"enabled":true,"summary":"kept for 14 days","lastReceipt":{"schema_version":1,"outcome":"nothing_to_do","project_root":"\(projectRoot)","retention_days":14,"summary":"nothing expired","errors":[]}}
                    """,
                    exitCode: 0
                )
            }
        )

        XCTAssertEqual(status.retentionDays, 14)
        XCTAssertTrue(status.enabled)
        XCTAssertEqual(status.lastReceipt?.outcome, .nothingToDo)
        XCTAssertEqual(status.lastReceipt?.projectRoot, projectRoot)
    }

    func testClearingWaitsForTheStoppedTurnsAndForTheProject() async throws {
        let calls = Calls()
        var turnEnded = false
        let turn = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            turnEnded = true
        }
        let receipt = try await clear(after: [turn], calls: calls) { $0 > 2 }
        XCTAssertTrue(turnEnded, "the turn may write until it has ended")
        XCTAssertEqual(receipt.outcome, .cleared)
        let count = await calls.count
        XCTAssertEqual(count, 3, "refused twice, then free")
    }

    func testClearingSaysWhenTheProjectStaysInUse() async throws {
        do {
            _ = try await clear(after: [], calls: Calls()) { _ in false }
            XCTFail("the project was never free")
        } catch {
            XCTAssertEqual(error as? NativeHistoryRetentionError, .historyInUse)
            XCTAssertEqual(error.localizedDescription, SettingsL10n.Privacy.historyInUse)
        }
    }

    func testClearingDeletesNothingWhileAStoppedTurnStillRuns() async throws {
        let calls = Calls()
        let turn = Task { @MainActor in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        }
        defer { turn.cancel() }
        do {
            _ = try await clear(after: [turn], calls: calls) { _ in true }
            XCTFail("the turn never ended")
        } catch {
            XCTAssertEqual(error as? NativeHistoryRetentionError, .historyInUse)
        }
        let count = await calls.count
        XCTAssertEqual(count, 0)
    }

    private actor Calls {
        private(set) var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

    private func clear(
        after turns: [Task<Void, Never>],
        calls: Calls,
        isFree: @escaping @Sendable (Int) -> Bool
    ) async throws -> NativeHistoryRetentionReceipt {
        try await NativeHistoryRetention.clear(
            projectRoot: "/tmp/native-retention-clear",
            afterTurns: turns,
            patience: .seconds(2),
            binaryResolver: { "/tmp/burin-cli" },
            commandRunner: { _, _, root, _, _ in
                let free = await isFree(calls.next())
                let errors = free ? "" : #""history maintenance: retryable backend contention (project_lease_held)""#
                return BoundedCLIProcessResult(
                    output: """
                    {"schema_version":1,"outcome":"\(free ? "cleared" : "blocked")","project_root":"\(root)","retention_days":0,"summary":"","errors":[\(errors)]}
                    """,
                    exitCode: 0
                )
            }
        )
    }

    func testNativeSweepExecutesTheHeadlessContractAndDecodesItsReceipt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-native-retention-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let argumentsFile = directory.appendingPathComponent("arguments.txt")
        let helper = directory.appendingPathComponent("burin-cli")
        let script = """
        #!/bin/sh
        printf '%s\n' "$@" > "\(argumentsFile.path)"
        printf '%s\n' '{"schema_version":1,"outcome":"nothing_to_do","project_root":"\(directory.path)","retention_days":30,"summary":"history retention: nothing older than 30 days to remove"}'
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: helper.path
        )

        let receipt = try await NativeHistoryRetention.sweep(
            projectRoot: directory.path,
            keep: ["open-chat"],
            binaryResolver: { helper.path }
        )

        XCTAssertEqual(receipt.outcome, .nothingToDo)
        XCTAssertEqual(receipt.retentionDays, 30)
        XCTAssertEqual(
            try String(contentsOf: argumentsFile, encoding: .utf8).split(separator: "\n").map(String.init),
            [
                "headless", "--project", directory.path, "--print-json",
                "sessions", "sweep", "--keep=open-chat"
            ]
        )
    }

    func testAnEndedSweepEndsItsProgram() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-native-retention-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = directory.appendingPathComponent("started")
        let helper = directory.appendingPathComponent("burin-cli")
        try "#!/bin/sh\necho $$ > '\(started.path).new'\nmv '\(started.path).new' '\(started.path)'\nexec sleep 60\n"
            .write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: helper.path)

        let sweep = Task {
            try await NativeHistoryRetention.sweep(projectRoot: directory.path, binaryResolver: { helper.path })
        }
        await TestWait.until("the program") { FileManager.default.fileExists(atPath: started.path) }
        let pid = try XCTUnwrap(Int32(String(contentsOf: started, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0)
        sweep.cancel()
        _ = await sweep.result
        XCTAssertEqual(kill(pid, 0), -1, "the program still runs")
    }
}
