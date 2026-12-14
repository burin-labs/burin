import XCTest
@testable import BurinApp

/// Regression tests for GitConflictResolver: parse + resolve must reproduce
/// the original file minus the marker lines, restoring the line breaks the
/// markers consumed. The pre-fix assembly concatenated sections and hunk
/// bodies with no separator, gluing the surrounding lines together.
final class GitConflictResolverTests: XCTestCase {

    private func resolved(_ content: String, choices: [ConflictResolutionChoice]? = nil) -> String {
        let (sections, hunks) = GitConflictResolver.parse(content)
        return GitConflictResolver.resolve(sections: sections, hunks: hunks, choices: choices)
    }

    func testResolveRestoresNewlinesAroundHunk() {
        let content = "line1\n<<<<<<< HEAD\na\n=======\nb\n>>>>>>> other\nline2"
        XCTAssertEqual(resolved(content, choices: [.ours]), "line1\na\nline2")
        XCTAssertEqual(resolved(content, choices: [.theirs]), "line1\nb\nline2")
        XCTAssertEqual(resolved(content, choices: [.both]), "line1\na\nb\nline2")
    }

    func testResolveDefaultsToOurs() {
        let content = "line1\n<<<<<<< HEAD\na\n=======\nb\n>>>>>>> other\nline2"
        XCTAssertEqual(resolved(content), "line1\na\nline2")
    }

    func testResolvePreservesTrailingNewline() {
        let content = "line1\n<<<<<<< HEAD\na\n=======\nb\n>>>>>>> other\nline2\n"
        XCTAssertEqual(resolved(content, choices: [.ours]), "line1\na\nline2\n")
    }

    func testConflictAtFileStartAddsNoLeadingNewline() {
        let content = "<<<<<<< HEAD\na\n=======\nb\n>>>>>>> x\ntail"
        XCTAssertEqual(resolved(content, choices: [.ours]), "a\ntail")
        XCTAssertEqual(resolved(content, choices: [.theirs]), "b\ntail")
    }

    func testEmptySideResolvesToZeroLines() {
        // "ours" has no lines at all: choosing it must delete the region,
        // not leave a blank line behind.
        let content = "pre\n<<<<<<< HEAD\n=======\nb\n>>>>>>> other\npost"
        XCTAssertEqual(resolved(content, choices: [.ours]), "pre\npost")
    }

    func testBlankLineSideStaysDistinctFromEmptySide() {
        let content = "pre\n<<<<<<< HEAD\n\n=======\nb\n>>>>>>> other\npost"
        XCTAssertEqual(resolved(content, choices: [.ours]), "pre\n\npost")
    }

    func testMultipleHunksWithMixedChoices() {
        let content = """
        h
        <<<<<<< HEAD
        1a
        1b
        =======
        1c
        >>>>>>> br
        mid
        <<<<<<< HEAD
        2a
        =======
        2b
        2c
        >>>>>>> br
        tail
        """
        XCTAssertEqual(resolved(content, choices: [.theirs, .ours]), "h\n1c\nmid\n2a\ntail")
    }

    func testParseExtractsBranchNames() {
        let content = "x\n<<<<<<< feature/a\n1\n=======\n2\n>>>>>>> main\ny"
        let (_, hunks) = GitConflictResolver.parse(content)
        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(hunks[0].oursBranch, "feature/a")
        XCTAssertEqual(hunks[0].theirsBranch, "main")
        XCTAssertEqual(hunks[0].ours, "1")
        XCTAssertEqual(hunks[0].theirs, "2")
    }

    func testNoMarkersRoundTripsVerbatim() {
        let content = "just\nsome\ntext\n\nwith blanks\n"
        XCTAssertEqual(resolved(content), content)
    }

    @MainActor
    func testSessionBuildResolvedContentMatchesResolver() {
        let content = "a\n<<<<<<< HEAD\nx1\n=======\ny1\n>>>>>>> b1\nm\n<<<<<<< HEAD\nx2\n=======\ny2\n>>>>>>> b2\nz"
        let session = MergeConflictSession(content: content, filePath: "/tmp/f.txt")
        XCTAssertEqual(session.totalCount, 2)

        // Unresolved hunks default to "ours".
        XCTAssertEqual(session.buildResolvedContent(), "a\nx1\nm\nx2\nz")

        session.resolveHunk(id: session.hunks[0].id, choice: .theirs)
        session.resolveHunk(id: session.hunks[1].id, choice: .both)
        XCTAssertTrue(session.isFullyResolved)
        XCTAssertEqual(session.buildResolvedContent(), "a\ny1\nm\nx2\ny2\nz")
    }
}
