import XCTest
import BurinCore
@testable import BurinApp

/// How many caption programs the file tree starts. Each costs a Harn process.
@MainActor
final class FileTreeCaptionRunsTests: XCTestCase {
    private actor Runs {
        private(set) var all: [FileTreeCaptionRun] = []
        private var resumed: Bool

        private let delay: Duration

        init(resumed: Bool, delay: Duration = .zero) {
            self.resumed = resumed
            self.delay = delay
        }

        /// Answers as the pipelines do. The walk takes two pages. A caption
        /// names the run that read it.
        func answer(_ run: FileTreeCaptionRun) async -> String {
            all.append(run)
            if case .repository(let rows) = run {
                let number = all.count
                try? await Task.sleep(for: delay)
                let records = rows.map { row in
                    #"{"path":"\#(row.path)","kind":"file","blurb":"run \#(number)","provenance":"repo","#
                        + #""source":"","content_hash":"","prompt_version":"","generated_at":""}"#
                }
                return #"{"ok":true,"records":[\#(records.joined(separator: ","))]}"#
            }
            let first = all.filter { $0 == .walk }.count % 2 == 1
            defer { resumed = false }
            return #"{"ok":true,"records":[],"reason":"off","more_work":\#(first),"resumed":\#(resumed || !first)}"#
        }
    }

    private var shown: Task<Void, Never>?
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
        let changed = try await settled(runs, at: 4)
        XCTAssertEqual(changed, opening + [.repository([rows[2]])], "a changed file")

        await refresh(cache, rows, recheck: true)
        let rechecked = try await settled(runs, at: 7)
        XCTAssertEqual(rechecked.count, 7)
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

    private func caption(_ cache: FileTreeBlurbCache, _ row: FileTreeBlurbRequest) -> String? {
        cache.record(for: row.path, kind: row.kind)?.blurb
    }

    /// Like the sidebar: every change of the files or the view ends the refresh before it.
    private func show(
        _ cache: FileTreeBlurbCache, _ visible: [FileTreeBlurbRequest], changed: [FileTreeBlurbRequest] = []
    ) async throws {
        shown?.cancel()
        let paths = Set(changed.map { "/made-up/project/\($0.path)" })
        shown = Task {
            _ = await cache.refresh(
                projectRoot: "/made-up/project", visible: visible, changedAbsolutePaths: paths, settingsSequence: 1
            )
        }
        try await Task.sleep(for: .milliseconds(50))
    }

    func testSeveralSavesInARowStartOneRun() async throws {
        let runs = Runs(resumed: false)
        let cache = FileTreeBlurbCache { run, _ in await runs.answer(run) }
        try await show(cache, rows)
        let opening = try await settled(runs, at: 3)

        for _ in 1...4 {
            try await show(cache, rows, changed: [rows[2]])
            try await Task.sleep(for: .milliseconds(400))
        }
        let saved = try await settled(runs, at: 4)
        XCTAssertEqual(saved, opening + [.repository([rows[2]])])
        XCTAssertEqual(caption(cache, rows[2]), "run 4", "the new caption shows")
        XCTAssertEqual(caption(cache, rows[3]), "run 1")
    }

    func testAChangedFileOutOfViewIsReadOnceWhenItScrollsIntoView() async throws {
        let runs = Runs(resumed: false)
        let cache = FileTreeBlurbCache(quietTime: .milliseconds(100)) { run, _ in await runs.answer(run) }
        try await show(cache, rows)
        let opening = try await settled(runs, at: 3)

        try await show(cache, rows, changed: [below[0]])
        let saved = try await settled(runs, at: 3)
        XCTAssertEqual(saved, opening)

        try await show(cache, [below[0]])
        _ = try await settled(runs, at: 4)
        try await show(cache, rows)
        try await show(cache, [below[0]])
        let scrolled = try await settled(runs, at: 4)
        XCTAssertEqual(scrolled, opening + [.repository([below[0]])])
    }

    func testOnlyChangedRowsWait() async throws {
        let runs = Runs(resumed: false)
        let cache = FileTreeBlurbCache(quietTime: .seconds(60)) { run, _ in await runs.answer(run) }
        try await show(cache, rows)
        let opening = try await settled(runs, at: 3)

        try await show(cache, rows, changed: [rows[19]])
        try await show(cache, [rows[19]] + below)
        let scrolled = try await settled(runs, at: 4)
        XCTAssertEqual(scrolled, opening + [.repository(below)], "within the quiet time, without the changed row")
        shown?.cancel()
    }

    func testTheCaptionOfADeletedFileGoesAtOnce() async throws {
        let runs = Runs(resumed: false)
        let cache = FileTreeBlurbCache(quietTime: .seconds(60)) { run, _ in await runs.answer(run) }
        try await show(cache, rows)
        let opening = try await settled(runs, at: 3)

        try await show(cache, rows, changed: [rows[0]])
        XCTAssertNotNil(caption(cache, rows[1]))
        try await show(cache, Array(rows.dropFirst(2)), changed: [rows[1]])
        XCTAssertNil(caption(cache, rows[1]), "in the middle of the quiet time")
        let now = await runs.all
        XCTAssertEqual(now, opening)
        shown?.cancel()
    }

    func testChangesThatNeverStopStillLeadToARun() async throws {
        let runs = Runs(resumed: false)
        let cache = FileTreeBlurbCache(
            quietTime: .seconds(60), longestWait: .seconds(1)
        ) { run, _ in await runs.answer(run) }
        try await show(cache, rows)
        let opening = try await settled(runs, at: 3)

        let deadline = Date().addingTimeInterval(20)
        while await runs.all.count == opening.count, Date() < deadline {
            try await show(cache, rows, changed: [rows[2]])
        }
        let during = await runs.all
        XCTAssertEqual(during, opening + [.repository([rows[2]])])
        shown?.cancel()
    }

    func testAnAnswerFromBeforeAChangeIsDropped() async throws {
        let runs = Runs(resumed: false, delay: .seconds(1))
        let cache = FileTreeBlurbCache(quietTime: .milliseconds(100)) { run, _ in await runs.answer(run) }
        try await show(cache, rows)
        let opening = try await settled(runs, at: 3)

        try await show(cache, rows, changed: [rows[2]])
        _ = try await settled(runs, at: 4)
        try await show(cache, rows, changed: [rows[2]])
        let read = try await settled(runs, at: 5)
        XCTAssertEqual(read, opening + [.repository([rows[2]]), .repository([rows[2]])])
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(caption(cache, rows[2]), "run 5")
    }
}
