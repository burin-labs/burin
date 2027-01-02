import XCTest
@testable import BurinApp

final class BurinFileOpenResolverTests: XCTestCase {
    func testFileOpenPrefersNearestBurinProjectRoot() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("project", isDirectory: true)
        let sourceDirectory = project.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent(".burin", isDirectory: true),
            withIntermediateDirectories: true
        )
        let file = sourceDirectory.appendingPathComponent("main.swift")
        try "print(\"hi\")\n".write(to: file, atomically: true, encoding: .utf8)

        let action = BurinFileOpenResolver.action(for: file)

        XCTAssertEqual(action, .openFile(path: file.path, projectPath: project.path))
    }

    func testFileOpenFallsBackToContainingFolderWithoutBurinProject() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.txt")
        try "notes\n".write(to: file, atomically: true, encoding: .utf8)

        let action = BurinFileOpenResolver.action(for: file)

        XCTAssertEqual(action, .openFile(path: file.path, projectPath: directory.path))
    }

    func testFileOpenIgnoresBurinMarkerAtTemporaryDirectoryBoundary() throws {
        // Reproduce the shared-temp pollution: Burin's own IPC staging can leave
        // an empty `.burin` marker at the temp root. A file opened below it must
        // still fall back to its containing folder, not latch onto the scratch
        // marker sitting at the boundary directory.
        let boundary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: boundary) }
        try FileManager.default.createDirectory(
            at: boundary.appendingPathComponent(".burin", isDirectory: true),
            withIntermediateDirectories: true
        )
        let containingFolder = boundary.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: containingFolder, withIntermediateDirectories: true)
        let file = containingFolder.appendingPathComponent("notes.txt")
        try "notes\n".write(to: file, atomically: true, encoding: .utf8)

        let resolved = BurinFileOpenResolver.projectRoot(containingFile: file, boundaries: [boundary.path])

        XCTAssertNil(resolved, "a .burin marker at the temp boundary must not be treated as a project root")
    }

    /// In a made-up folder tree, named directly and through a link.
    func testAFileUsesItsOwnFolderUnlessAProjectAroundItHoldsIt() throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let (home, other) = (root.appendingPathComponent("people/me"), root.appendingPathComponent("elsewhere"))
        for folder in [home.appendingPathComponent(".burin"), home.appendingPathComponent("papers/app/.burin"),
                       home.appendingPathComponent("papers/app/Sources"), other.appendingPathComponent(".burin"),
                       other.appendingPathComponent("papers")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)

        func open(_ file: URL, in project: URL?, home: URL, burinHome: URL, line: UInt = #line) throws {
            try "notes\n".write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(
                BurinFileOpenResolver.action(for: file, home: home.path, burinHome: burinHome.path),
                .openFile(path: file.path, projectPath: project?.path), line: line
            )
        }
        for named in [home, link] {
            func expect(_ path: String, in project: String?, line: UInt = #line) throws {
                try open(home.appendingPathComponent(path), in: project.map { home.appendingPathComponent($0) },
                         home: named, burinHome: named.appendingPathComponent(".burin"), line: line)
            }
            try expect("papers/notes.txt", in: "papers")
            try expect("papers/app/Sources/main.swift", in: "papers/app")
            try expect("notes.txt", in: nil)
            try expect(".burin/config.json", in: nil)
        }
        try open(root.appendingPathComponent("people/notes.txt"), in: nil, home: home, burinHome: home.appendingPathComponent(".burin"))
        let papers = other.appendingPathComponent("papers")
        try open(papers.appendingPathComponent("notes.txt"), in: papers, home: home, burinHome: other.appendingPathComponent(".burin"))
        try open(other.appendingPathComponent("notes.txt"), in: nil, home: home, burinHome: other.appendingPathComponent(".burin"))
    }

    func testDirectoryOpenDispatchesProjectOpen() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let action = BurinFileOpenResolver.action(for: directory)

        XCTAssertEqual(action, .openProject(path: directory.path))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-file-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
