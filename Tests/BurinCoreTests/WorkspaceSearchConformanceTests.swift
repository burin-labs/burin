//
//  WorkspaceSearchConformanceTests.swift
//  BurinCoreTests
//
//  One request set, every qualifying backend, identical answers.
//
//  Search used to run on whichever of several backends happened to be
//  installed, each interpreting the request its own way: one honored the
//  glob, one ignored it, one reduced it to a file extension after the last
//  dot; one matched a regular expression and one matched literal text; one
//  read the repository's ignore files and one read the user's personal ones
//  too. The same question got different answers on different machines, and
//  nothing in the code said they were supposed to agree.
//
//  These cases say it. Each request runs through the production parameter
//  parsing once and is then executed by each backend, and the answers must
//  match. Expected sets are also asserted outright, so two backends that
//  both broke the same way still fail rather than agreeing on nothing.
//

import XCTest
import AcceptanceSupport
@testable import BurinCore

final class WorkspaceSearchConformanceTests: XCTestCase {

    private var root: String!
    private var executor: CoreToolExecutor!

    /// The fixture deliberately contains both a `.gitignore` and an
    /// `.ignore`. The contract honors the first and not the second, and only
    /// a tree containing both can tell a backend that gets this right from
    /// one that happens to read no ignore files at all.
    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = (NSTemporaryDirectory() as NSString).standardizingPath
        root = (base as NSString).appendingPathComponent("burin-search-conformance-\(UUID().uuidString)")

        try write(".gitignore", "ignored-by-git.txt\nbuild-output/\nsrc/ignored-in-src.ts\n")
        try write(".ignore", "ignored-by-rgignore.txt\n")
        try write("visible.txt", "needle here\n")
        try write("ignored-by-git.txt", "needle here\n")
        try write("ignored-by-rgignore.txt", "needle here\n")
        try write("build-output/gen.txt", "needle here\n")
        try write("src/alpha.ts", "needle here\n")
        try write("src/beta.js", "needle here\n")
        try write("src/ignored-in-src.ts", "needle here\n")
        try write("src/nested/gamma.ts", "needle here\n")

