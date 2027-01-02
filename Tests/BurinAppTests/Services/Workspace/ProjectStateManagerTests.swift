import XCTest
@testable import BurinApp
import BurinCore

@MainActor
final class ProjectStateManagerTests: XCTestCase {
    /// The first choice in a fresh project creates Burin's folder, and with it
    /// the rules that keep the folder out of Git.
    func testOnlyAChosenLanguageIsWrittenAndGitDoesNotSeeIt() throws {
        let project = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("burin-project-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let burin = project.appendingPathComponent(".burin")
        let file = project.appendingPathComponent("build.conf").path

        let state = ProjectStateManager()
        state.configure(projectRoot: project.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: burin.path), "nothing was chosen yet")

        state.setLanguageOverride(forFile: file, languageId: "python")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: burin.path).sorted(), [".gitignore", "project-state.json"]
        )
        XCTAssertEqual(
            try String(contentsOf: burin.appendingPathComponent(".gitignore"), encoding: .utf8),
            try XCTUnwrap(BurinGitignoreManager.burinGitignoreContents)
        )

        let reopened = ProjectStateManager()
        reopened.configure(projectRoot: project.path)
        XCTAssertEqual(reopened.languageOverride(forFile: file), "python")
    }
}
