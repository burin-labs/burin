import XCTest
@testable import BurinApp

final class FileTreePathTests: XCTestCase {
    func testRelativePathUsesRootBoundaryForCaptionsAndCopyPath() {
        XCTAssertEqual(FileTreePath.relative("/tmp/A.swift", to: "/"), "tmp/A.swift")
        XCTAssertEqual(FileTreePath.relative("/project/Sources/A.swift", to: "/project"), "Sources/A.swift")
        XCTAssertNil(FileTreePath.relative("/project-other/A.swift", to: "/project"))
    }
}
