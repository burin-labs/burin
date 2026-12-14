//
//  GitBlameServiceTests.swift
//  BurinAppTests
//
//  Tests for GitBlameService and BlameLine
//

import XCTest
@testable import BurinApp

final class GitBlameServiceTests: XCTestCase {

    // MARK: - BlameLine Relative Time Formatting

    func testRelativeTimeNow() {
        let result = BlameLine.formatRelativeTime(from: Date())
        // Allow "now" or "1m ago" since CI runners can be slow
        XCTAssertTrue(result == "now" || result == "1m ago", "Expected 'now' or '1m ago', got '\(result)'")
    }

    func testRelativeTimeMinutesAgo() {
        let fiveMinutesAgo = Date(timeIntervalSinceNow: -300)
        let result = BlameLine.formatRelativeTime(from: fiveMinutesAgo)
        XCTAssertEqual(result, "5m ago")
    }

    func testRelativeTimeOneMinuteAgo() {
        let oneMinAgo = Date(timeIntervalSinceNow: -60)
        let result = BlameLine.formatRelativeTime(from: oneMinAgo)
        XCTAssertEqual(result, "1m ago")
    }

    func testRelativeTimeHoursAgo() {
        let threeHoursAgo = Date(timeIntervalSinceNow: -3600 * 3)
        let result = BlameLine.formatRelativeTime(from: threeHoursAgo)
        XCTAssertEqual(result, "3h ago")
    }

    func testRelativeTimeDaysAgo() {
        let tenDaysAgo = Date(timeIntervalSinceNow: -86400 * 10)
        let result = BlameLine.formatRelativeTime(from: tenDaysAgo)
        XCTAssertEqual(result, "10d ago")
    }

    func testRelativeTimeMonthsAgo() {
        let threeMonthsAgo = Date(timeIntervalSinceNow: -86400 * 30 * 3)
        let result = BlameLine.formatRelativeTime(from: threeMonthsAgo)
        XCTAssertEqual(result, "3mo ago")
    }

    func testRelativeTimeYearsAgo() {
        let twoYearsAgo = Date(timeIntervalSinceNow: -86400 * 365 * 2)
        let result = BlameLine.formatRelativeTime(from: twoYearsAgo)
        XCTAssertEqual(result, "2y ago")
    }

    func testRelativeTimeFutureDate() {
        let future = Date(timeIntervalSinceNow: 3600)
        let result = BlameLine.formatRelativeTime(from: future)
        XCTAssertEqual(result, "now")
    }

    // MARK: - truncatedAuthor

    func testTruncatedAuthorShortName() {
        let blame = BlameLine(
            lineNumber: 1,
            commitHash: "abc123",
            author: "Alice",
            date: Date(),
            summary: "fix"
        )
        XCTAssertEqual(blame.truncatedAuthor(), "Alice")
    }

    func testTruncatedAuthorExactLength() {
        let blame = BlameLine(
            lineNumber: 1,
            commitHash: "abc123",
            author: "Alice Bobson",  // exactly 12 chars
            date: Date(),
            summary: "fix"
        )
        XCTAssertEqual(blame.truncatedAuthor(), "Alice Bobson")
    }

    func testTruncatedAuthorLongName() {
        let blame = BlameLine(
            lineNumber: 1,
            commitHash: "abc123",
            author: "Alexander Hamilton",
            date: Date(),
            summary: "fix"
        )
        let truncated = blame.truncatedAuthor()
        XCTAssertTrue(truncated.hasSuffix("\u{2026}")) // ellipsis
        XCTAssertEqual(truncated.count, 12)
    }

    func testTruncatedAuthorCustomLength() {
        let blame = BlameLine(
            lineNumber: 1,
            commitHash: "abc123",
            author: "Jessica",
            date: Date(),
            summary: "fix"
        )
        // With maxChars = 5, "Jessica" (7) should be truncated
        let truncated = blame.truncatedAuthor(5)
        XCTAssertEqual(truncated.count, 5)
        XCTAssertTrue(truncated.hasSuffix("\u{2026}"))
    }

    // MARK: - Singleton

    // MARK: - Porcelain Blame Parsing

    @MainActor
    func testParsePorcelainBlameEmpty() {
        let service = GitBlameService.shared
        let result = service.parsePorcelainBlame("")
        XCTAssertTrue(result.isEmpty)
    }

    @MainActor
    func testParsePorcelainBlameSingleEntry() {
        let service = GitBlameService.shared
        let porcelain = """
        abc1234567890 1 1 1
        author Test Author
        author-mail <test@example.com>
        author-time 1700000000
        author-tz +0000
        committer Test Author
        committer-mail <test@example.com>
        committer-time 1700000000
        committer-tz +0000
        summary Initial commit
        filename test.swift
        \tlet x = 1
        """

        let result = service.parsePorcelainBlame(porcelain)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.lineNumber, 1)
        XCTAssertEqual(result.first?.author, "Test Author")
        XCTAssertEqual(result.first?.summary, "Initial commit")
        XCTAssertEqual(result.first?.commitHash, "abc1234567890")
    }
}
