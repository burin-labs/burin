@testable import BurinCore
import Foundation
import XCTest

/// Typed-contract tests for the `gh pr view --json` decode boundary
/// (`GHPullRequestSnapshot`). These assert the decoded → `HarnACPValue`
/// projection by whole-value equality (`HarnACPValue` is `Equatable`), so the
/// contract is pinned structurally rather than by string matching. They also
/// lock the load-bearing polymorphic hedges the freeform `[String: Any]` reader
/// used to handle ad hoc: `mergeable` bool-or-string, review `author`
/// object-or-string, check `name` vs legacy `context`, and `detailsUrl` casing.
final class PRMonitorGHSnapshotTests: XCTestCase {

    private func decode(_ json: String) throws -> GHPullRequestSnapshot {
        try JSONDecoder().decode(GHPullRequestSnapshot.self, from: Data(json.utf8))
    }

    func testFullSnapshotProjectsEveryField() throws {
        let snapshot = try decode(
            """
            {
              "number": 4602,
              "title": "Typed structs sweep",
              "url": "https://example.com/pr/4602",
              "headRefName": "feature",
              "baseRefName": "main",
              "headRefOid": "abc123",
              "merged": false,
              "mergeable": "MERGEABLE",
              "updatedAt": "2026-07-12T00:00:00Z",
              "statusCheckRollup": [
                {"name": "CI", "workflowName": "build", "status": "COMPLETED",
                 "conclusion": "SUCCESS", "startedAt": "s", "completedAt": "c",
                 "detailsUrl": "https://example.com/run/1"},
                {"context": "legacy/status", "status": "COMPLETED", "conclusion": "FAILURE"}
              ],
              "reviews": [
                {"author": {"login": "octocat"}, "state": "APPROVED", "submittedAt": "t"}
              ]
            }
            """
        )

        let expected: HarnACPValue = .object([
            "pullRequestNumber": .int(4602),
            "title": .string("Typed structs sweep"),
            "url": .string("https://example.com/pr/4602"),
            "headRef": .string("feature"),
            "baseRef": .string("main"),
            "headSHA": .string("abc123"),
            "isMerged": .bool(false),
            "mergeable": .bool(true),
            "checks": .array([
                .object([
                    "name": .string("CI"),
                    "workflowName": .string("build"),
                    "status": .string("COMPLETED"),
                    "conclusion": .string("SUCCESS"),
                    "startedAt": .string("s"),
                    "completedAt": .string("c"),
                    "detailsURL": .string("https://example.com/run/1")
                ]),
                .object([
                    "name": .string("legacy/status"),
                    "workflowName": .null,
                    "status": .string("COMPLETED"),
                    "conclusion": .string("FAILURE"),
                    "startedAt": .null,
                    "completedAt": .null,
                    "detailsURL": .null
                ])
            ]),
            "reviews": .array([
                .object([
                    "author": .string("octocat"),
                    "state": .string("APPROVED"),
                    "submittedAt": .string("t")
                ])
            ]),
            "updatedAt": .string("2026-07-12T00:00:00Z")
        ])

        XCTAssertEqual(snapshot.acpValue(fallbackNumber: 1), expected)
    }

    func testMinimalSnapshotAppliesGracefulDefaults() throws {
        // `gh` omits null-valued fields; the projection must fall back exactly
        // as the old freeform reader did (fallbackNumber threads the requested PR).
        let snapshot = try decode("{}")

        let expected: HarnACPValue = .object([
            "pullRequestNumber": .int(4602),
            "title": .string("PR #4602"),
            "url": .null,
            "headRef": .string("HEAD"),
            "baseRef": .string("main"),
            "headSHA": .null,
            "isMerged": .bool(false),
            "mergeable": .null,
            "checks": .array([]),
            "reviews": .array([]),
            "updatedAt": .null
        ])

        XCTAssertEqual(snapshot.acpValue(fallbackNumber: 4602), expected)
    }

    func testMergeableAcceptsLegacyBoolAndUnknownString() throws {
        XCTAssertEqual(
            try decode("{\"mergeable\": true}").acpValue(fallbackNumber: 1).objectValue?["mergeable"],
            .bool(true)
        )
        XCTAssertEqual(
            try decode("{\"mergeable\": \"CONFLICTING\"}").acpValue(fallbackNumber: 1).objectValue?["mergeable"],
            .bool(false)
        )
        XCTAssertEqual(
            try decode("{\"mergeable\": \"UNKNOWN\"}").acpValue(fallbackNumber: 1).objectValue?["mergeable"],
            .null
        )
    }

    func testReviewAuthorAcceptsBareStringAndMissingLogin() throws {
        XCTAssertEqual(
            try decode("{\"reviews\": [{\"author\": \"ghost\", \"state\": \"COMMENTED\"}]}")
                .acpValue(fallbackNumber: 1).objectValue?["reviews"],
            .array([.object([
                "author": .string("ghost"),
                "state": .string("COMMENTED"),
                "submittedAt": .null
            ])])
        )
        // author object without a login falls back to "reviewer", matching the
        // old `?["login"] as? String ?? … ?? "reviewer"` chain.
        XCTAssertEqual(
            try decode("{\"reviews\": [{\"author\": {}}]}")
                .acpValue(fallbackNumber: 1).objectValue?["reviews"],
            .array([.object([
                "author": .string("reviewer"),
                "state": .string("COMMENTED"),
                "submittedAt": .null
            ])])
        )
    }

    func testCheckDetailsUrlCasingHedge() throws {
        // Only the upper-cased `detailsURL` spelling present — must still surface.
        XCTAssertEqual(
            try decode("{\"statusCheckRollup\": [{\"name\": \"x\", \"detailsURL\": \"u\"}]}")
                .acpValue(fallbackNumber: 1).objectValue?["checks"],
            .array([.object([
                "name": .string("x"),
                "workflowName": .null,
                "status": .string("UNKNOWN"),
                "conclusion": .null,
                "startedAt": .null,
                "completedAt": .null,
                "detailsURL": .string("u")
            ])])
        )
    }
}
