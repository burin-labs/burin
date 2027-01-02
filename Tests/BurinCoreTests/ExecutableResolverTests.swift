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

    /// Two folders hold the same tool. From the Dock nobody chose an order, so the
    /// person's tools win, as in a terminal. A path someone set up keeps its order.
    func testWhichOfTwoToolsACommandFinds() throws {
        let home = try makeTempDirectory()
        let tools = try makeFolder("go/bin", in: home)
        let other = try makeFolder("other", in: home)
        try makeTool(saying: "person", in: tools)
        try makeTool(saying: "other", in: other)
        let bare = [other.path, "/usr/bin", "/bin"]

        func found(_ path: [String]) throws -> String {
            let completed = ExecutableResolver.completedPath(
                environment: ["HOME": home.path, "PATH": path.joined(separator: ":")], systemFolders: bare
            )
            let folders = ExecutableResolver.pathEntries(completed)
            XCTAssertEqual(Set(folders).count, folders.count, "no folder twice")
            XCTAssertTrue(Set(path).isSubset(of: folders), "nothing is lost")
            let output = Pipe()
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "made-up-tool"]
            shell.environment = ["PATH": completed]
            shell.standardOutput = output
            try ChildProcessLaunch.launch(shell)
            shell.waitUntilExit()
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        XCTAssertEqual(try found(bare), "person", "started from the Dock")
        XCTAssertEqual(try found([]), "person", "started without any path")
        XCTAssertEqual(try found(["/usr/bin", other.path]), "other", "the person's own order")
        XCTAssertEqual(try found(["/usr/bin", "/bin"]), "person", "a missing folder is added")
    }

    func testOnlySafeExistingFoldersAreAdded() throws {
        let home = try makeTempDirectory()
        _ = try makeFolder(".cargo/bin", in: home)
        let open = try makeFolder("go/bin", in: home)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: open.path)
        for version in ["v9.1.0", "v22.0.0"] { _ = try makeFolder(".nvm/versions/node/\(version)/bin", in: home) }

        let added = ExecutableResolver.commonSearchDirectories(environment: ["HOME": home.path])
            .filter { $0.hasPrefix(home.path) }
            .map { String($0.dropFirst(home.path.count + 1)) }
        XCTAssertEqual(added, [
            ".cargo/bin", ".nvm/versions/node/v22.0.0/bin", ".nvm/versions/node/v9.1.0/bin"
        ])
    }

    func testAFolderSomeoneElseCanWriteToIsNotSafe() {
        func safe(owner: UInt32, group: UInt32, _ mode: Int) -> Bool {
            ExecutableResolver.onlyPersonOrSystemWrites(owner: owner, group: group, mode: mode, person: 501)
        }
        XCTAssertTrue(safe(owner: 501, group: 20, 0o755))
        XCTAssertTrue(safe(owner: 0, group: 0, 0o755))
        XCTAssertFalse(safe(owner: 502, group: 20, 0o755), "another person's folder")
        XCTAssertFalse(safe(owner: 501, group: 20, 0o775), "a group everyone is in")
        XCTAssertFalse(safe(owner: 501, group: 20, 0o757), "anyone")
        #if os(macOS)
        XCTAssertTrue(safe(owner: 501, group: 80, 0o775), "Homebrew's own folder")
        #endif
    }

    private func makeFolder(_ path: String, in home: URL) throws -> URL {
        let folder = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755]
        )
        return folder
    }

    private func makeTool(saying word: String, in folder: URL) throws {
        let tool = folder.appendingPathComponent("made-up-tool")
        try "#!/bin/sh\necho \(word)\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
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
