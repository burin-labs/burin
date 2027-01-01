//
//  HarnHostlibScannerTests.swift
//  BurinCoreTests
//

import AcceptanceSupport
@testable import BurinCore
import XCTest

final class HarnHostlibScannerTests: XCTestCase {
    private var tempDir: String!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "harn-hostlib-scanner-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(
            atPath: (tempDir as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    func testScanProjectUsesHarnHostlibAndPersistsSwiftCache() async throws {
        // Spawns a real harn scanner child; gated to the non-required
        // integration lane so an environmental subprocess crash can't SIGBUS
        // the whole required `swift test` run.
        try SubprocessIntegrationTestSupport.requireOptIn()
        try """
        export function zetaToken() {
          return "zeta"
        }
        """.write(
            toFile: (tempDir as NSString).appendingPathComponent("src/index.ts"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {"scripts":{"test":"vitest"}}
        """.write(
            toFile: (tempDir as NSString).appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let scanner = HarnHostlibScanner(projectRoot: tempDir)
        let held = await scanner.scan()
        XCTAssertNil(held, "a scan waits until the folder is trusted")
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempDir)
        let maybeResult = await scanner.scan()
        let result = try XCTUnwrap(maybeResult)

        XCTAssertEqual(result.scanCoverage, .complete)

        XCTAssertTrue(result.files.contains { $0.relativePath == "src/index.ts" })
        XCTAssertTrue(result.symbols.contains { $0.name == "zetaToken" })
        XCTAssertEqual(
            (result.project.rootPath as NSString).standardizingPath,
            (tempDir as NSString).standardizingPath
        )
        XCTAssertEqual(result.project.detectedTestFilterTemplate, "-- {file}")
        let fingerprint = try XCTUnwrap(result.codebaseFingerprint)
        XCTAssertTrue(fingerprint.hasPrefix("# Codebase fingerprint"))
        XCTAssertTrue(fingerprint.contains("## Test commands"))
        XCTAssertEqual(
            CodebaseFingerprint.load(projectRoot: tempDir),
            fingerprint,
            "Swift must persist the scanner-owned projection verbatim"
        )

        let cached = ScanResultCache.loadCached(projectRoot: tempDir, maxAge: .infinity)
        XCTAssertEqual(cached?.project.totalFiles, result.project.totalFiles)
        XCTAssertEqual(cached?.symbols.count, result.symbols.count)
        XCTAssertEqual(cached?.project.detectedTestFilterTemplate, "-- {file}")
        XCTAssertEqual(cached?.codebaseFingerprint, fingerprint)
        try assertIPCInvocationDirectoryIsClean()
    }

    private func assertIPCInvocationDirectoryIsClean(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let ipcDir = URL(fileURLWithPath: tempDir, isDirectory: true)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("ipc", isDirectory: true)
        guard FileManager.default.fileExists(atPath: ipcDir.path) else {
            return
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: ipcDir.path)
        XCTAssertTrue(entries.isEmpty, "leftover IPC invocation dirs: \(entries)", file: file, line: line)
    }
}
