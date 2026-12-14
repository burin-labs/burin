import Foundation
import XCTest
import AcceptanceSupport
@testable import BurinApp

final class WorkerDirectiveStoreTests: XCTestCase {
    func testAppendAndReadDirectivesPreservesOrder() throws {
        let projectRoot = try makeProjectRoot()
        let store = WorkerDirectiveStore(projectRoot: projectRoot.path)

        let earlier = WorkerDirective(
            workerId: "worker-1",
            kind: .continue,
            instruction: "Add tests next",
            issuedAt: Date(timeIntervalSince1970: 100)
        )
        let later = WorkerDirective(
            workerId: "worker-1",
            kind: .retask,
            instruction: "Spin out a docs task",
            issuedAt: Date(timeIntervalSince1970: 200)
        )

        XCTAssertNotNil(store.append(later))
        XCTAssertNotNil(store.append(earlier))

        let directives = store.directives(for: "worker-1")
        XCTAssertEqual(directives.count, 2)
        XCTAssertEqual(directives.first?.kind, .continue)
        XCTAssertEqual(directives.last?.kind, .retask)
    }

    func testCancelDirectiveWritesSentinelMarker() throws {
        let projectRoot = try makeProjectRoot()
        let store = WorkerDirectiveStore(projectRoot: projectRoot.path)

        XCTAssertFalse(store.hasCancelMarker(for: "worker-1"))

        let directive = WorkerDirective(workerId: "worker-1", kind: .cancel, instruction: "User stopped it")
        XCTAssertNotNil(store.append(directive))
        XCTAssertTrue(store.hasCancelMarker(for: "worker-1"))

        let markerPath = projectRoot
            .appendingPathComponent(".burin/worker-directives/worker-1.cancel")
            .path
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))
    }

    func testDirectivesScopedPerWorker() throws {
        let projectRoot = try makeProjectRoot()
        let store = WorkerDirectiveStore(projectRoot: projectRoot.path)

        store.append(WorkerDirective(workerId: "alpha", kind: .continue, instruction: "Alpha follow-up"))
        store.append(WorkerDirective(workerId: "beta", kind: .retask, instruction: "Beta retask"))

        let alpha = store.directives(for: "alpha")
        let beta = store.directives(for: "beta")
        XCTAssertEqual(alpha.map(\.kind), [.continue])
        XCTAssertEqual(beta.map(\.kind), [.retask])
        XCTAssertEqual(alpha.first?.instruction, "Alpha follow-up")
        XCTAssertEqual(beta.first?.instruction, "Beta retask")
    }

    func testWorkerIdsWithSeparatorsAreSanitizedForFilenames() throws {
        let projectRoot = try makeProjectRoot()
        let store = WorkerDirectiveStore(projectRoot: projectRoot.path)

        let workerId = "stage:implement/worker 7"
        store.append(WorkerDirective(workerId: workerId, kind: .continue, instruction: "Resume"))
        let directives = store.directives(for: workerId)
        XCTAssertEqual(directives.count, 1)

        let sanitized = "stage_implement_worker_7"
        let logPath = projectRoot
            .appendingPathComponent(".burin/worker-directives/\(sanitized).jsonl")
            .path
        XCTAssertTrue(FileManager.default.fileExists(atPath: logPath))
    }

    private func makeProjectRoot() throws -> URL {
        try makeTemporaryDirectory(prefix: "WorkerDirectiveStoreTests")
    }
}
