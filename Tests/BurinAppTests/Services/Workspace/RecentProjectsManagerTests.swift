import XCTest
@testable import BurinApp

@MainActor
final class RecentProjectsManagerTests: XCTestCase {
    func testRecordingResolvedPathReplacesSourceBeforeApplyingCapacity() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("recent-projects.json")
        let projects = (0..<20).map { index in
            RecentProjectsManager.RecentProject(
                path: directory.appendingPathComponent("project-\(index)").path,
                name: "Project \(index)",
                lastOpened: Date(timeIntervalSince1970: 1_700_000_000 - Double(index)),
                bookmarkData: nil
            )
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(projects).write(to: storageURL)
        let manager = RecentProjectsManager(storageURL: storageURL)
        let resolvedPath = directory.appendingPathComponent("relocated").path
        let bookmarkData = Data([0xde, 0xad])

        manager.recordProject(
            path: resolvedPath,
            name: "Relocated project",
            bookmarkData: bookmarkData,
            replacingPath: projects[0].path
        )

        let reloaded = RecentProjectsManager(storageURL: storageURL)
        XCTAssertEqual(reloaded.recentProjects.count, 20)
        XCTAssertEqual(reloaded.recentProjects.first?.path, resolvedPath)
        XCTAssertEqual(reloaded.recentProjects.first?.bookmarkData, bookmarkData)
        XCTAssertEqual(Set(reloaded.recentProjects.dropFirst().map(\.path)), Set(projects.dropFirst().map(\.path)))
        XCTAssertFalse(reloaded.recentProjects.contains { $0.path == projects[0].path })
    }

    func testStartupPreservesUnavailableProjectsAndUnresolvedBookmarksWithoutRewritingHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("recent-projects.json")
        let projects = [
            RecentProjectsManager.RecentProject(
                path: directory.appendingPathComponent("disconnected").path,
                name: "Disconnected project",
                lastOpened: Date(timeIntervalSince1970: 1_700_000_000),
                bookmarkData: nil
            ),
            RecentProjectsManager.RecentProject(
                path: directory.appendingPathComponent("access-needed").path,
                name: "Project needing access",
                lastOpened: Date(timeIntervalSince1970: 1_700_000_001),
                bookmarkData: Data([0xde, 0xad, 0xbe, 0xef])
            )
        ]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let original = try encoder.encode(projects)
        try original.write(to: storageURL)

        let manager = RecentProjectsManager(storageURL: storageURL)

        XCTAssertEqual(manager.recentProjects.map(\.path), projects.map(\.path))
        XCTAssertEqual(manager.recentProjects.map(\.bookmarkData), projects.map(\.bookmarkData))
        XCTAssertEqual(try Data(contentsOf: storageURL), original)
        manager.removeProject(path: projects[0].path)
        let reloaded = RecentProjectsManager(storageURL: storageURL)
        XCTAssertEqual(reloaded.recentProjects.map(\.path), [projects[1].path])
        XCTAssertEqual(reloaded.recentProjects.first?.bookmarkData, projects[1].bookmarkData)
    }

    func testUnavailableProjectCanBeReopenedAfterStorageReturns() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectURL = directory.appendingPathComponent("project")
        let storageURL = directory.appendingPathComponent("recent-projects.json")
        let manager = RecentProjectsManager(storageURL: storageURL)
        manager.recordProject(path: projectURL.path, name: "Project")
        let original = try Data(contentsOf: storageURL)
        let loaded = RecentProjectsManager(storageURL: storageURL)
        let project = try XCTUnwrap(loaded.recentProjects.first)
        let model = FileSystemModel()
        let notificationIDs = Set(NotificationManager.shared.notifications.map(\.id))

        XCTAssertFalse(model.openFolder(at: projectURL, bookmarkData: project.bookmarkData))
        let notification = try XCTUnwrap(NotificationManager.shared.notifications.first)
        defer { NotificationManager.shared.dismiss(id: notification.id) }
        XCTAssertFalse(notificationIDs.contains(notification.id))
        XCTAssertEqual(notification.kind, .error)
        XCTAssertNotNil(notification.detail)
        XCTAssertNil(model.rootPath)
        XCTAssertNil(model.workspace)
        XCTAssertEqual(try Data(contentsOf: storageURL), original)

        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        XCTAssertTrue(model.openFolder(at: projectURL, bookmarkData: project.bookmarkData))
        await model.pendingScanTask?.value
        XCTAssertEqual(model.rootPath, projectURL.standardizedFileURL.path)
        XCTAssertEqual(RecentProjectsManager(storageURL: storageURL).recentProjects.map(\.path), [projectURL.path])
        ProjectSecurityScopeManager.shared.stopAccessingProject(at: projectURL.path)
    }

    func testDisplayPathCollapsesHomeDirectory() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = home + "/projects/demo"

        XCTAssertEqual(RecentProjectsManager.displayPath(path), "~/projects/demo")
    }

    func testDisplayPathLeavesNonHomePathAlone() {
        let path = "/tmp/demo"

        XCTAssertEqual(RecentProjectsManager.displayPath(path), path)
    }

    func testRelativeTimeForRecentDatesUsesShortFormats() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertEqual(RecentProjectsManager.relativeTime(from: now.addingTimeInterval(-30), now: now), "Just now")
        XCTAssertEqual(RecentProjectsManager.relativeTime(from: now.addingTimeInterval(-5 * 60), now: now), "5m ago")
        XCTAssertEqual(RecentProjectsManager.relativeTime(from: now.addingTimeInterval(-2 * 60 * 60), now: now), "2h ago")
    }
}
