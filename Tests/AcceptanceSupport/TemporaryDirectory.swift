import Foundation
import XCTest

public extension XCTestCase {
    /// Creates `<system temp>/<prefix>-<UUID>` and removes it when the current test ends,
    /// so a shared CI Mac's temp directory does not grow with every run.
    func makeTemporaryDirectory(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
