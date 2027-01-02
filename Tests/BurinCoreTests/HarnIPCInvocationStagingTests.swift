@testable import BurinCore
import XCTest

final class HarnIPCInvocationStagingTests: XCTestCase {
    private var tempDir: String!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "harn-ipc-staging-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempDir)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    func testStagesInvocationUnderProjectRootWhenAvailable() throws {
        let files = try XCTUnwrap(HarnIPCInvocationStaging.writeInvocation(
            projectRoot: tempDir,
            directoryPrefix: "test-invocation",
            pipelineSource: "pipeline default(task: any) {}",
            inputData: Data(#"{"ok":true}"#.utf8)
        ))
        defer { files.cleanup() }

        let expectedPrefix = (tempDir as NSString)
            .appendingPathComponent(".burin/ipc/test-invocation-")
        XCTAssertTrue(files.directory.hasPrefix(expectedPrefix), files.directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.pipelinePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.inputPath))
    }

    func testStagesInBurinsOwnFolderWithoutATrustedProject() throws {
        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: tempDir)
        for projectRoot in ["", tempDir!] {
            let files = try XCTUnwrap(HarnIPCInvocationStaging.writeInvocation(
                projectRoot: projectRoot,
                directoryPrefix: "test-invocation",
                pipelineSource: "pipeline default(task: any) {}",
                inputData: Data(#"{"ok":true}"#.utf8)
            ))
            defer { files.cleanup() }

            XCTAssertTrue(files.directory.hasPrefix(BurinPlatformPaths.burinFile("ipc") + "/"), files.directory)
            XCTAssertTrue(FileManager.default.fileExists(atPath: files.directory + "/harn.toml"))
            XCTAssertEqual(files.runArguments().first, "run")
            XCTAssertFalse(files.runArguments().contains("--no-sandbox"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: burinDirectory.path))
        }
    }

    func testOnlyTheOwnerCanOpenTheFolderInBurinsOwn() throws {
        let before = ProcessInfo.processInfo.environment["BURIN_HOME"]
        defer { if let before { setenv("BURIN_HOME", before, 1) } else { unsetenv("BURIN_HOME") } }
        let home = (tempDir as NSString).appendingPathComponent("made-up-home")
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        setenv("BURIN_HOME", home, 1)

        let files = try XCTUnwrap(HarnIPCInvocationStaging.writeInvocation(
            projectRoot: "", directoryPrefix: "test", pipelineSource: "", inputData: Data()
        ))
        let ipc = (files.directory as NSString).deletingLastPathComponent
        XCTAssertEqual(ipc, (home as NSString).appendingPathComponent("ipc"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: ipc)[.posixPermissions] as? Int, 0o700)
        files.cleanup()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home), [])
    }

    func testStagesBundledInvocationSourceUnderProjectRoot() throws {
        let sourceURL = URL(fileURLWithPath: tempDir).appendingPathComponent("source.harn")
        try "pipeline default(task: any) {}".write(to: sourceURL, atomically: true, encoding: .utf8)

        let files = try XCTUnwrap(HarnIPCInvocationStaging.writeBundledInvocation(
            projectRoot: tempDir,
            directoryPrefix: "test-input",
            pipelineURL: sourceURL,
            inputData: Data(#"{"ok":true}"#.utf8)
        ))
        defer { files.cleanup() }

        let expectedPrefix = (tempDir as NSString)
            .appendingPathComponent(".burin/ipc/test-input-")
        XCTAssertTrue(files.directory.hasPrefix(expectedPrefix), files.directory)
        let entries = try FileManager.default.contentsOfDirectory(atPath: files.directory).sorted()
        XCTAssertEqual(entries, ["input.json", "invoke.harn"])
    }

    func testCleanupRemovesSyntheticBurinAndIpcDirectoriesWhenEmpty() throws {
        let files = try XCTUnwrap(HarnIPCInvocationStaging.writeInvocation(
            projectRoot: tempDir,
            directoryPrefix: "test-invocation",
            pipelineSource: "pipeline default(task: any) {}",
            inputData: Data(#"{"ok":true}"#.utf8)
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ipcDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: burinDirectory.path))

        files.cleanup()

        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ipcDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: burinDirectory.path))
    }

    func testStagesInvocationWhenProjectRootDoesNotExist() throws {
        let missingRoot = URL(fileURLWithPath: tempDir, isDirectory: true)
            .appendingPathComponent("missing-root", isDirectory: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: missingRoot.path)
        let files = try XCTUnwrap(HarnIPCInvocationStaging.writeInvocation(
            projectRoot: missingRoot.path,
            directoryPrefix: "test-invocation",
            pipelineSource: "pipeline default(task: any) {}",
            inputData: Data(#"{"ok":true}"#.utf8)
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: missingRoot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: missingRoot.appendingPathComponent(".burin").path))

        files.cleanup()

        XCTAssertTrue(FileManager.default.fileExists(atPath: missingRoot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingRoot.appendingPathComponent(".burin").path))
    }

    func testCleanupPreservesPreexistingBurinDirectory() throws {
        try FileManager.default.createDirectory(at: burinDirectory, withIntermediateDirectories: true)
        let files = try XCTUnwrap(HarnIPCInvocationStaging.writeInvocation(
            projectRoot: tempDir,
            directoryPrefix: "test-invocation",
            pipelineSource: "pipeline default(task: any) {}",
            inputData: Data(#"{"ok":true}"#.utf8)
        ))

        files.cleanup()

        XCTAssertFalse(FileManager.default.fileExists(atPath: ipcDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: burinDirectory.path))
    }

    func testCleanupPreservesIpcDirectoryWhenSiblingInvocationExists() throws {
        let files = try XCTUnwrap(HarnIPCInvocationStaging.writeInvocation(
            projectRoot: tempDir,
            directoryPrefix: "test-invocation",
            pipelineSource: "pipeline default(task: any) {}",
            inputData: Data(#"{"ok":true}"#.utf8)
        ))
        let sibling = ipcDirectory.appendingPathComponent("sibling", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)

        files.cleanup()

        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ipcDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: burinDirectory.path))
    }

    private var burinDirectory: URL {
        URL(fileURLWithPath: tempDir, isDirectory: true)
            .appendingPathComponent(".burin", isDirectory: true)
    }

    private var ipcDirectory: URL {
        burinDirectory.appendingPathComponent("ipc", isDirectory: true)
    }
}
