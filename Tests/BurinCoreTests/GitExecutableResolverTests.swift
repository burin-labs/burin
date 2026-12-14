import XCTest
@testable import BurinCore

final class GitExecutableResolverTests: XCTestCase {
    func testIndependentGitDoesNotRequireAppleDeveloperTools() throws {
        let root = try temporaryDirectory()
        let git = root.appendingPathComponent(ExecutableResolver.executableName("git"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: git)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: git.path)

        XCTAssertEqual(GitExecutableResolver.resolve(searchDirectories: [root.path]) {
            XCTFail("Independent Git must not probe Apple developer tools")
            return false
        }, git.path)
    }

    #if os(macOS)
    func testMissingDeveloperToolsSkipsSystemGitAndAliases() throws {
        let root = try temporaryDirectory()
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        let independent = root.appendingPathComponent("independent", isDirectory: true)
        try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: independent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: alias.appendingPathComponent("git").path,
            withDestinationPath: "/usr/bin/git"
        )
        let git = independent.appendingPathComponent("git")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: git)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: git.path)

        XCTAssertNil(GitExecutableResolver.resolve(searchDirectories: ["/usr/bin", alias.path]) { false })
        XCTAssertEqual(
            GitExecutableResolver.resolve(searchDirectories: [alias.path, independent.path]) { false },
            git.path
        )
        XCTAssertEqual(
            GitExecutableResolver.resolve(searchDirectories: [alias.path]) { true },
            alias.appendingPathComponent("git").path
        )
    }
    #endif

    func testFoundDeveloperToolsAreProbedOncePerProcess() {
        var probes = 0
        let found = GitExecutableResolver.DeveloperToolsAnswer {
            probes += 1
            return true
        }
        for _ in 1...5 {
            XCTAssertTrue(found.available())
        }
        XCTAssertEqual(probes, 1)

        var missingProbes = 0
        let missing = GitExecutableResolver.DeveloperToolsAnswer {
            missingProbes += 1
            return missingProbes > 1
        }
        XCTAssertFalse(missing.available())
        XCTAssertTrue(missing.available(), "tools installed while Burin runs are picked up")
        XCTAssertTrue(missing.available())
        XCTAssertEqual(missingProbes, 2)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-resolver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
