import XCTest
@testable import BurinApp

/// Focused coverage for command-palette support helpers and ranking behavior.
final class CommandPaletteRankingTests: XCTestCase {
    func testNormalizedPrefixQueryStripsTrailingPunctuation() {
        XCTAssertEqual(normalizedCommandPalettePrefixQuery("HarnHostServer."), "harnhostserver")
        XCTAssertEqual(normalizedCommandPalettePrefixQuery(" HarnHostServer+ "), "harnhostserver")
        XCTAssertEqual(normalizedCommandPalettePrefixQuery("base system"), "basesystem")
    }

    func testPrefixRankPrefersFileStemPrefix() throws {
        let index = PathFuzzyIndex(paths: ["Sources/BurinCore/Harn/HarnHostServer+Terminal.swift"])
        let query = try XCTUnwrap(index.prepare("harnhostserver"))
        let rank = commandPalettePrefixRank(for: index.entries[0], in: index, normalizedQuery: query)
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
                index: CommandPaletteFileIndex(rootPath: root, files: files),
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
            index: CommandPaletteFileIndex(rootPath: root, files: allFiles),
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
                index: CommandPaletteFileIndex(rootPath: root, files: allFiles),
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
            index: CommandPaletteFileIndex(rootPath: root, files: allFiles),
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
            index: CommandPaletteFileIndex(rootPath: root, files: allFiles),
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
            index: CommandPaletteFileIndex(rootPath: root, files: files),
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
            index: CommandPaletteFileIndex(rootPath: root, files: files),
            maxResults: 10
        )

