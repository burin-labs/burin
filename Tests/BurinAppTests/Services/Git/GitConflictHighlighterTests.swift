import XCTest
@testable import BurinApp

final class GitConflictHighlighterTests: XCTestCase {
    func testDetectsConflictMarkers() {
        let text = """
        some code
        <<<<<<< HEAD
        local changes
        =======
        remote changes
        >>>>>>> branch-name
        more code
        """
        XCTAssertTrue(GitConflictResolver.hasConflictMarkers(text))
        XCTAssertEqual(GitConflictHighlighter.conflictCount(text), 1)
    }

    func testNoConflictMarkers() {
        let text = "just regular code\nno conflicts here"
        XCTAssertFalse(GitConflictResolver.hasConflictMarkers(text))
        XCTAssertEqual(GitConflictHighlighter.conflictCount(text), 0)
    }

    func testMultipleConflicts() {
        let text = """
        <<<<<<< HEAD
        first local
        =======
        first remote
        >>>>>>> branch
        between
        <<<<<<< HEAD
        second local
        =======
        second remote
        >>>>>>> branch
        """
        XCTAssertTrue(GitConflictResolver.hasConflictMarkers(text))
        XCTAssertEqual(GitConflictHighlighter.conflictCount(text), 2)
    }

    func testPartialMarkersNotDetected() {
        let text = "<<<<<<< without closing"
        XCTAssertFalse(GitConflictResolver.hasConflictMarkers(text))
    }
}
