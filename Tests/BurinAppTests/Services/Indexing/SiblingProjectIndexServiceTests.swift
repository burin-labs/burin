import XCTest
import BurinCore
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class SiblingProjectIndexServiceTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("burin-sibling-projects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try await super.tearDown()
    }

    func testIndexesSiblingDirectoriesAndExcludesCurrentWorkspace() async throws {
        let workspace = try makeDirectory("projects/harn")
        let sibling = try makeDirectory("projects/burin-code")
        _ = try makeDirectory("projects/.hidden-repo")
        let file = tempRoot.appendingPathComponent("projects/notes.txt")
        try "not a project".write(to: file, atomically: true, encoding: .utf8)

        let service = SiblingProjectIndexService()
        let entries = await service.entries(forWorkspaceRoot: workspace.path)

        XCTAssertEqual(entries, [
            SiblingProjectIndexService.Entry(name: "burin-code", path: sibling.standardizedFileURL.path)
        ])
    }

    func testReminderMatchesHyphenatedProjectNameAndFormatsScopeAlert() async throws {
        let workspace = try makeDirectory("projects/harn")
        let sibling = try makeDirectory("projects/burin-code")

        let service = SiblingProjectIndexService()
        let reminders = await service.reminders(
            forMessage: "fix the bug in burin-code",
            workspaceRoot: workspace.path,
            settings: SiblingProjectDetectionSettings(enabled: true, minimumNameLength: 4)
        )

        let reminder = try XCTUnwrap(reminders.first)
        XCTAssertEqual(reminders.count, 1)
        XCTAssertEqual(reminder.tags, ["scope_alert", "sibling_mention"])
        XCTAssertEqual(reminder.dedupeKey, "scope-alert/sibling-mention/burin-code")
        XCTAssertEqual(reminder.ttlTurns, 1)
        XCTAssertEqual(reminder.roleHint, .system)
        XCTAssertTrue(reminder.body.contains("<scope-alert kind=\"sibling_mention\">"))
        XCTAssertTrue(reminder.body.contains("The user mentioned 'burin-code'."))
        XCTAssertTrue(reminder.body.contains(sibling.standardizedFileURL.path))
        XCTAssertTrue(reminder.body.contains("Three options: add_root, reanchor, fork-to-new-session."))
    }

    func testDisabledAndThresholdSettingsSuppressReminders() async throws {
        let workspace = try makeDirectory("projects/harn")
        _ = try makeDirectory("projects/app")
        _ = try makeDirectory("projects/burin-code")

        let service = SiblingProjectIndexService()

        let shortName = await service.reminders(
            forMessage: "fix app",
            workspaceRoot: workspace.path,
            settings: SiblingProjectDetectionSettings(enabled: true, minimumNameLength: 4)
        )
        XCTAssertTrue(shortName.isEmpty)

        let belowThreshold = await service.reminders(
            forMessage: "fix burin-code",
            workspaceRoot: workspace.path,
            settings: SiblingProjectDetectionSettings(enabled: true, minimumNameLength: 20)
        )
        XCTAssertTrue(belowThreshold.isEmpty)

        let disabled = await service.reminders(
            forMessage: "fix burin-code",
            workspaceRoot: workspace.path,
            settings: SiblingProjectDetectionSettings(enabled: false, minimumNameLength: 4)
        )
        XCTAssertTrue(disabled.isEmpty)
    }

    /// Project open calls `refresh` on the main actor. A parent directory with
    /// tens of thousands of entries ($TMPDIR on a CI Mac) used to hang the IDE
    /// there for tens of seconds, so the scan must never run on the main actor.
    func testRefreshReturnsBeforeTheScanAndScansOffTheMainActor() async throws {
        let workspace = try makeDirectory("projects/harn")
        let release = DispatchSemaphore(value: 0)
        let scannedOnMain = MutexBox<Bool?>(initialState: nil)
        let service = SiblingProjectIndexService { _ in
            scannedOnMain.withLock { $0 = Thread.isMainThread }
            _ = release.wait(timeout: .now() + 10)
            return [SiblingProjectIndexService.Entry(name: "burin-code", path: "/projects/burin-code")]
        }

        let start = Date()
        service.refresh(workspaceRoot: workspace.path)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "refresh blocked on the scan")

        release.signal()
        let entries = await service.entries(forWorkspaceRoot: workspace.path)
        XCTAssertEqual(entries, [SiblingProjectIndexService.Entry(name: "burin-code", path: "/projects/burin-code")])
        XCTAssertEqual(scannedOnMain.withLock { $0 }, false)
    }

    func testParentOverTheEntryBudgetSkipsDetection() throws {
        let workspace = try makeDirectory("projects/harn")
        _ = try makeDirectory("projects/burin-code")
        _ = try makeDirectory("projects/site")

        // Three visible entries: workspace and two siblings.
        XCTAssertEqual(
            SiblingProjectIndexService.scanSiblings(ofWorkspaceRoot: workspace.path, entryBudget: 3).map(\.name),
            ["burin-code", "site"]
        )
        let file = tempRoot.appendingPathComponent("projects/notes.txt")
        try "not a project".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            SiblingProjectIndexService.scanSiblings(ofWorkspaceRoot: workspace.path, entryBudget: 3),
            []
        )
    }

    func testSettingsDefaultEnabledAndThresholdClamps() {
        let suiteName = "SiblingProjectDetectionSettingsTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(
            SiblingProjectDetectionSettings.load(defaults: defaults),
            SiblingProjectDetectionSettings(enabled: true, minimumNameLength: 4)
        )

        SiblingProjectDetectionSettings.setEnabled(false, defaults: defaults)
        SiblingProjectDetectionSettings.setMinimumNameLength(500, defaults: defaults)

        XCTAssertEqual(
            SiblingProjectDetectionSettings.load(defaults: defaults),
            SiblingProjectDetectionSettings(enabled: false, minimumNameLength: 64)
        )
    }

    private func makeDirectory(_ relativePath: String) throws -> URL {
        let url = tempRoot.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