        XCTAssertEqual(
            ranked.first?.relativePath,
            "Sources/BurinCore/Resources/pipelines/partials/agent-base-system.harn.prompt"
        )
    }

    // MARK: - Ranking contract

    private struct Golden {
        let query: String
        let files: [Int]
        let scores: [Int]
        let firstMatch: [Int]

        init(_ query: String, _ files: [Int], _ scores: [Int], _ firstMatch: [Int]) {
            self.query = query
            self.files = files
            self.scores = scores
            self.firstMatch = firstMatch
        }
    }

    /// Order, scores, and highlighted characters recorded from the scorer that
    /// compared `Character` arrays, before paths were indexed. A deliberate
    /// ranking change updates these; a speedup must not.
    func testRankingMatchesRecordedResults() {
        let paths = Self.goldenPaths.split(separator: "\n").map { "/repo/" + $0 }
        let index = CommandPaletteFileIndex(rootPath: "/repo", files: paths)
        for golden in Self.goldens {
            let ranked = rankCommandPaletteFileMatches(query: golden.query, index: index, maxResults: 6)
            XCTAssertEqual(ranked.map(\.path), golden.files.map { paths[$0] }, "query=\(golden.query)")
            XCTAssertEqual(ranked.map(\.score), golden.scores, "query=\(golden.query)")
            XCTAssertEqual(ranked.first?.matchedIndices ?? [], golden.firstMatch, "query=\(golden.query)")
        }
    }

    private static let goldenPaths = """
        README.md
        Package.swift
        AGENTS.md
        Sources/AGENTS.md
        Sources/BurinApp/Views/Editor/Shell/EditorView.swift
        Sources/BurinApp/Views/Editor/Shell/EditorView+Handlers.swift
        Sources/BurinApp/Views/Editor/Shell/EditorActions.swift
        Sources/BurinApp/Views/Editor/Core/SplitEditorView.swift
        Sources/BurinApp/Views/Editor/Core/CodeEditorView+Body.swift
        Sources/BurinApp/Views/Editor/Gutter/MinimapView.swift
        Sources/BurinApp/Views/Search/CommandPalette/CommandPaletteView.swift
        Sources/BurinApp/Services/Indexing/PathFuzzyScorer.swift
        Sources/BurinApp/Services/Quality/CommandSafetyRunner.swift
        Sources/BurinCore/Harn/HarnHostServer.swift
        Sources/BurinCore/Harn/HarnHostServer+Terminal.swift
        Sources/BurinCore/Resources/pipelines/partials/agent-base-system.harn.prompt
        Sources/BurinCore/Resources/pipelines/lib/tools/annotations.harn
        Tests/BurinAppTests/Search/CommandPaletteRankingTests.swift
        crates/burin-tui/Cargo.toml
        crates/burin-tui/src/main.rs
        crates/burin-tui/src/editor/mod.rs
        editor-extension/package.json
        editor-extension/src/index.ts
        docs/reference/editor-shortcuts.md
        docs/Résumé/naïve-notes.md
        docs/日本語/ガイド.md
        web/src/components/Foo.tsx
        web/src/components/foo.tsx
        web/x.tar.gz
        web/noext
        """

    private static let goldens = [
        Golden("", [2, 0, 29, 28, 1, 25], [1, 1, 1, 1, 1, 1], []),
        Golden(".", [2, 0, 29, 28, 1, 25], [1, 1, 1, 1, 1, 1], []),
        Golden("e", [23, 4, 6, 5, 22, 21], [5466, 5448, 5445, 5439, 3368, 3365], [15]),
        Golden("ed", [23, 4, 6, 5, 21, 22], [5466, 5448, 5445, 5439, 1871, 1871], [15, 16]),
        Golden("edit", [23, 4, 6, 5, 21, 22], [5466, 5448, 5445, 5439, 1871, 1871], [15, 16, 17, 18]),
        Golden("editorview", [4, 5, 7, 8, 9], [5448, 5439, 3339, 3336, 177], [36, 37, 38, 39, 40, 41, 42, 43, 44, 45]),
        Golden("EditorView", [4, 5, 7, 8, 9], [5448, 5439, 3339, 3336, 177], [36, 37, 38, 39, 40, 41, 42, 43, 44, 45]),
        Golden("edvw", [4, 5, 7, 8, 9, 10], [165, 162, 132, 131, 77, 47], [36, 37, 42, 45]),
        Golden("srccompfoo", [26, 27], [233, 233], [4, 5, 6, 8, 9, 10, 11, 19, 20, 21]),
        Golden("CSR", [12, 19, 20, 7, 24, 23], [583, 534, 529, 92, 84, 81], [34, 41, 47]),
        Golden("base system", [15], [214], [8, 47, 55, 56, 58, 59, 60, 61, 62, 63]),
        Golden("HarnHostServer.", [13, 14], [5457, 5448], [23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36]),
        Golden("readme", [0, 9, 10], [5491, 95, 37], [0, 1, 2, 3, 4, 5]),
        Golden("main.rs", [19], [226], [21, 22, 23, 24, 26, 27]),
        Golden("mod", [20, 24, 10], [5466, 51, 25], [28, 29, 30]),
        Golden("ts", [2, 3, 23, 13, 14, 17], [3387, 3379, 3352, 3350, 3341, 3317], [4, 5]),
        Golden("json", [21], [3363], [25, 26, 27, 28]),
        Golden("agntsys", [15], [206], [47, 48, 50, 51, 58, 59, 60]),
        Golden("cmdpal", [17, 10], [196, 196], [27, 30, 33, 34, 35, 36]),
        Golden("é", [24], [1868], [6]),
        Golden("naive", [4, 9, 5, 7, 8, 10], [81, 80, 79, 78, 78, 66], [12, 13, 38, 42, 44]),
        Golden("naïve", [24], [5474], [12, 13, 14, 15, 16]),
        Golden("日本", [25], [1880], [5, 6]),
        Golden("toml", [18, 17, 10], [3367, 62, 46], [23, 24, 25, 26]),
        Golden("noext", [29, 22], [10491, 91], [4, 5, 6, 7, 8]),
        Golden("x", [28, 29, 22, 26, 27, 21], [5488, 3388, 3367, 3368, 3368, 1863], [4]),
        Golden("tar", [28, 17, 16, 19, 18, 15], [3386, 513, 96, 79, 77, 73], [6, 7, 8]),
        Golden("qqq", [], [], []),
        Golden("stgvw", [9], [96], [0, 26, 30, 44, 47]),
        Golden("edshcts", [23, 6], [208, 127], [15, 16, 22, 23, 27, 29, 30])
    ]
}
