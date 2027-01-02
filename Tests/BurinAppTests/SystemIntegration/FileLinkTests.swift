import XCTest
@testable import BurinApp

@MainActor
final class FileLinkTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("FileLink-\(UUID().uuidString)")
        for path in ["project/src/main.swift", "project/inner/a.txt", "project-2/b.txt", "outside.txt"] {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "text".write(to: file, atomically: true, encoding: .utf8)
        }
        for (link, target) in [
            ("project/out", "."), ("project/out.txt", "outside.txt"), ("project/in.txt", "project/src/main.swift"), ("project-by-another-name", "project")
        ] {
            try FileManager.default.createSymbolicLink(atPath: path(link), withDestinationPath: path(target))
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    func testOnlyAFileThatLiesInTheProjectIsFound() {
        func found(_ link: String, in project: String = "project") -> String? {
            FileLink.find(link, in: [path(project)])?.path
        }
        let main = path("project/src/main.swift")
        for link in [main, "src/main.swift", path("project/in.txt"), path("project-by-another-name/src/main.swift")] {
            XCTAssertEqual(found(link), main, link)
        }
        XCTAssertEqual(found(main, in: "project-by-another-name"), path("project-by-another-name/src/main.swift"))
        for link in [
            path("outside.txt"), "../outside.txt", "out.txt", "out/outside.txt", "out/../outside.txt", path("project-2/b.txt"),
            "src/missing.swift", "out/missing.txt", path("project"), "src"
        ] {
            XCTAssertNil(found(link), link)
        }
        XCTAssertNil(FileLink.find(main, in: []))
    }

    func testTheInnermostProjectOpensIt() {
        let projects = [path("project"), path("project/inner"), path("project-2")]
        XCTAssertEqual(FileLink.find(path("project/inner/a.txt"), in: projects)?.project, path("project/inner"))
        XCTAssertEqual(FileLink.find(path("project-2/b.txt"), in: projects)?.project, path("project-2"))
        // The outer one has the longer path here.
        let linked = [path("project-by-another-name"), path("project/inner")]
        XCTAssertEqual(FileLink.find(path("project/inner/a.txt"), in: linked)?.project, path("project/inner"))
    }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
}
