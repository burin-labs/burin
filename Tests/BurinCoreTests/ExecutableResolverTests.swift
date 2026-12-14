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

    func testLookupCommandUsesShellSafeQuotingOnUnix() {
        #if !os(Windows)
        XCTAssertEqual(ExecutableResolver.lookupCommand(named: "fake"), "command -v 'fake'")
        XCTAssertEqual(ExecutableResolver.lookupCommand(named: "we'rd"), "command -v 'we'\\''rd'")
        #endif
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
