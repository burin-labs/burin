#if canImport(Darwin)
import Foundation
import XCTest
@testable import LSPClient

/// A language server's log used to stay in memory until the server stopped:
/// several MB for each switch to a large file.
final class OutputDrainTests: XCTestCase {
    func testDiscardedOutputDoesNotStayInMemory() {
        let pipe = Pipe()
        let block = Data(count: 1 << 20)
        DispatchQueue.global().async {
            for _ in 0..<64 { pipe.fileHandleForWriting.write(block) }
            try? pipe.fileHandleForWriting.close()
        }
        let before = liveBytes()
        pipe.fileHandleForReading.discardOutput()
        XCTAssertLessThan(liveBytes() - before, 8 << 20)
    }

    private func liveBytes() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }
}
#endif
