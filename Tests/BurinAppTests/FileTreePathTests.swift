import XCTest
@testable import BurinApp

final class FileTreePathTests: XCTestCase {
    func testRelativePathUsesRootBoundaryForCaptionsAndCopyPath() {
        XCTAssertEqual(FileTreePath.relative("/tmp/A.swift", to: "/"), "tmp/A.swift")
        XCTAssertEqual(FileTreePath.relative("/project/Sources/A.swift", to: "/project"), "Sources/A.swift")
        XCTAssertNil(FileTreePath.relative("/project-other/A.swift", to: "/project"))
    }

    func testAFileOfAProjectIsFoundThroughLinksAndKeepsItsOwnName() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent("FileTreePath-\(UUID().uuidString)").path
        defer { try? files.removeItem(atPath: base) }
        try files.createDirectory(atPath: base + "/real/team", withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: base + "/linked", withDestinationPath: base + "/real")
        try files.createSymbolicLink(atPath: base + "/real/.env", withDestinationPath: base + "/real/team/open.txt")
        for (project, other) in [("/real", "/linked"), ("/linked", "/real"), ("/real", "/real")] {
            for name in ["/team/plan.txt", "/.env"] {
                XCTAssertEqual(FileTreePath.spelled(base + other + name, from: base + project), base + project + name)
            }
            XCTAssertNil(FileTreePath.spelled(base + "/plan.txt", from: base + project))
        }
    }
}
