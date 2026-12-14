import Foundation
import XCTest
@testable import BurinApp

final class FileTreeChangedPathIndexTests: XCTestCase {
    func testCanonicalFileEventInvalidatesASymlinkedProjectPath() throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-caption-path-\(UUID().uuidString)")
        let realRoot = fixture.appendingPathComponent("real")
        let aliasRoot = fixture.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createSymbolicLink(at: aliasRoot, withDestinationURL: realRoot)

        let changedFile = realRoot.appendingPathComponent("src/Router.swift").path
        let index = FileTreeChangedPathIndex(
            absolutePaths: [changedFile],
            projectRoot: aliasRoot.path
        )
        XCTAssertTrue(index.affects("src/Router.swift"))
        XCTAssertTrue(index.affects("src"))
        XCTAssertFalse(index.affects("src/Other.swift"))

        guard let canonicalRoot = realpath(realRoot.path, nil) else {
            XCTFail("Temporary project root could not be resolved")
            return
        }
        let canonicalPath = String(cString: canonicalRoot)
        free(canonicalRoot)
        let physicalIndex = FileTreeChangedPathIndex(
            absolutePaths: [canonicalPath + "/src/Router.swift"],
            projectRoot: aliasRoot.path
        )
        XCTAssertTrue(physicalIndex.affects("src/Router.swift"))

        let rootIndex = FileTreeChangedPathIndex(
            absolutePaths: [realRoot.path],
            projectRoot: aliasRoot.path
        )
        XCTAssertTrue(rootIndex.affects("src/Other.swift"))
    }
}
