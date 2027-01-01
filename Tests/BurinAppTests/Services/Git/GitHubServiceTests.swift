import XCTest
@testable import BurinApp

@MainActor
final class GitHubServiceTests: XCTestCase {
    /// Otherwise its panel lists the other project's pull requests.
    func testAProjectWithoutARemoteForgetsTheOneBefore() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("GitHub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let remote = "[remote \"origin\"]\n\turl = https://github.com/example/first.git\n"
        for (project, config) in ["first": remote, "second": ""] {
            let git = folder.appendingPathComponent("\(project)/.git")
            for name in ["objects", "refs"] {
                try FileManager.default.createDirectory(at: git.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
            try ("[core]\n\trepositoryformatversion = 0\n" + config)
                .write(to: git.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        }

        let service = GitHubService()
        await service.detectRepo(projectRoot: folder.appendingPathComponent("first").path)
        XCTAssertEqual(service.repositoryFullName, "example/first")
        await service.detectRepo(projectRoot: folder.appendingPathComponent("second").path)
        XCTAssertNil(service.repositoryFullName)
    }
}
