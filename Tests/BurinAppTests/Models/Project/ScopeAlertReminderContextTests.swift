import XCTest
import BurinCore
@testable import BurinApp

final class ScopeAlertReminderContextTests: XCTestCase {
    func testParsesTaggedScopeAlertAndSuggestsSiblingRoot() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ScopeAlertReminderContextTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let root = try makeDirectory("projects/app", under: base)
        let sibling = try makeDirectory("projects/lib", under: base)
        let file = (sibling as NSString).appendingPathComponent("Sources/Theme.swift")
        try FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try "let color = \"blue\"\n".write(toFile: file, atomically: true, encoding: .utf8)

        let reminder = ReminderEntry(
            body: """
            <scope-alert kind="sibling_mention">
            The agent tried to read \(file), which is outside the current workspace anchor.
            Three options:
              - add_root: mount the path's containing repo.
              - reanchor: switch the session's primary anchor.
              - fork: spawn a sub-agent.
            </scope-alert>
            """,
            tags: ["scope_alert"]
        )

        let context = try XCTUnwrap(ScopeAlertReminderContext(
            reminder: reminder,
            workspace: Workspace(primaryPath: root)
        ))

        XCTAssertEqual(context.targetPath, file)
        XCTAssertEqual(context.suggestedRootPath, sibling)
        XCTAssertFalse(context.message.contains("<scope-alert"))
        XCTAssertFalse(context.message.contains("Three options:"))
        XCTAssertFalse(context.message.contains("add_root:"))
    }

    func testNonScopeReminderDoesNotParse() {
        let reminder = ReminderEntry(body: "ordinary reminder", tags: ["memory"])

        XCTAssertNil(ScopeAlertReminderContext(reminder: reminder, workspace: nil))
    }

    func testMissingOutsidePathDoesNotSuggestMountingFileLikePath() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ScopeAlertReminderContextTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let root = try makeDirectory("projects/app", under: base)
        let missingFile = base.appendingPathComponent("projects/lib/Sources/Missing.swift").path

        let reminder = ReminderEntry(
            body: "<scope-alert>The agent tried to read \(missingFile).</scope-alert>",
            tags: ["scope-alert"]
        )

        let context = try XCTUnwrap(ScopeAlertReminderContext(
            reminder: reminder,
            workspace: Workspace(primaryPath: root)
        ))

        XCTAssertEqual(context.targetPath, missingFile)
        XCTAssertNil(context.suggestedRootPath)
    }

    private func makeDirectory(_ relativePath: String, under base: URL) throws -> String {
        let url = base.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.standardizedFileURL.path
    }
}