        _ = try? TestProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["git", "init", "-q", root],
            timeout: 10
        )
        // Written after `git init` because it lives inside `.git`. Local
        // repository configuration is deliberately outside the policy, so
        // this file must still be searched — and it is the case that tells a
        // backend honoring the committed ignore set apart from one honoring
        // every ignore mechanism git happens to support.
        try write(".git/info/exclude", "excluded-by-info.txt\n")
        try write("excluded-by-info.txt", "needle here\n")
        executor = CoreToolExecutor(projectRoot: root)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
        super.tearDown()
    }

    private func write(_ relative: String, _ contents: String) throws {
        let path = (root as NSString).appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    // MARK: - The matrix

    func testRootSearchHonorsGitignoreAndIgnoresRgignore() throws {
        try assertConformance(
            ["pattern": "needle"],
            expectedPaths: [
                "excluded-by-info.txt",
                "ignored-by-rgignore.txt",
                "src/alpha.ts",
                "src/beta.js",
                "src/nested/gamma.ts",
                "visible.txt"
            ]
        )
    }

    /// The case that settles `--no-ignore-parent`. Searching a subdirectory
    /// must still honor the repository root's `.gitignore`, which from
    /// `src/`'s point of view is a *parent* ignore file. A backend that
    /// disabled parent traversal would return `src/ignored-in-src.ts` here.
    func testSubdirectorySearchStillHonorsTheRepositoryRootGitignore() throws {
        try assertConformance(
            ["pattern": "needle", "path": "src"],
            expectedPaths: ["src/alpha.ts", "src/beta.js", "src/nested/gamma.ts"]
        )
    }

    /// The glob selects; it does not un-ignore. ripgrep's own `-g` flag is an
    /// override that outranks `.gitignore`, so a backend that forwarded the
    /// glob to it would return `src/ignored-in-src.ts` here while the native
    /// walk excluded it. That divergence is why the glob is applied by the
    /// scope for both backends rather than delegated to either one.
    func testGlobSelectsWithoutOverridingTheIgnorePolicy() throws {
        try assertConformance(
            ["pattern": "needle", "path": "src", "file_glob": "*.ts"],
            expectedPaths: ["src/alpha.ts", "src/nested/gamma.ts"]
        )
    }

    /// The harn#7018 defect, in its Burin spelling: a caller who qualifies the
    /// glob with the same directory they passed as `path` means the same files.
    func testPathPrefixedGlobSpellingSelectsTheSameFiles() throws {
        try assertConformance(
            ["pattern": "needle", "path": "src", "file_glob": "src/*.ts"],
            expectedPaths: ["src/alpha.ts", "src/nested/gamma.ts"]
        )
    }

    func testCaseInsensitiveRequestMatchesRegardlessOfBackend() throws {
        try assertConformance(
            ["pattern": "NEEDLE", "case_insensitive": true],
            expectedPaths: [
                "excluded-by-info.txt",
                "ignored-by-rgignore.txt",
                "src/alpha.ts",
                "src/beta.js",
                "src/nested/gamma.ts",
                "visible.txt"
            ]
        )
    }

    func testCaseSensitiveRequestIsCaseSensitiveOnEveryBackend() throws {
        try assertConformance(["pattern": "NEEDLE"], expectedPaths: [])
        for result in try bothBackends(["pattern": "NEEDLE"]) {
            XCTAssertGreaterThan(
                result.filesSearched, 0,
                "\(result.backend) reported no files searched; that is a scoping failure, not a content miss"
            )
        }
    }

    /// The distinction the whole issue turns on. Both of these find nothing,
    /// and they are not the same outcome: the first examined files and the
    /// text was not there, the second examined nothing at all.
    func testZeroCandidatesIsDistinguishableFromZeroMatches() throws {
        for result in try bothBackends(["pattern": "definitely-absent-token"]) {
            XCTAssertTrue(result.matches.isEmpty, result.backend)
            XCTAssertGreaterThan(result.filesSearched, 0, result.backend)
        }
        for result in try bothBackends(["pattern": "needle", "file_glob": "*.no-such-extension"]) {
            XCTAssertTrue(result.matches.isEmpty, result.backend)
            XCTAssertEqual(
                result.filesSearched, 0,
                "\(result.backend) must report an empty candidate set as zero files searched"
            )
        }
    }

    func testRenderedProseNamesTheEmptyCandidateSetRatherThanClaimingNoMatch() throws {
        let result = executor.workspaceSearch(["pattern": "needle", "file_glob": "*.no-such-extension"])
        let prose = result.rendered(pattern: "needle")
        XCTAssertTrue(prose.contains("No files to search"), prose)
        XCTAssertFalse(prose.contains("No matches found"), prose)
    }

    /// A two-backend comparison that quietly ran one backend proves nothing,
    /// and every case above would still pass in that state. This names which
    /// backends actually answered, so the matrix cannot degrade into a single
    /// arm agreeing with itself without the suite saying so.
    func testTheMatrixActuallyExercisesEveryInstalledBackend() throws {
        let backends = try bothBackends(["pattern": "needle"]).map(\.backend)
        XCTAssertTrue(backends.contains("native"), "native backend must always be exercised")
        if ExecutableResolver.resolve("rg") != nil {
            XCTAssertTrue(
                backends.contains("ripgrep"),
                "ripgrep is installed on this machine, so the comparison must include it; got \(backends)"
            )
        } else {
            throw XCTSkip("ripgrep is not installed; the cross-backend comparison did not run here")
        }
    }

    // MARK: - Harness

    /// Every backend that qualifies to run a search on this machine. ripgrep
    /// drops out when it is not installed; the native walk always qualifies.
    private func bothBackends(_ input: [String: Any]) throws -> [WorkspaceSearchResult] {
        var results = [executor.workspaceSearch(input, backend: .native)]
        if ExecutableResolver.resolve("rg") != nil {
            results.append(executor.workspaceSearch(input, backend: .ripgrep))
        }
        for result in results {
            XCTAssertNil(result.failure, "\(result.backend): \(result.failure ?? "")")
        }
        return results
    }

    private func assertConformance(
        _ input: [String: Any],
        expectedPaths: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let results = try bothBackends(input)
        for result in results {
            let paths = result.matches.map(\.path).sorted()
            XCTAssertEqual(
                paths, expectedPaths.sorted(),
                "\(result.backend) selected a different file set", file: file, line: line
            )
            XCTAssertEqual(
                result.filesSearched, results[0].filesSearched,
                "\(result.backend) disagrees with \(results[0].backend) on files searched",
                file: file, line: line
            )
        }
    }
}
