import XCTest
@testable import BurinCore

/// The artifact catalog is a bundled JSON resource with two readers (this one
/// and the Rust TUI's `burin_dir`). A packaging mistake would leave it silently
/// empty, which disables the `.burin/` marker everywhere, so the load itself is
/// worth pinning.
final class BurinArtifactCatalogTests: XCTestCase {
    func testBundledCatalogLoads() {
        XCTAssertFalse(
            BurinArtifactCatalog.artifacts.isEmpty,
            "burin-artifact-catalog.json must ship in BurinCore resources"
        )
        XCTAssertFalse(BurinArtifactCatalog.sharedContextArtifacts.isEmpty)
        XCTAssertFalse(BurinArtifactCatalog.localStateArtifacts.isEmpty)
        XCTAssertFalse(BurinArtifactCatalog.machineCacheArtifacts.isEmpty)
        XCTAssertTrue(BurinArtifactCatalog.markerHeader.hasPrefix("# Burin Code"))
        XCTAssertNotNil(BurinArtifactCatalog.burinGitignoreContents)
    }

    func testEveryRowIsWellFormed() {
        var seen = Set<String>()
        for rule in BurinArtifactCatalog.artifacts {
            XCTAssertFalse(rule.path.isEmpty)
            XCTAssertFalse(
                rule.path.hasSuffix("/"),
                "\(rule.path) encodes its kind in a trailing slash; use `kind`"
            )
            XCTAssertFalse(
                rule.path.hasPrefix("/") || rule.path.hasPrefix(".burin"),
                "\(rule.path) must be relative to `.burin/`"
            )
            XCTAssertEqual(
                rule.path.contains("*"),
                rule.kind == .pattern,
                "\(rule.path) and its kind disagree about being a glob"
            )
            XCTAssertFalse(rule.description.isEmpty, "\(rule.path) has no description")
            XCTAssertTrue(seen.insert(rule.path).inserted, "\(rule.path) is classified twice")
        }
    }

    /// Directories keep the trailing slash the setup UI and host summaries
    /// render, even though the catalog stores the bare path.
    func testDirectoryRowsRenderWithATrailingSlash() {
        let skills = BurinArtifactCatalog.sharedContextArtifacts.first { $0.path == "skills" }
        XCTAssertEqual(skills?.kind, .directory)
        XCTAssertEqual(skills?.relativePath, "skills/")
        XCTAssertEqual(skills?.displayPath, ".burin/skills/")

        let mcp = BurinArtifactCatalog.sharedContextArtifacts.first { $0.path == "mcp.json" }
        XCTAssertEqual(mcp?.kind, .file)
        XCTAssertEqual(mcp?.relativePath, "mcp.json")

        let tools = BurinArtifactCatalog.sharedContextArtifacts.first { $0.path == "tools" }
        XCTAssertEqual(tools?.kind, .directory)
        XCTAssertEqual(tools?.displayPath, ".burin/tools/")
    }

    /// Two hosts render this file, so a comment binding them is not enough.
    ///
    /// This renderer and the Rust TUI's `burin_dir::gitignore_contents` each
    /// build the marker from the same catalog. If their output ever differs by
    /// one byte, each recognizes the other's file as its own stale marker and
    /// rewrites it — a user running both would see `.burin/.gitignore` flip on
    /// every session. The checked-in golden is the shared referent; the Rust
    /// `rendered_marker_matches_the_shared_golden` asserts against the same
    /// bytes, so a divergence fails on whichever side moved.
    ///
    /// Regenerate after a catalog change:
    /// `BURIN_UPDATE_GOLDEN=1 cargo test -p burin-tui-util --test burin_dir_git_semantics`
    func testRendererMatchesTheSharedGolden() throws {
        let golden = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/BurinCore/Resources/burin-artifact-catalog.gitignore")
        let expected = try String(contentsOf: golden, encoding: .utf8)
        XCTAssertEqual(
            BurinArtifactCatalog.burinGitignoreContents,
            expected,
            "the generated marker drifted from the golden both hosts share"
        )
    }

    /// `~/.burin` never receives the marker; these names exist only there and
    /// must not imply a project-local shared artifact.
    func testHomeScopeNamesAreNotSharedContext() {
        for name in ["config.json", "flags.json"] {
            XCTAssertNil(
                BurinArtifactCatalog.sharedContextArtifacts.first { $0.path == name },
                "\(name) is a home-scope file"
            )
        }
    }
}
