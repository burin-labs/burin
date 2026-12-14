import XCTest
@testable import BurinApp

/// Focused coverage for command-palette support helpers and ranking behavior.
final class CommandPaletteRankingTests: XCTestCase {
    func testNormalizedPrefixQueryStripsTrailingPunctuation() {
        XCTAssertEqual(normalizedCommandPalettePrefixQuery("HarnHostServer."), "harnhostserver")
        XCTAssertEqual(normalizedCommandPalettePrefixQuery(" HarnHostServer+ "), "harnhostserver")
        XCTAssertEqual(normalizedCommandPalettePrefixQuery("base system"), "basesystem")
    }

    func testPrefixRankPrefersFileStemPrefix() {
        let rank = commandPalettePrefixRank(
            for: "Sources/BurinCore/Harn/HarnHostServer+Terminal.swift",
            normalizedQuery: "harnhostserver"
        )
        XCTAssertGreaterThanOrEqual(rank, 5200)
    }

    /// Typing a specific file name should beat recency. A recent file that only
    /// weakly matches (or doesn't match at all) must not crowd out an exact hit.
    func testRankingRejectsUnrelatedHarnPromptWhenTyping() {
        let root = "/repo"
        let files = [
            "/repo/BUILD.md",
            "/repo/Sources/BurinApp/Services/ExtensionManager.swift",
            "/repo/Sources/BurinCore/Resources/pipelines/agent-base-system.harn.prompt",
            "/repo/Sources/BurinCore/Resources/pipelines/agent/bootstrap.harn.prompt"
        ]
        for query in ["extensionmanager", "extensionmana", "extensionman", "ext"] {
            let ranked = rankCommandPaletteFileMatches(
                query: query,
                rootPath: root,
                allFiles: files,
                maxResults: 10
            )
            XCTAssertEqual(
                ranked.first?.relativePath,
                "Sources/BurinApp/Services/ExtensionManager.swift",
                "query=\(query) top result should be ExtensionManager.swift, got \(ranked.map(\.relativePath))"
            )
            XCTAssertFalse(
                ranked.contains { $0.relativePath.hasSuffix(".harn.prompt") },
                "query=\(query) should reject .harn.prompt files"
            )
        }
    }

    // MARK: - computeCommandPaletteFileResults (full view logic)

    /// Exercises the exact function the command palette calls on every
    /// keystroke. Reproduces the "extensionman" bug from the screenshots:
    /// recent .harn.prompt files must NOT appear when typing an unrelated
    /// name, even though they're the most recently opened files.
    func testPaletteFileResultsEndToEndForExtensionManQuery() {
        let root = "/repo"
        let allFiles = [
            "/repo/BUILD.md",
            "/repo/CLAUDE.md",
            "/repo/README.md",
            "/repo/Sources/BurinApp/Services/ExtensionManager.swift",
            "/repo/Sources/BurinCore/Resources/pipelines/agent-base-system.harn.prompt",
            "/repo/Sources/BurinCore/Resources/pipelines/agent/bootstrap.harn.prompt",
            "/repo/Sources/BurinCore/Resources/pipelines/fill.harn.prompt"
        ]
        // The recently opened tabs from the screenshot — all .harn.prompt
        // files. ExtensionManager.swift is NOT recent.
        let recents = [
            "/repo/Sources/BurinCore/Resources/pipelines/agent-base-system.harn.prompt",
            "/repo/Sources/BurinCore/Resources/pipelines/agent/bootstrap.harn.prompt",
            "/repo/Sources/BurinCore/Resources/pipelines/fill.harn.prompt"
        ]

        // Empty query: recents first, then padding.
        let empty = computeCommandPaletteFileResults(
            query: "",
            rootPath: root,
            allFiles: allFiles,
            recentlyOpenedFiles: recents,
            maxResults: 25
        )
        let emptyPaths: [String] = empty.results.map { $0.relativePath }
        XCTAssertEqual(Array(emptyPaths.prefix(3)), [
            "Sources/BurinCore/Resources/pipelines/agent-base-system.harn.prompt",
            "Sources/BurinCore/Resources/pipelines/agent/bootstrap.harn.prompt",
            "Sources/BurinCore/Resources/pipelines/fill.harn.prompt"
        ])
        XCTAssertEqual(empty.recentPaths.count, 3)

        // Typed queries that discriminate (contain the 'x' not present in any
        // .harn.prompt path): ExtensionManager.swift wins cleanly.
        for query in ["ex", "ext", "extens", "extensionman", "extensionmanager", "  ExtensionManager  "] {
            let (results, recentPaths) = computeCommandPaletteFileResults(
                query: query,
                rootPath: root,
                allFiles: allFiles,
                recentlyOpenedFiles: recents,
                maxResults: 25
            )
            let paths: [String] = results.map { $0.relativePath }
            XCTAssertEqual(
                results.first?.relativePath,
                "Sources/BurinApp/Services/ExtensionManager.swift",
                "query=\(query) expected ExtensionManager.swift at top, got \(paths)"
            )
            XCTAssertFalse(
                results.contains { $0.relativePath.hasSuffix(".harn.prompt") },
                "query=\(query) should not include any .harn.prompt files, got \(paths)"
            )
            XCTAssertEqual(recentPaths.count, 3)
        }
    }

