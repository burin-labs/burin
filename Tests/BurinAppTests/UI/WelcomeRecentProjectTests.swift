import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class WelcomeRecentProjectTests: XCTestCase {
    /// A tap gesture would open the project for the mouse only.
    func testARecentProjectIsAButtonBesideItsRemoveButton() throws {
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("welcome-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storage) }
        let recents = RecentProjectsManager(storageURL: storage.appendingPathComponent("recent-projects.json"))
        recents.recentProjects = [.init(path: "/tmp/sample-project", name: "sample-project", lastOpened: Date())]
        var opened: [String] = []
        let welcome = WelcomeScreenView(
            colors: .builtIn(pack: .cornflowerGarden, scheme: .dark), recentProjects: recents,
            onOpenFolder: {}, onOpenProject: { opened.append($0) }
        )

        try welcome.inspect().find(button: "sample-project").tap()

        XCTAssertEqual(opened, ["/tmp/sample-project"])
        XCTAssertEqual(recents.recentProjects.count, 1, "Opening must not remove the project")
    }
}
