import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class PairReviewServiceTests: XCTestCase {

    func testCancelReview() {
        let service = PairReviewService()
        service.isReviewing = true
        service.cancelReview()
        XCTAssertFalse(service.isReviewing)
        // Cancelling when not reviewing should be safe
        service.cancelReview()
        XCTAssertFalse(service.isReviewing)
    }

    func testDoubleStartIsIgnored() {
        let service = PairReviewService()
        // Simulate isReviewing already in progress
        service.isReviewing = true
        // startReview should be a no-op when already reviewing
        let gitService = GitService()
        service.startReview(gitService: gitService)
        // Should still be reviewing (not reset)
        XCTAssertTrue(service.isReviewing)
    }

    /// Both reviews read their diff here. An escaped name can't be matched
    /// against a path rule, so its file would be missing from the review.
    func testAReviewReadsNamesAsWritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path))
        defer { WorkspaceTrustStore.shared.forget(projectRoot: root.path) }
        let git = GitService()
        _ = await git.runGit(["init", "-q"], at: root.path)
        let identity = ["-c", "user.name=t", "-c", "user.email=t@t.test", "-c", "commit.gpgsign=false"]
        _ = await git.runGit(identity + ["commit", "-qm", "base", "--allow-empty"], at: root.path)
        for name in ["prüfen.txt", "two words.txt"] {
            try "text\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        _ = await git.runGit(["add", "-A"], at: root.path)

        let diff = await git.reviewDiff("HEAD", at: root.path)

        XCTAssertTrue(diff.contains("+++ b/prüfen.txt"), diff)
        XCTAssertTrue(diff.contains("+++ b/two words.txt"), diff)

        // The person's own settings change neither the names nor the format.
        for setting in [
            ["diff.external", "echo"], ["color.ui", "always"], ["diff.noprefix", "true"],
            ["diff.mnemonicPrefix", "true"]
        ] {
            _ = await git.runGit(["config"] + setting, at: root.path)
            let plain = await git.runGit(["diff", "HEAD"], at: root.path)
            XCTAssertNotEqual(plain, diff, "\(setting[0]) has to change a plain diff")
            let same = await git.reviewDiff("HEAD", at: root.path)
            XCTAssertEqual(same, diff, setting[0])
            _ = await git.runGit(["config", "--unset", setting[0]], at: root.path)
        }
    }
}
