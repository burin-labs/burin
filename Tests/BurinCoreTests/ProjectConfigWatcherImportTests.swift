import XCTest
import AcceptanceSupport
@testable import BurinCore

final class ProjectConfigWatcherImportTests: XCTestCase {
    // Linux XCTest schedules predicate evaluation on the creating thread's
    // run loop. Keep the asynchronous resolver and its predicates on the main actor.
    @MainActor
    func testImportedAndUnreadableDependenciesInvalidateGuidance() async throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("burin-import-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let imported = root.appendingPathComponent("instructions.txt")
        let missing = root.appendingPathComponent("future.txt")
        try "@instructions.txt\n@future.txt\n".write(
            to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8
        )
        try "first rule".write(to: imported, atomically: true, encoding: .utf8)
        let resolved = await HarnWorkspaceGuidanceClient.resolve(workspaceRoot: root.path)
        let resolution = try XCTUnwrap(resolved)
        XCTAssertFalse(resolution.paths.contains("instructions.txt"))
        XCTAssertTrue(resolution.dependencies?.contains { $0.path == imported.path && $0.state == "read" } == true)
        XCTAssertTrue(resolution.dependencies?.contains { $0.path == missing.path && $0.state == "unreadable" } == true)
        let watcher = ProjectConfigWatcher(
            projectRoot: root.path,
            livenessSource: { 0 },
            sourceResolver: { root in resolution.watchPaths(workspaceRoot: root) },
            livenessBound: 0.05,
            watcherBackend: ManualFileSystemEvents()
        )
        watcher.start()
        defer { watcher.stop() }
        let stalled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                watcher.watchHealth != .live && watcher.statedInstructionSources.contains(imported.path)
            }, object: nil
        )
        await fulfillment(of: [stalled], timeout: 30)
        let beforeDelivery = watcher.currentSeq()
        watcher.noteChangedPaths([imported.path])
        XCTAssertEqual(watcher.currentSeq(), beforeDelivery + 1)
        watcher.noteChangedPaths([root.appendingPathComponent("unrelated.txt").path])
        XCTAssertEqual(watcher.currentSeq(), beforeDelivery + 1)
        // Two successive edits cannot both be explained by the one initial baseline.
        for body in ["second rule", "third, different rule"] {
            let before = watcher.currentSeq()
            XCTAssertEqual(watcher.currentSeq(), before)
            try body.write(to: imported, atomically: true, encoding: .utf8)
            let changed = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in watcher.currentSeq() > before }, object: nil
            )
            await fulfillment(of: [changed], timeout: 30)
        }
        let beforeAppearance = watcher.currentSeq()
        try "new rule".write(to: missing, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(watcher.currentSeq(), beforeAppearance)
        let quiet = watcher.currentSeq()
        XCTAssertEqual(watcher.currentSeq(), quiet)
    }
}
