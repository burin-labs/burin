import XCTest
import AcceptanceSupport
@testable import BurinCore

final class ToolGatingTests: XCTestCase {

    private var tempDir: String!
    private var executor: CoreToolExecutor!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = (NSTemporaryDirectory() as NSString).standardizingPath
        tempDir = (base as NSString).appendingPathComponent("burin-gate-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        // Search consults the repository's ignore set, so give it a repository
        // to consult. An empty one ignores nothing, which keeps these cases
        // about the behavior they are named for.
        _ = try? TestProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["git", "init", "-q", tempDir],
            timeout: 5
        )
        executor = CoreToolExecutor(projectRoot: tempDir)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    // MARK: - writeFile method (HarnHostServer.workspace.write_text destination)

    func testWriteFileMethodCreatesNewFile() {
        let result = executor.writeFile([
            "path": "new-file.ts",
            "content": "export const x = 1"
        ])
        XCTAssertFalse(result.1, result.0)
        XCTAssertTrue(result.0.contains("Wrote"))
    }

    func testWriteFileMethodBlocksExistingFileWithoutOverwriteFlag() throws {
        let filePath = (tempDir as NSString).appendingPathComponent("existing.ts")
        try "old content".write(toFile: filePath, atomically: true, encoding: .utf8)

        let result = executor.writeFile([
            "path": "existing.ts",
            "content": "new content"
        ])
        XCTAssertTrue(result.1, "Should reject overwrite without flag")
        XCTAssertTrue(result.0.contains("already exists"), result.0)
        XCTAssertTrue(result.0.contains("overwrite permission"), "Should describe the primitive overwrite constraint")

        // Verify file wasn't changed
        let content = try String(contentsOfFile: filePath, encoding: .utf8)
        XCTAssertEqual(content, "old content")
    }

    func testWriteFileMethodAllowsOverwriteWithFlag() throws {
        let filePath = (tempDir as NSString).appendingPathComponent("existing.ts")
        try "old content".write(toFile: filePath, atomically: true, encoding: .utf8)

        let result = executor.writeFile([
            "path": "existing.ts",
            "content": "new content",
            "overwrite": true
        ])
        XCTAssertFalse(result.1, result.0)

        let content = try String(contentsOfFile: filePath, encoding: .utf8)
        XCTAssertEqual(content, "new content")
    }

    func testCompareSwapTextAppliesOnlyToMatchingPreimage() throws {
        let filePath = (tempDir as NSString).appendingPathComponent("existing.ts")
        try "old content".write(toFile: filePath, atomically: true, encoding: .utf8)
        let expectedHash = CoreToolExecutor.contentHashLabel(Data("old content".utf8))

        let outcome = executor.compareSwapText([
            "path": "existing.ts",
            "content": "new content",
            "expected_hash": expectedHash
        ])

        XCTAssertEqual(outcome.disposition, .applied)
        XCTAssertEqual(outcome.currentHash, expectedHash)
        XCTAssertEqual(try String(contentsOfFile: filePath, encoding: .utf8), "new content")
    }

    func testCompareSwapTextRejectsStalePreimageWithoutWriting() throws {
        let filePath = (tempDir as NSString).appendingPathComponent("existing.ts")
        try "current content".write(toFile: filePath, atomically: true, encoding: .utf8)
        let staleHash = CoreToolExecutor.contentHashLabel(Data("old content".utf8))

        let outcome = executor.compareSwapText([
            "path": "existing.ts",
            "content": "new content",
            "expected_hash": staleHash
        ])

        XCTAssertEqual(outcome.disposition, .staleBase)
        XCTAssertEqual(try String(contentsOfFile: filePath, encoding: .utf8), "current content")
    }

    func testWriteFileMethodRejectsSymlinkEscape() throws {
        let outsideDir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("burin-gate-outside-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(atPath: outsideDir) }
        try FileManager.default.createDirectory(atPath: outsideDir, withIntermediateDirectories: true)

        let linkPath = (tempDir as NSString).appendingPathComponent("outside")
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: outsideDir)

        let result = executor.writeFile([
            "path": "outside/escaped.txt",
            "content": "should not be written"
        ])

        XCTAssertTrue(result.1, "Should reject writes through symlinks that leave the project")
        XCTAssertTrue(result.0.contains("outside the project directory"), result.0)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: (outsideDir as NSString).appendingPathComponent("escaped.txt")
        ))
    }

    // MARK: - searchCode method (HarnHostServer.workspace.search destination)

    func testSearchCodeFindsPatternInProjectFiles() throws {
        let filePath = (tempDir as NSString).appendingPathComponent("test.ts")
        try "function findMe() {}\n".write(toFile: filePath, atomically: true, encoding: .utf8)

        let (output, isError) = executor.searchCode(["pattern": "findMe"])
        XCTAssertFalse(isError, output)
        // Whichever backend runs must find it. Accepting "No matches" here
        // would accept the defect this suite exists to catch.
        XCTAssertTrue(output.contains("findMe"), output)
    }

    func testSearchCodeTreatsDashPrefixedPatternAsPattern() throws {
        let filePath = (tempDir as NSString).appendingPathComponent("flags.txt")
        try "literal -needle value\n".write(toFile: filePath, atomically: true, encoding: .utf8)

        let (output, isError) = executor.searchCode(["pattern": "-needle"])

        XCTAssertFalse(isError, output)
        XCTAssertTrue(output.contains("-needle"), output)
    }

    /// Every qualifying backend treats the pattern as a regular expression, so
    /// an unparseable one is an error on all of them — including the native
    /// fallback, which used to match it as literal text and answer a different
    /// question. No backend is skipped here for that reason.
    func testSearchCodeReportsInvalidRegexFromEverySearchBackend() throws {
        let filePath = (tempDir as NSString).appendingPathComponent("regex.txt")
        try "literal text\n".write(toFile: filePath, atomically: true, encoding: .utf8)

        let (output, isError) = executor.searchCode(["pattern": "["])

        XCTAssertTrue(isError, output)
        XCTAssertTrue(output.contains("Search failed"), output)
    }

    // MARK: - Canonical tool surface

    func testCanonicalSurfaceIncludesEssentialTools() {
        let surface = ToolPresentation.canonicalSurface
        XCTAssertTrue(surface.contains("look"))
        XCTAssertTrue(surface.contains("edit"))
        XCTAssertTrue(surface.contains("search"))
        XCTAssertTrue(surface.contains("glob"))
        XCTAssertTrue(surface.contains("run"))
        XCTAssertTrue(surface.contains("verify"))
        XCTAssertTrue(surface.contains("ask_user"))
        XCTAssertTrue(surface.contains("agent_progress"))
        XCTAssertTrue(surface.contains("web_search"))
        XCTAssertTrue(surface.contains("web_fetch"))
    }

}
