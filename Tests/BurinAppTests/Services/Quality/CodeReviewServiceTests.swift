import XCTest
@testable import BurinApp

@MainActor
final class CodeReviewServiceTests: XCTestCase {

    // MARK: - startReview guards

    func testStartReviewGuardsEmptyBranch() {
        let service = CodeReviewService()
        let git = GitService()
        // currentBranch defaults to ""
        service.startReview(gitService: git)
        XCTAssertFalse(service.isReviewing)
    }

    func testStartReviewGuardsMainBranch() {
        let service = CodeReviewService()
        let git = GitService()
        git.currentBranch = "main"
        service.startReview(gitService: git)
        XCTAssertFalse(service.isReviewing)
    }

    func testStartReviewGuardsPrimaryBranch() {
        let service = CodeReviewService()
        let git = GitService()
        git.currentBranch = "master"
        service.startReview(gitService: git)
        XCTAssertFalse(service.isReviewing)
    }

    func testStartReviewGuardsDetachedHead() {
        let service = CodeReviewService()
        let git = GitService()
        git.currentBranch = "HEAD"
        service.startReview(gitService: git)
        XCTAssertFalse(service.isReviewing)
    }

    func testStartReviewGuardsDoubleInvocation() {
        let service = CodeReviewService()
        let git = GitService()
        git.currentBranch = "feature/test"

        // First call sets isReviewing (even though it won't complete without a real repo)
        service.isReviewing = true
        service.startReview(gitService: git)
        // Should not create a second task
        XCTAssertTrue(service.isReviewing)
    }

    // MARK: - Banner / Cancel

    func testDismissBanner() {
        let service = CodeReviewService()
        service.showReviewBanner = true
        service.dismissBanner()
        XCTAssertFalse(service.showReviewBanner)
    }

    func testCancelReview() {
        let service = CodeReviewService()
        service.isReviewing = true
        service.cancelReview()
        XCTAssertFalse(service.isReviewing)
    }

    // MARK: - extractJSON

    func testExtractJSONPureJSON() {
        let service = CodeReviewService()
        let input = """
        {"summary": "Good code", "suggestions": []}
        """
        let result = service.extractJSON(from: input)
        XCTAssertTrue(result.hasPrefix("{"))
        XCTAssertTrue(result.hasSuffix("}"))
        XCTAssertTrue(result.contains("\"summary\""))
    }

    func testExtractJSONWithSurroundingText() {
        let service = CodeReviewService()
        let input = """
        Here is my review:

        {"summary": "Looks good", "suggestions": []}

        Hope this helps!
        """
        let result = service.extractJSON(from: input)
        XCTAssertTrue(result.hasPrefix("{"))
        XCTAssertTrue(result.hasSuffix("}"))
        // Should not include the surrounding text
        XCTAssertFalse(result.contains("Here is my review"))
        XCTAssertFalse(result.contains("Hope this helps"))
    }

    func testExtractJSONWithMarkdownFences() {
        let service = CodeReviewService()
        let input = """
        ```json
        {"summary": "Clean", "suggestions": []}
        ```
        """
        let result = service.extractJSON(from: input)
        XCTAssertTrue(result.hasPrefix("{"))
        XCTAssertTrue(result.hasSuffix("}"))
        XCTAssertFalse(result.contains("```"))
    }

    func testExtractJSONWithGenericFences() {
        let service = CodeReviewService()
        let input = "```\n{\"summary\": \"OK\", \"suggestions\": []}\n```"
        let result = service.extractJSON(from: input)
        XCTAssertTrue(result.hasPrefix("{"))
        XCTAssertTrue(result.hasSuffix("}"))
    }

    func testExtractJSONNoJSON() {
        let service = CodeReviewService()
        let input = "This response has no JSON at all."
        let result = service.extractJSON(from: input)
        // Falls back to original text when no braces found
        XCTAssertEqual(result, input)
    }

    func testExtractJSONEmptyString() {
        let service = CodeReviewService()
        let result = service.extractJSON(from: "")
        XCTAssertEqual(result, "")
    }

    // MARK: - parseReviewResponse

