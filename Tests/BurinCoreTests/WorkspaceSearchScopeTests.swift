import XCTest
@testable import BurinCore

/// Scope semantics pinned by `workspace-search-contract.harn`: `path` scopes
/// the walk, and a glob selects against each candidate's path relative to that
/// path while the `path`-prefixed spelling of the same glob selects the same
/// files.
final class WorkspaceSearchScopeTests: XCTestCase {

    /// The fixture from harn#7018, which is why bc#6865 exists: a caller who
    /// qualifies the glob with the directory they also passed as `path` must
    /// select the same file as the root-relative spelling. Both surfaces
    /// answered this differently, and the divergent one returned a confident
    /// no-match.
    func testPathQualifiedAndRootRelativeGlobsSelectTheSameFile() {
        let scope = { (glob: String) in
            WorkspaceSearchScope(root: "/w/project/src", glob: glob)
        }
        for spelling in ["registry.ts", "src/registry.ts", "./src/registry.ts"] {
            XCTAssertTrue(
                scope(spelling).selects(absolutePath: "/w/project/src/registry.ts"),
                "glob `\(spelling)` must select src/registry.ts"
            )
        }
    }

    /// Accepting the path-qualified spelling must not widen the glob into
    /// selecting every file: a sibling the pattern does not name stays out.
    func testPathQualifiedGlobStillExcludesUnnamedSiblings() {
        let scope = WorkspaceSearchScope(root: "/w/project/src", glob: "src/registry.ts")
        XCTAssertFalse(scope.selects(absolutePath: "/w/project/src/other.ts"))
        XCTAssertFalse(scope.selects(absolutePath: "/w/project/src/registry.ts.bak"))
    }

    /// A genuinely nested `src/src/...` layout stays reachable, because the
    /// caller's own spelling is kept alongside the rewrite rather than
    /// replaced by it.
    func testNestedDirectoryOfTheSameNameStaysReachable() {
        let scope = WorkspaceSearchScope(root: "/w/project/src", glob: "src/registry.ts")
        XCTAssertTrue(scope.selects(absolutePath: "/w/project/src/src/registry.ts"))
    }

    /// An extension glob selects at any depth *and* at the root. The old
    /// native backend reduced a glob to the substring after its last dot,
    /// which made `src/registry.ts` match every `.ts` file in the tree; that
    /// behavior must not survive anywhere.
    func testExtensionGlobSelectsAtRootAndAtDepth() {
        let scope = WorkspaceSearchScope(root: "/w/project", glob: "*.ts")
        XCTAssertTrue(scope.selects(absolutePath: "/w/project/top.ts"))
        XCTAssertTrue(scope.selects(absolutePath: "/w/project/src/nested/deep.ts"))
        XCTAssertFalse(scope.selects(absolutePath: "/w/project/src/nested/deep.rs"))
    }

    /// A directory-qualified glob must not degrade into "any file with this
    /// extension" — the exact failure of the extension-suffix hack.
    func testDirectoryQualifiedGlobDoesNotDegradeToExtensionMatching() {
        let scope = WorkspaceSearchScope(root: "/w/project", glob: "src/registry.ts")
        XCTAssertTrue(scope.selects(absolutePath: "/w/project/src/registry.ts"))
        XCTAssertFalse(
            scope.selects(absolutePath: "/w/project/docs/unrelated.ts"),
            "an unrelated .ts file must not be selected by a directory-qualified glob"
        )
    }

    /// A glob without a dot is a filename pattern, not a dead end. The
    /// extension hack matched nothing at all for these.
    func testDotlessGlobSelectsByName() {
        let scope = WorkspaceSearchScope(root: "/w/project", glob: "Makefile")
        XCTAssertTrue(scope.selects(absolutePath: "/w/project/Makefile"))
        XCTAssertTrue(scope.selects(absolutePath: "/w/project/sub/Makefile"))
        XCTAssertFalse(scope.selects(absolutePath: "/w/project/Makefile.in"))
    }

    /// No glob means every file under the root is a candidate.
    func testAbsentGlobSelectsEverything() {
        for glob in [nil, "", "   "] as [String?] {
            let scope = WorkspaceSearchScope(root: "/w/project", glob: glob)
            XCTAssertTrue(scope.selects(absolutePath: "/w/project/anything.bin"))
        }
    }

    /// The root-relative rewrite matches a trailing run of the root's
    /// components, because the root arrives absolute while the glob stays
    /// relative.
    func testRootRelativeRewriteMatchesTrailingComponents() {
        XCTAssertEqual(
            WorkspaceSearchScope.rootRelativeGlob("src/registry.ts", root: "/w/project/src"),
            "registry.ts"
        )
        XCTAssertEqual(
            WorkspaceSearchScope.rootRelativeGlob("project/src/a.ts", root: "/w/project/src"),
            "a.ts",
            "the longest matching run wins"
        )
        XCTAssertNil(
            WorkspaceSearchScope.rootRelativeGlob("registry.ts", root: "/w/project/src"),
            "a glob that is already root-relative has nothing to strip"
        )
        XCTAssertNil(
            WorkspaceSearchScope.rootRelativeGlob("src", root: "/w/project/src"),
            "a glob naming only the root directory is a filename pattern, not a prefix"
        )
    }
}
