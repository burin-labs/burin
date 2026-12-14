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
            binaryResolver: { helper.path }
        )

        XCTAssertEqual(receipt.outcome, .nothingToDo)
        XCTAssertEqual(receipt.retentionDays, 30)
        XCTAssertEqual(
            try String(contentsOf: argumentsFile, encoding: .utf8).split(separator: "\n").map(String.init),
            [
                "headless", "--project", directory.path, "--print-json",
                "sessions", "sweep"
            ]
        )
    }

    func testProjectConfigurationSweepsBeforeReadingCanonicalHistory() async {
        let steps = MutexBox<[String]>(initialState: [])
        let service = ChatHistoryService(
            canonicalSessionLoader: { _ in
                steps.withLock { $0.append("load") }
                return []
            },
            retentionSweeper: { projectRoot in
                steps.withLock { $0.append("sweep:\(projectRoot)") }
                return NativeHistoryRetentionReceipt(
                    schemaVersion: 1,
                    outcome: .nothingToDo,
                    projectRoot: projectRoot,
                    retentionDays: 30,
                    summary: "history retention: nothing to remove",
                    errors: []
                )
            }
        )

        await service.configure(projectRoot: "/tmp/retention-order")

        XCTAssertEqual(steps.withLock { $0 }, ["sweep:/tmp/retention-order", "load"])
    }

    func testDuplicateProjectConfigurationSharesOneSweepAndHistoryLoad() async {
        let gate = AsyncTestGate()
        let steps = MutexBox<[String]>(initialState: [])
        let projectRoot = "/tmp/duplicate-retention-order"
        let service = ChatHistoryService(
            canonicalSessionLoader: { _ in
                steps.withLock { $0.append("load") }
                return []
            },
            retentionSweeper: { sweptRoot in
                steps.withLock { $0.append("sweep:\(sweptRoot)") }
                await gate.suspendUntilReleased()
                return NativeHistoryRetentionReceipt(
                    schemaVersion: 1,
                    outcome: .nothingToDo,
                    projectRoot: sweptRoot,
                    retentionDays: 30,
                    summary: "history retention: nothing to remove",
                    errors: []
                )
            }
        )

        let firstConfiguration = Task { await service.configure(projectRoot: projectRoot) }
        await gate.waitUntilSuspended()
        let duplicateConfiguration = Task { await service.configure(projectRoot: projectRoot) }
        await Task.yield()

        XCTAssertEqual(steps.withLock { $0 }, ["sweep:\(projectRoot)"])

        await gate.release()
        await firstConfiguration.value
        await duplicateConfiguration.value

        XCTAssertEqual(steps.withLock { $0 }, ["sweep:\(projectRoot)", "load"])

        await service.configure(projectRoot: projectRoot)

        XCTAssertEqual(steps.withLock { $0 }, ["sweep:\(projectRoot)", "load"])
    }

    func testAStaleSweepCannotProjectTheNewProjectsHistoryUnderTheOldRoot() async {
        let gate = AsyncTestGate()
        let steps = MutexBox<[String]>(initialState: [])
        let service = ChatHistoryService(
            canonicalSessionLoader: { _ in
                steps.withLock { $0.append("load") }
                return []
            },
            retentionSweeper: { projectRoot in
                steps.withLock { $0.append("sweep:\(projectRoot)") }
                if projectRoot == "/tmp/project-a" {
                    await gate.suspendUntilReleased()
                }
                return NativeHistoryRetentionReceipt(
                    schemaVersion: 1,
                    outcome: .nothingToDo,
                    projectRoot: projectRoot,
                    retentionDays: 30,
                    summary: "history retention: nothing to remove",
                    errors: []
                )
            }
        )

        let staleConfiguration = Task { await service.configure(projectRoot: "/tmp/project-a") }
        await gate.waitUntilSuspended()
        await service.configure(projectRoot: "/tmp/project-b")
        await gate.release()
        await staleConfiguration.value

        XCTAssertEqual(service.projectRoot, "/tmp/project-b")
        XCTAssertEqual(
            steps.withLock { $0 },
            ["sweep:/tmp/project-a", "sweep:/tmp/project-b", "load"]
        )
    }
}

private actor AsyncTestGate {
    private var suspended = false
    private var released = false
    private var suspensionObservers: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func suspendUntilReleased() async {
        suspended = true
        suspensionObservers.forEach { $0.resume() }
        suspensionObservers.removeAll()
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilSuspended() async {
        guard !suspended else { return }
        await withCheckedContinuation { suspensionObservers.append($0) }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}