    func testParseValidResponse() {
        let service = CodeReviewService()
        let json = """
        {
            "summary": "Two issues found in the auth module.",
            "suggestions": [
                {
                    "filePath": "Sources/Auth.swift",
                    "lineRange": [10, 15],
                    "severity": "critical",
                    "title": "SQL injection risk",
                    "description": "User input is not sanitized",
                    "suggestedChange": "use parameterized query"
                },
                {
                    "filePath": "Sources/Auth.swift",
                    "lineRange": null,
                    "severity": "nitpick",
                    "title": "Rename variable",
                    "description": "x is not descriptive"
                }
            ]
        }
        """

        let result = service.parseReviewResponse(json, branch: "feat/auth", baseBranch: "main")

        XCTAssertEqual(result.branch, "feat/auth")
        XCTAssertEqual(result.baseBranch, "main")
        XCTAssertEqual(result.summary, "Two issues found in the auth module.")
        XCTAssertEqual(result.suggestions.count, 2)

        let first = result.suggestions[0]
        XCTAssertEqual(first.filePath, "Sources/Auth.swift")
        XCTAssertEqual(first.lineRange, [10, 15])
        XCTAssertEqual(first.severity, .critical)
        XCTAssertEqual(first.title, "SQL injection risk")
        XCTAssertEqual(first.description, "User input is not sanitized")
        XCTAssertEqual(first.suggestedChange, "use parameterized query")
        XCTAssertFalse(first.isDismissed)

        let second = result.suggestions[1]
        XCTAssertNil(second.lineRange)
        XCTAssertEqual(second.severity, .nitpick)
        XCTAssertNil(second.suggestedChange)
    }

    func testParseResponseWithMarkdownFences() {
        let service = CodeReviewService()
        let json = """
        ```json
        {"summary": "All good", "suggestions": []}
        ```
        """

        let result = service.parseReviewResponse(json, branch: "feat", baseBranch: "main")
        XCTAssertEqual(result.summary, "All good")
        XCTAssertTrue(result.suggestions.isEmpty)
    }

    func testParseResponseEmptySuggestions() {
        let service = CodeReviewService()
        let json = """
        {"summary": "No issues found.", "suggestions": []}
        """

        let result = service.parseReviewResponse(json, branch: "feat", baseBranch: "main")
        XCTAssertEqual(result.summary, "No issues found.")
        XCTAssertTrue(result.suggestions.isEmpty)
    }

    func testParseResponseMissingSummary() {
        let service = CodeReviewService()
        let json = """
        {"suggestions": [{"filePath": "a.swift", "severity": "suggestion", "title": "T", "description": "D"}]}
        """

        let result = service.parseReviewResponse(json, branch: "feat", baseBranch: "main")
        // Falls back to default summary
        XCTAssertEqual(result.summary, "Review complete.")
        XCTAssertEqual(result.suggestions.count, 1)
    }

    func testParseResponseMissingSuggestions() {
        let service = CodeReviewService()
        let json = """
        {"summary": "Clean code."}
        """

        let result = service.parseReviewResponse(json, branch: "feat", baseBranch: "main")
        XCTAssertEqual(result.summary, "Clean code.")
        XCTAssertTrue(result.suggestions.isEmpty)
    }

    func testParseResponseUnknownSeverityDefaultsToSuggestion() {
        let service = CodeReviewService()
        let json = """
        {"summary": "S", "suggestions": [{"filePath": "a.swift", "severity": "blocker", "title": "T", "description": "D"}]}
        """

        let result = service.parseReviewResponse(json, branch: "feat", baseBranch: "main")
        XCTAssertEqual(result.suggestions[0].severity, .suggestion)
    }

    func testParseResponseMissingSeverityDefaultsToSuggestion() {
        let service = CodeReviewService()
        let json = """
        {"summary": "S", "suggestions": [{"filePath": "a.swift", "title": "T", "description": "D"}]}
        """

        let result = service.parseReviewResponse(json, branch: "feat", baseBranch: "main")
        XCTAssertEqual(result.suggestions[0].severity, .suggestion)
    }

    func testParseResponseMissingFieldsUseDefaults() {
        let service = CodeReviewService()
        let json = """
        {"summary": "S", "suggestions": [{}]}
        """

        let result = service.parseReviewResponse(json, branch: "feat", baseBranch: "main")
        let s = result.suggestions[0]
        XCTAssertEqual(s.filePath, "unknown")
        XCTAssertNil(s.lineRange)
        XCTAssertEqual(s.severity, .suggestion)
        XCTAssertEqual(s.title, "Untitled")
        XCTAssertEqual(s.description, "")
        XCTAssertNil(s.suggestedChange)
    }

    func testParseInvalidJSONFallsBack() {
        let service = CodeReviewService()
        let notJson = "This is just plain text with no JSON."

        let result = service.parseReviewResponse(notJson, branch: "feat", baseBranch: "main")
        // Should fall back to raw text as summary
        XCTAssertEqual(result.summary, notJson)
        XCTAssertTrue(result.suggestions.isEmpty)
    }

