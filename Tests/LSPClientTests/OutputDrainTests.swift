#if canImport(Darwin)
import Foundation
import XCTest
@testable import LSPClient

/// A language server's log used to stay in memory until the server stopped:
/// several MB for each switch to a large file.
final class OutputDrainTests: XCTestCase {
    func testDiscardedOutputDoesNotStayInMemory() {
        let pipe = Pipe()
        let output = pipe.fileHandleForWriting
        DispatchQueue.global().async {
            let block = Data(count: 1 << 20)
            for _ in 0..<64 { output.write(block) }
            try? output.close()
        }
        let before = liveBytes()
        pipe.fileHandleForReading.discardOutput()
        XCTAssertLessThan(liveBytes() - before, 8 << 20)
    }

    /// Goes through the JSON-RPC library, so this fails if the library or
    /// Foundation stops reading the way `PooledFileHandle` expects.
    func testAServersRepliesDoNotStayInMemory() async throws {
        let server = #"""
        $| = 1;
        while (1) {
            my $length;
            while (my $line = <STDIN>) {
                $line =~ s/\r?\n//;
                last if $line eq "";
                $length = $1 if $line =~ /Content-Length: (\d+)/i;
            }
            last unless defined $length;
            read(STDIN, my $body, $length);
            next unless $body =~ /"id":\s*(\d+|"[^"]+")/;
            my $id = $1;
            my $result = "null";
            $result = '{"capabilities":{"hoverProvider":true}}' if $body =~ /"method":\s*"initialize"/;
            $result = '{"contents":{"kind":"plaintext","value":"' . ("a" x 1048576) . '"}}' if $body =~ m{"method":\s*"textDocument\\?/hover"};
            my $reply = qq({"jsonrpc":"2.0","id":$id,"result":$result});
            print "Content-Length: " . length($reply) . "\r\n\r\n" . $reply;
        }
        """#
        let client = LanguageServerClient(config: LanguageServerConfig(
            languageId: "replies", executablePath: "/usr/bin/perl", arguments: ["-e", server], fileExtensions: ["replies"]
        ))
        try await client.start(projectRoot: NSTemporaryDirectory())
        let before = liveBytes()
        for _ in 0..<64 {
            let hover = try await client.hover(uri: "file:///tmp/a.replies", line: 0, character: 0)
            XCTAssertGreaterThanOrEqual(String(describing: hover).utf8.count, 1 << 20)
        }
        let kept = liveBytes() - before
        print("Kept \(kept >> 20) MB of 64")
        XCTAssertLessThan(kept, 16 << 20)
        await client.stop()
    }

    private func liveBytes() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }
}
#endif
