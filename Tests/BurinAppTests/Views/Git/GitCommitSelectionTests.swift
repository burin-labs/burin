@testable import BurinApp
import XCTest

final class GitCommitSelectionTests: XCTestCase {
    private func change(_ path: String, staged: Bool) -> GitFileChange {
        GitFileChange(path: path, status: .modified, isStaged: staged)
    }

    func testEachSideOfAPartlyStagedFileIsItsOwnRow() {
        let staged = GitCommitSelection(change("a.swift", staged: true))
        XCTAssertNotEqual(staged, GitCommitSelection(change("a.swift", staged: false)))
        XCTAssertNotEqual(staged, GitCommitSelection(change("b.swift", staged: true)))
    }

    func testSelectionFollowsAFileAcrossTheIndex() {
        let selection = GitCommitSelection(change("a.swift", staged: false))
        let both = [change("a.swift", staged: true), change("a.swift", staged: false)]
        XCTAssertEqual(selection.following(both), selection)
        XCTAssertEqual(selection.following([change("a.swift", staged: true)])?.isStaged, true)
        XCTAssertNil(selection.following([change("b.swift", staged: false)]))
    }
}
