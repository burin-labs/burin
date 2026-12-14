import Foundation
import XCTest
@testable import BurinApp

final class NewProjectFolderTests: XCTestCase {
    func testFolderNameUsesTheNameThePromptGives() {
        XCTAssertEqual(NewProjectFolder.folderName(for: "Create a Next.js app called MyDashboard"), "mydashboard")
        XCTAssertEqual(NewProjectFolder.folderName(for: "Set up a Python Flask API with SQLite"), "python-flask-api")
        XCTAssertEqual(NewProjectFolder.folderName(for: "make a new project"), "new-project")
    }

    /// A prompt that names an existing folder must never write into it.
    func testCreateNeverReusesAnExistingFolder() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("new-project-folder-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: parent) }
        let existing = (parent as NSString).appendingPathComponent("mydashboard")
        try FileManager.default.createDirectory(atPath: existing, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: (existing as NSString).appendingPathComponent("keep.txt"), contents: Data())

        let created = try NewProjectFolder.create(for: "Create an app called MyDashboard", in: parent)

        XCTAssertEqual(created, (parent as NSString).appendingPathComponent("mydashboard-2"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: created), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: existing), ["keep.txt"])
    }
}
