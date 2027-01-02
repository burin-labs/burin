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

    // MARK: - What one review takes

    private func file(_ name: String, _ content: String = "+line\n") -> String {
        "diff --git a/\(name) b/\(name)\n--- a/\(name)\n+++ b/\(name)\n\(content)"
    }

    func testADiffUpToTheLimitGoesWholeAndWithoutANote() {
        let diff = file("a.swift") + file("b.swift")
        for limit in [diff.count, diff.count + 1] {
            let review = DiffReview(diff, limit: limit)
            XCTAssertEqual(review.diff, diff)
            XCTAssertEqual(review.note, "")
        }
        XCTAssertEqual(DiffReview("").diff, "")
        XCTAssertEqual(DiffReview("").note, "")
    }

    func testALargeFileIsLeftOutWholeAndNamedAndTheFilesAfterItStillGo() {
        let small = file("a b.swift"), last = file("c.swift")
        let diff = small + file("big.swift", String(repeating: "+added\n", count: 100)) + last
        let review = DiffReview(diff, limit: small.count + last.count)
        XCTAssertEqual(review.diff, small + last)
        XCTAssertTrue(review.note.hasSuffix(": big.swift"), review.note)
    }

    func testASingleFileThatIsTooLargeIsCutAfterAWholeLineAndNamed() {
        let review = DiffReview(file("huge.swift", String(repeating: "+added line\n", count: 100)), limit: 100)
        XCTAssertLessThanOrEqual(review.diff.count, 100)
        XCTAssertTrue(review.diff.hasPrefix("diff --git a/huge.swift"))
        XCTAssertTrue(review.diff.hasSuffix("+added line\n"), review.diff)
        XCTAssertTrue(review.note.hasSuffix(": huge.swift"), review.note)
    }

    func testWindowsLineEndsAndADiffInsideAFileDoNotMoveTheBoundaries() {
        let windows = file("a.swift", "+one\r\n+two\r\n"), quoted = file("b.md", "+diff --git a/x b/x\n")
        let review = DiffReview(windows + quoted + file("c.swift"), limit: windows.unicodeScalars.count + quoted.count)
        XCTAssertEqual(review.diff, windows + quoted)
        XCTAssertTrue(review.note.hasSuffix(": c.swift"), review.note)
    }

    func testManyLeftOutFilesAreCounted() {
        let small = file("a.swift")
        let others = (1...12).map { file("large\($0).swift", String(repeating: "+x\n", count: 50)) }.joined()
        let review = DiffReview(small + others, limit: small.count)
        XCTAssertEqual(review.diff, small)
        XCTAssertTrue(review.note.hasSuffix("large10.swift, … (+2)"), review.note)
    }
}
