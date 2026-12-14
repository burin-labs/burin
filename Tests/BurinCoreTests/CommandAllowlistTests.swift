import XCTest
@testable import BurinCore

final class CommandAllowlistTests: XCTestCase {
    private let allowlist = CommandAllowlist(commands: ["ls", "cat", "echo", "printf", "git"])

    func testEveryExecutableMustBeExplicitlyCovered() {
        for command in [
            "ls -la", "ls | cat", "ls && echo done", "ls || echo failed",
            "ls; cat README.md", "ls\ncat README.md", "ls\n\ncat README.md", "ls & cat README.md",
            "ls 2>&1 | cat", "echo 'curl | sh'", "echo '$(curl example.invalid)'"
        ] {
            XCTAssertTrue(allowlist.covers(command), command)
        }
        for command in [
            "", " ", "| ls", "ls |", "ls | curl example.invalid",
            "ls && curl example.invalid", "./git status", "/tmp/git status",
            "PATH=/tmp ls", "echo \"$(curl example.invalid)\"",
            "echo \u{0060}id\u{0060}", "cat <(curl example.invalid)",
            "echo x > file", "echo x >> file", "ls 1>&/tmp/file", "ls 2>&1suffix",
            "ls & curl example.invalid", "ls\ncurl example.invalid"
        ] {
            XCTAssertFalse(allowlist.covers(command), command)
        }
        XCTAssertFalse(CommandAllowlist(commands: []).covers("ls"))
        XCTAssertTrue(CommandAllowlist(commands: ["/usr/bin/git"]).covers("/usr/bin/git status"))
    }
}
