import LSPClient
import XCTest
@testable import BurinCore

final class ExecutableResolverTests: XCTestCase {

    func testResolveFindsExecutableOnInjectedPath() throws {
        let directory = try makeTempDirectory()
        let executable = try makeExecutable(named: "fake-tool", in: directory)

        let resolved = ExecutableResolver.resolve(
            "fake-tool",
            environment: ["PATH": directory.path],
            includeCommonSearchPaths: false
        )

        XCTAssertEqual(resolved, executable.path)
    }

    func testResolveHonorsDirectExecutablePath() throws {
        let directory = try makeTempDirectory()
        let executable = try makeExecutable(named: "direct-tool", in: directory)

        let resolved = ExecutableResolver.resolve(
            executable.path,
            environment: ["PATH": ""],
            includeCommonSearchPaths: false
        )

        XCTAssertEqual(resolved, executable.path)
    }

    func testPathEntriesUsesPlatformSeparator() {
        let path = ["/one", "/two", "/three"].joined(separator: BurinPlatformPaths.pathListSeparator)

        XCTAssertEqual(ExecutableResolver.pathEntries(path), ["/one", "/two", "/three"])
    }

    /// From the Dock, macOS gives an app only the system's folders.
    func testTheCompletedPathAddsToolFoldersBehindThePersonsOwn() throws {
        let home = try makeTempDirectory()
        for folder in [".cargo/bin", "go/bin", ".nvm/versions/node/v9.1.0/bin", ".nvm/versions/node/v22.0.0/bin"] {
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(folder), withIntermediateDirectories: true
            )
        }
        _ = try makeExecutable(named: "made-up-tool", in: home.appendingPathComponent("go/bin"))
        let dock = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let own = dock + ["\(home.path)/.cargo/bin"]
        let separator = BurinPlatformPaths.pathListSeparator
        let completed = ExecutableResolver.completedPath(
            environment: ["HOME": home.path, "PATH": own.joined(separator: separator)]
        )
        let folders = ExecutableResolver.pathEntries(completed)

        XCTAssertEqual(Array(folders.prefix(own.count)), own, "the person's order stays")
        XCTAssertEqual(Set(folders).count, folders.count, "no folder twice")
        XCTAssertFalse(folders.contains("\(home.path)/.local/bin"), "a folder that isn't there is left out")
        XCTAssertEqual(
            folders.filter { $0.contains(".nvm") },
            ["v22.0.0", "v9.1.0"].map { "\(home.path)/.nvm/versions/node/\($0)/bin" }
        )

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "made-up-tool"]
        shell.environment = ["PATH": completed]
        try ChildProcessLaunch.launch(shell)
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0, "a command finds the tool")
    }

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("executable-resolver-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeExecutable(named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
