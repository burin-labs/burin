import Foundation
import XCTest
@testable import BurinCore

final class HarnRuntimeStateTests: XCTestCase {
    func testMetadataSaveHidesRuntimeArtifactsFromGit() throws {
        try assertRuntimeArtifactsIgnored { root in
            try ShardedMetadataStorage().save(DirectoryMetadataStore(), to: root)
        }
    }

    func testRuntimeLaunchHidesRuntimeArtifactsFromGit() throws {
        try assertRuntimeArtifactsIgnored { root in
            let environment = HarnVMBridge.runtimeEnvironment(projectRoot: root)
            XCTAssertEqual(environment["HARN_STATE_DIR"], URL(fileURLWithPath: root).resolvingSymlinksInPath().path + "/.harn")
        }
    }

    private func assertRuntimeArtifactsIgnored(prepare: (String) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try prepare(root.path)
        for name in ["session-store.sqlite", "session-store.sqlite-wal", "session-store.sqlite-shm",
                     "events.sqlite", "events.sqlite-wal", "project.lock", "fleet-projections.toml"] {
            try Data("state".utf8).write(to: root.appendingPathComponent(".harn/" + name))
        }
        for arguments in [["init", "-q"], ["ls-files", "--others", "--exclude-standard", "-z"]] {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: try XCTUnwrap(ExecutableResolver.resolve("git")))
            process.arguments = ["-c", "core.excludesFile=/dev/null"] + arguments
            process.currentDirectoryURL = root
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            if arguments.first == "ls-files" {
                XCTAssertEqual(String(data: data, encoding: .utf8), ".harn/fleet-projections.toml\0")
            }
        }
    }
}
