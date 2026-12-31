#if canImport(Darwin)
import Foundation
import XCTest
@testable import LSPClient

/// A language server's log used to stay in memory until the server stopped:
/// several MB for each switch to a large file.
final class OutputDrainTests: XCTestCase {
    func testDiscardedOutputDoesNotStayInMemory() {
        XCTAssertLessThan(bytesKept { $0.discardOutput() }, 8 << 20)
    }

    /// Reads as the JSON-RPC library does.
    func testRepliesReadDoNotStayInMemory() {
        var length = 0
        let kept = bytesKept { handle in
            let replies = PooledFileHandle(handle)
            while let data = try? replies.read(upToCount: 1 << 16), !data.isEmpty { length += data.count }
        }
        XCTAssertEqual(length, 64 << 20)
        XCTAssertLessThan(kept, 8 << 20)
    }

    private func bytesKept(after read: (FileHandle) -> Void) -> Int {
        let pipe = Pipe()
        let output = pipe.fileHandleForWriting
        DispatchQueue.global().async {
            let block = Data(count: 1 << 20)
            for _ in 0..<64 { output.write(block) }
            try? output.close()
        }
        let before = liveBytes()
        read(pipe.fileHandleForReading)
        return liveBytes() - before
    }

    private func liveBytes() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }
}
#endif