    /// Partial-name search uses the real project tree collected from disk.
    func testPaletteFileResultsContentHashRealRepo() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        let allFiles = collectProjectFiles(from: root)
        XCTAssertTrue(allFiles.contains { $0.hasSuffix("ContentHasher.swift") })

        let (results, _) = computeCommandPaletteFileResults(
            query: "contenthash",
            rootPath: root,
            allFiles: allFiles,
            recentlyOpenedFiles: [],
            maxResults: 25
        )
        let paths: [String] = results.map { $0.relativePath }
        XCTAssertTrue(
            paths.contains { $0.hasSuffix("ContentHasher.swift") },
            "ContentHasher.swift missing from results"
        )
    }

    /// When recent files DO match the typed query, they should appear — but
    /// ordered by fuzzy score, not by recency. Recency only tags the badge.
    func testPaletteFileResultsRecentMatchingIsScoreOrdered() {
        let root = "/p"
        let allFiles = [
            "/p/Apple.swift",
            "/p/Apricot.swift",
            "/p/Banana.swift"
        ]
        let recents = [
            "/p/Banana.swift",   // most recent, doesn't fuzzy-match "ap"
            "/p/Apricot.swift"   // second most recent
        ]
        let (results, _) = computeCommandPaletteFileResults(
            query: "ap",
            rootPath: root,
            allFiles: allFiles,
            recentlyOpenedFiles: recents,
            maxResults: 10
        )
        let paths: [String] = results.map { $0.relativePath }
        XCTAssertFalse(paths.contains("Banana.swift"))
        XCTAssertTrue(paths.contains("Apple.swift"))
        XCTAssertTrue(paths.contains("Apricot.swift"))
    }

    func testRankingPrefersExactStemPrefixOverUnrelatedDocs() {
        let root = "/tmp/project"
        let files = [
            "/tmp/project/ROADMAP_NOTES.md",
            "/tmp/project/PROGRESS_UPDATE.md",
            "/tmp/project/Sources/BurinCore/Harn/HarnHostServer.swift",
            "/tmp/project/Sources/BurinCore/Harn/HarnHostServer+Terminal.swift"
        ]

        let ranked = rankCommandPaletteFileMatches(
            query: "HarnHostServer.",
            rootPath: root,
            allFiles: files,
            maxResults: 10
        )

        XCTAssertEqual(ranked.first?.relativePath, "Sources/BurinCore/Harn/HarnHostServer.swift")
        XCTAssertTrue(
            ranked.prefix(2).contains {
                $0.relativePath == "Sources/BurinCore/Harn/HarnHostServer+Terminal.swift"
            }
        )
        XCTAssertFalse(ranked.prefix(2).contains(where: { $0.relativePath == "ROADMAP_NOTES.md" }))
    }

    func testSpaceSeparatedQueryMatchesHyphenatedFilename() {
        let root = "/tmp/project"
        let files = [
            "/tmp/project/Sources/BurinCore/Resources/pipelines/partials/agent-base-system.harn.prompt",
            "/tmp/project/Sources/BurinCore/Resources/pipelines/partials/agent-behavior.harn.prompt"
        ]

        let ranked = rankCommandPaletteFileMatches(
            query: "base system",
            rootPath: root,
            allFiles: files,
            maxResults: 10
        )

        XCTAssertEqual(
            ranked.first?.relativePath,
            "Sources/BurinCore/Resources/pipelines/partials/agent-base-system.harn.prompt"
        )
    }
}
