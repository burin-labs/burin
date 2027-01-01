import XCTest
import BurinCore
@testable import BurinApp

/// How many caption programs the file tree starts. Each costs a Harn process.
@MainActor
final class FileTreeCaptionRunsTests: XCTestCase {
    private actor Runs {
        private(set) var all: [FileTreeCaptionRun] = []
        private var resumed: Bool

        init(resumed: Bool) { self.resumed = resumed }

        /// Answers as the pipelines do. The walk takes two pages.
        func answer(_ run: FileTreeCaptionRun) -> String {
            all.append(run)
            guard run == .walk else { return #"{"ok":true,"records":[]}"# }
            let first = all.filter { $0 == .walk }.count % 2 == 1
            defer { resumed = false }
            return #"{"ok":true,"records":[],"reason":"off","more_work":\#(first),"resumed":\#(resumed || !first)}"#
        }
    }

    private let rows = (1...20).map { FileTreeBlurbRequest(path: "file\($0).txt", kind: "file") }
    private let below = (21...40).map { FileTreeBlurbRequest(path: "file\($0).txt", kind: "file") }

    private func refresh(
        _ cache: FileTreeBlurbCache, _ visible: [FileTreeBlurbRequest], changed: Set<String> = [], recheck: Bool = false
    ) async {
        let done = await cache.refresh(
            projectRoot: "/made-up/project", visible: visible, changedAbsolutePaths: changed,
            forceVisibleRefresh: recheck, settingsSequence: 1
        )
        XCTAssertTrue(done)
    }

    /// Waits for `count` runs, then long enough for one more to show up.
    private func settled(_ runs: Runs, at count: Int) async throws -> [FileTreeCaptionRun] {
        let deadline = Date().addingTimeInterval(20)
        while await runs.all.count < count, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 500_000_000)
        return await runs.all
    }

    func testOneOpeningStartsOnePathRunAndOneWalkAndScrollingStartsNothing() async throws {
        XCTAssertFalse(FileBlurbSettings.load().enabled, "captions by a model are off")
        let runs = Runs(resumed: false)
        let cache = FileTreeBlurbCache { run, _ in await runs.answer(run) }
        let opening: [FileTreeCaptionRun] = [.repository(rows), .walk, .walk]

        await refresh(cache, rows)
        let opened = try await settled(runs, at: 3)
        XCTAssertEqual(opened, opening, "one path run, then one walk of two pages")

        await refresh(cache, below)
        await refresh(cache, rows)
        let scrolled = try await settled(runs, at: 3)
        XCTAssertEqual(scrolled, opening, "scrolling after the walk")

        await refresh(cache, rows, changed: ["/made-up/project/file3.txt"])
        let changed = try await settled(runs, at: 6)
        XCTAssertEqual(changed, opening + [.repository([rows[2]]), .walk, .walk], "a changed file")

        await refresh(cache, rows, recheck: true)
        let rechecked = try await settled(runs, at: 9)
        XCTAssertEqual(rechecked.count, 9)
        XCTAssertEqual(Array(rechecked.suffix(3)), opening, "the scheduled recheck")
    }

    func testAWalkThatContinuesAnEarlierOneDoesNotStandForTheWholeProject() async throws {
        let runs = Runs(resumed: true)
        let cache = FileTreeBlurbCache { run, _ in await runs.answer(run) }
        await refresh(cache, rows)
        _ = try await settled(runs, at: 3)
        await refresh(cache, below)
        let scrolled = try await settled(runs, at: 4)
        XCTAssertEqual(
            scrolled, [.repository(rows), .walk, .walk, .repository(below)],
            "rows it may have missed are read once, without another walk"
        )
    }
}
