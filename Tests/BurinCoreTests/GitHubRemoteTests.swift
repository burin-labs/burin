import XCTest
@testable import BurinCore

final class GitHubRemoteTests: XCTestCase {
    func testOnlyAnAddressOnGitHubNamesARepository() {
        for (address, repository) in [
            ("https://github.com/owner/name.git\n", "owner/name"),
            ("https://someone@GitHub.com/owner/name/", "owner/name"),
            ("ssh://git@github.com:22/owner/name.git", "owner/name"),
            ("git@github.com:owner/name.git", "owner/name"),
            ("git@github.com:owner/name.github.io.git", "owner/name.github.io"),
            ("https://github.com/owner/.github", "owner/.github"),
            ("https://gitlab.com/owner/name.git", nil),
            ("git@gitlab.com:owner/name.git", nil),
            ("ssh://git@gitlab.com/owner/name.git", nil),
            ("https://github.com.example.com/owner/name", nil),
            ("https://github.com@example.com/owner/name", nil),
            ("https://example.com/github.com/owner/name", nil),
            ("https://github.com/owner/name/extra", nil),
            ("https://github.com/owner/..", nil),
            ("https://github.com/owner", nil),
            ("/Users/someone/github.com/owner/name", nil),
            ("", nil)
        ] { XCTAssertEqual(GitHubRemote.repository(ofAddress: address), repository, address) }
    }
}