    func testParseEmptyResponseFallsBack() {
        let service = CodeReviewService()
        let result = service.parseReviewResponse("", branch: "feat", baseBranch: "main")
        XCTAssertEqual(result.summary, "Review completed but no structured output was returned.")
        XCTAssertTrue(result.suggestions.isEmpty)
    }

    func testParseMalformedJSONFallsBack() {
        let service = CodeReviewService()
        let broken = "{\"summary\": \"incomplete"

        let result = service.parseReviewResponse(broken, branch: "feat", baseBranch: "main")
        // Should fall back gracefully
        XCTAssertTrue(result.suggestions.isEmpty)
        XCTAssertFalse(result.summary.isEmpty)
    }

    func testParseJSONArrayInsteadOfObjectFallsBack() {
        let service = CodeReviewService()
        let arrayJson = "[1, 2, 3]"
        let result = service.parseReviewResponse(arrayJson, branch: "feat", baseBranch: "main")
        // Not a dictionary, should fall back
        XCTAssertTrue(result.suggestions.isEmpty)
    }

    func testParseResponsePreservesBranchNames() {
        let service = CodeReviewService()
        let json = """
        {"summary": "S", "suggestions": []}
        """

        let result = service.parseReviewResponse(json, branch: "feature/my-branch", baseBranch: "develop")
        XCTAssertEqual(result.branch, "feature/my-branch")
        XCTAssertEqual(result.baseBranch, "develop")
    }

    func testParseResponseSetsTimestamp() {
        let service = CodeReviewService()
        let json = """
        {"summary": "S", "suggestions": []}
        """
        let before = Date()
        let result = service.parseReviewResponse(json, branch: "feat", baseBranch: "main")
        let after = Date()

        XCTAssertGreaterThanOrEqual(result.timestamp, before)
        XCTAssertLessThanOrEqual(result.timestamp, after)
    }

    // MARK: - truncateDiffAtFileBoundary

    func testTruncateShortDiffUnchanged() {
        let diff = "diff --git a/file.swift b/file.swift\n+added line\n"
        let result = truncateDiffAtFileBoundary(diff, maxLength: 1000)
        XCTAssertEqual(result, diff)
    }

    func testTruncateAtFileBoundary() {
        let file1 = "diff --git a/a.swift b/a.swift\n--- a/a.swift\n+++ b/a.swift\n+line1\n+line2\n"
        let file2 = "diff --git a/b.swift b/b.swift\n--- a/b.swift\n+++ b/b.swift\n+line3\n"
        let diff = file1 + file2

        // Set max length to include file1 fully but cut into file2
        let maxLength = file1.count + 10
        let result = truncateDiffAtFileBoundary(diff, maxLength: maxLength)

        // Should truncate at the file2 boundary, keeping only file1
        XCTAssertEqual(result, file1)
        XCTAssertFalse(result.contains("b.swift"))
    }

    func testTruncateWithSingleFileInRange() {
        // A diff with only one file and very long content
        let diff = "diff --git a/huge.swift b/huge.swift\n" + String(repeating: "+added line\n", count: 100)

        let result = truncateDiffAtFileBoundary(diff, maxLength: 50)
        // Only one "diff --git" at position 0, so falls back to prefix truncation
        XCTAssertEqual(result.count, 50)
        XCTAssertTrue(result.hasPrefix("diff --git"))
    }

    func testTruncateExactBoundary() {
        let diff = "diff --git a/a.swift b/a.swift\n+line\n"
        // maxLength exactly matches diff length
        let result = truncateDiffAtFileBoundary(diff, maxLength: diff.count)
        XCTAssertEqual(result, diff)
    }

    func testTruncateEmptyDiff() {
        let result = truncateDiffAtFileBoundary("", maxLength: 100)
        XCTAssertEqual(result, "")
    }

    func testTruncateMultipleFiles() {
        let file1 = "diff --git a/a.swift b/a.swift\n+a\n"
        let file2 = "diff --git a/b.swift b/b.swift\n+b\n"
        let file3 = "diff --git a/c.swift b/c.swift\n+c with lots of extra content to push past the limit\n"
        let diff = file1 + file2 + file3

        // Max length that includes file1+file2 fully but cuts into file3
        let maxLength = file1.count + file2.count + 10
        let result = truncateDiffAtFileBoundary(diff, maxLength: maxLength)

        XCTAssertTrue(result.contains("a.swift"))
        XCTAssertTrue(result.contains("b.swift"))
        XCTAssertFalse(result.contains("c.swift"))
    }
}
