import XCTest
@testable import BurinCore

/// Pins the decode contract between the `workspace/context-profile --json`
/// Harn surface and the macOS IDE inspector (issue #1512). The fixtures are
/// verbatim captures of the pipeline's real output so a shape change in the
/// resolver fails here before it reaches the UI.
final class ContextProfileSummaryTests: XCTestCase {

    /// git + GitHub remote + Rust crate — the dense end of the surface.
    private let gitHubRustJSON = """
    {
      "enabled": true,
      "profile_ids": ["git", "github", "rust"],
      "profiles": [
        {"disabled": false, "id": "git", "mcp_preset_candidates": [], "mcp_presets": [],
         "reason": "vcs=git", "skills": ["git"], "tool_groups": ["git"]},
        {"disabled": false, "id": "github", "mcp_presets": [],
         "mcp_preset_candidates": [{"id": "github", "missing_credentials": ["GITHUB_PERSONAL_ACCESS_TOKEN"], "status": "needs_credentials"}],
         "reason": "github remote `foo/bar`", "skills": ["github"], "tool_groups": ["github"]},
        {"disabled": false, "id": "rust", "mcp_preset_candidates": [], "mcp_presets": [],
         "reason": "language=rust", "skills": ["rust"], "tool_groups": ["cargo"]}
      ],
      "signals": {"source": "provided"},
      "token_delta": {"activated_bytes": 414, "activated_tokens": 104, "always_on_bytes": 767,
                      "always_on_tokens": 192, "saved_bytes": 353, "saved_tokens": 88}
    }
    """

    func testDecodesActiveProfilesWithProvenance() throws {
        let summary = try ContextProfileSummary.decode(from: gitHubRustJSON)
        XCTAssertTrue(summary.enabled)
        XCTAssertEqual(summary.profileIds, ["git", "github", "rust"])
        XCTAssertEqual(summary.profiles.count, 3)
        XCTAssertFalse(summary.isMinimalActivation)

        let github = try XCTUnwrap(summary.profiles.first { $0.id == "github" })
        XCTAssertEqual(github.reason, "github remote `foo/bar`")
        XCTAssertEqual(github.skills, ["github"])
        XCTAssertEqual(github.toolGroups, ["github"])
        XCTAssertFalse(github.disabled)

        let delta = try XCTUnwrap(summary.tokenDelta)
        XCTAssertEqual(delta.activatedTokens, 104)
        XCTAssertEqual(delta.alwaysOnTokens, 192)
        XCTAssertEqual(delta.savedTokens, 88)
    }

    func testDecodesBareFolderAsMinimalActivation() throws {
        let json = """
        {"enabled": true, "profile_ids": [], "profiles": [], "signals": {"source": ""},
         "token_delta": {"activated_tokens": 0, "always_on_tokens": 192, "saved_tokens": 192}}
        """
        let summary = try ContextProfileSummary.decode(from: json)
        XCTAssertTrue(summary.isMinimalActivation)
        XCTAssertEqual(summary.tokenDelta?.savedTokens, 192)
    }

    func testDecodesOverrideAndDisabledToggle() throws {
        let overridden = """
        {"enabled": true, "profile_ids": ["git", "rust"], "profiles": [
          {"disabled": true, "id": "github", "reason": "github remote `foo/bar`",
           "skills": ["github"], "tool_groups": ["github"], "mcp_presets": []}
        ], "token_delta": {"activated_tokens": 26, "always_on_tokens": 192, "saved_tokens": 166}}
        """
        let summary = try ContextProfileSummary.decode(from: overridden)
        XCTAssertTrue(summary.enabled)
        let github = try XCTUnwrap(summary.profiles.first)
        XCTAssertTrue(github.disabled)

        let off = """
        {"enabled": false, "profile_ids": [], "profiles": [], "token_delta": {}}
        """
        let offSummary = try ContextProfileSummary.decode(from: off)
        XCTAssertFalse(offSummary.enabled)
        XCTAssertFalse(offSummary.isMinimalActivation, "a disabled feature is not 'minimal activation'")
    }

    func testInvalidJSONThrows() {
        XCTAssertThrowsError(try ContextProfileSummary.decode(from: "not json"))
    }
}
