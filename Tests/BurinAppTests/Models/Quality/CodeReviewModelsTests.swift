import XCTest
@testable import BurinApp

final class CodeReviewModelsTests: XCTestCase {

    // MARK: - ReviewSeverity

    func testSeverityDecodesFromString() throws {
        let json = Data("\"critical\"".utf8)
        let decoded = try JSONDecoder().decode(ReviewSeverity.self, from: json)
        XCTAssertEqual(decoded, .critical)
    }

    func testSeverityInvalidStringFails() {
        let json = Data("\"blocker\"".utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(ReviewSeverity.self, from: json))
    }

    // MARK: - ReviewSuggestion

    func testSuggestionCodableWithNils() throws {
        let original = ReviewSuggestion(
            filePath: "f.swift",
            lineRange: nil,
            severity: .nitpick,
            title: "T",
            description: "D",
            suggestedChange: nil
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ReviewSuggestion.self, from: data)

        XCTAssertNil(decoded.lineRange)
        XCTAssertNil(decoded.suggestedChange)
    }

    // MARK: - CodeReviewResult

    private func makeSuggestions() -> [ReviewSuggestion] {
        [
            ReviewSuggestion(filePath: "a.swift", lineRange: [1, 5], severity: .critical, title: "Bug", description: "Crash", suggestedChange: nil),
            ReviewSuggestion(filePath: "a.swift", lineRange: [10, 12], severity: .suggestion, title: "Improve", description: "Better", suggestedChange: "code"),
            ReviewSuggestion(filePath: "b.swift", lineRange: nil, severity: .nitpick, title: "Style", description: "Naming", suggestedChange: nil),
            ReviewSuggestion(filePath: "b.swift", lineRange: [3, 3], severity: .critical, title: "Security", description: "Injection", suggestedChange: "fix"),
            ReviewSuggestion(filePath: "c.swift", lineRange: nil, severity: .suggestion, title: "Perf", description: "Slow", suggestedChange: nil)
        ]
    }

    private func makeResult(suggestions: [ReviewSuggestion]? = nil) -> CodeReviewResult {
        CodeReviewResult(
            branch: "feature/review",
            baseBranch: "main",
            suggestions: suggestions ?? makeSuggestions(),
            summary: "Overall looks good with some issues.",
            timestamp: Date()
        )
    }

    func testActiveSuggestions() {
        var result = makeResult()
        XCTAssertEqual(result.activeSuggestions.count, 5)

        result.suggestions[0].isDismissed = true
        XCTAssertEqual(result.activeSuggestions.count, 4)

        result.suggestions[1].isDismissed = true
        result.suggestions[2].isDismissed = true
        XCTAssertEqual(result.activeSuggestions.count, 2)
    }

    func testDismissedCount() {
        var result = makeResult()
        XCTAssertEqual(result.dismissedCount, 0)

        result.suggestions[0].isDismissed = true
        result.suggestions[3].isDismissed = true
        XCTAssertEqual(result.dismissedCount, 2)
    }

    func testCriticalCount() {
        let result = makeResult()
        XCTAssertEqual(result.criticalCount, 2) // a.swift bug + b.swift security
    }

    func testSuggestionCount() {
        let result = makeResult()
        XCTAssertEqual(result.suggestionCount, 2) // a.swift improve + c.swift perf
    }

    func testNitpickCount() {
        let result = makeResult()
        XCTAssertEqual(result.nitpickCount, 1) // b.swift style
    }

    func testSeverityCountsExcludeDismissed() {
        var result = makeResult()

        // Dismiss one critical
        result.suggestions[0].isDismissed = true
        XCTAssertEqual(result.criticalCount, 1)

        // Dismiss the nitpick
        result.suggestions[2].isDismissed = true
        XCTAssertEqual(result.nitpickCount, 0)
    }

    func testGroupedByFile() {
        let result = makeResult()
        let grouped = result.groupedByFile

        // Should have 3 file groups (a.swift, b.swift, c.swift), sorted alphabetically
        XCTAssertEqual(grouped.count, 3)
        XCTAssertEqual(grouped[0].filePath, "a.swift")
        XCTAssertEqual(grouped[1].filePath, "b.swift")
        XCTAssertEqual(grouped[2].filePath, "c.swift")

        XCTAssertEqual(grouped[0].suggestions.count, 2) // 2 suggestions for a.swift
        XCTAssertEqual(grouped[1].suggestions.count, 2) // 2 for b.swift
        XCTAssertEqual(grouped[2].suggestions.count, 1) // 1 for c.swift
    }

    func testGroupedByFileExcludesFullyDismissedFiles() {
        var result = makeResult()

        // Dismiss all suggestions for c.swift (only has 1)
        result.suggestions[4].isDismissed = true

        let grouped = result.groupedByFile
        XCTAssertEqual(grouped.count, 2) // c.swift excluded
        XCTAssertEqual(grouped[0].filePath, "a.swift")
        XCTAssertEqual(grouped[1].filePath, "b.swift")
    }

    func testGroupedByFileKeepsPartiallyDismissedFiles() {
        var result = makeResult()

        // Dismiss one of two suggestions for a.swift
        result.suggestions[0].isDismissed = true

        let grouped = result.groupedByFile
        XCTAssertEqual(grouped.count, 3) // a.swift still included
        XCTAssertEqual(grouped[0].filePath, "a.swift")
        // The group still contains both suggestions (view filters at render time)
        XCTAssertEqual(grouped[0].suggestions.count, 2)
    }

    func testGroupedByFileEmptyWhenAllDismissed() {
        var result = makeResult()
        for i in result.suggestions.indices {
            result.suggestions[i].isDismissed = true
        }

        XCTAssertTrue(result.groupedByFile.isEmpty)
    }

    func testEmptyResult() {
        let result = CodeReviewResult(
            branch: "feat",
            baseBranch: "main",
            suggestions: [],
            summary: "No issues found.",
            timestamp: Date()
        )

        XCTAssertEqual(result.activeSuggestions.count, 0)
        XCTAssertEqual(result.criticalCount, 0)
        XCTAssertEqual(result.suggestionCount, 0)
        XCTAssertEqual(result.nitpickCount, 0)
        XCTAssertEqual(result.dismissedCount, 0)
        XCTAssertTrue(result.groupedByFile.isEmpty)
    }

}
