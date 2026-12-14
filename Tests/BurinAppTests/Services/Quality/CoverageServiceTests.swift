import XCTest
@testable import BurinApp

/// Coverage model tests.
final class CoverageServiceTests: XCTestCase {

    // MARK: - FileCoverage Model

    func testFileCoverageLineCoveragePercent() {
        let cov = FileCoverage(filePath: "test.swift", linesCovered: 75, linesTotal: 100)
        XCTAssertEqual(cov.lineCoveragePercent, 75.0, accuracy: 0.1)
    }

    func testFileCoverageZeroTotal() {
        let cov = FileCoverage(filePath: "empty.swift", linesCovered: 0, linesTotal: 0)
        XCTAssertEqual(cov.lineCoveragePercent, 0)
    }

    func testFileCoverageBranchPercent() {
        let cov = FileCoverage(filePath: "test.swift", branchesCovered: 3, branchesTotal: 10)
        XCTAssertEqual(cov.branchCoveragePercent, 30.0, accuracy: 0.1)
    }

    func testFileCoverageId() {
        let cov = FileCoverage(filePath: "src/main.swift")
        XCTAssertEqual(cov.id, "src/main.swift")
    }

    // MARK: - CoverageSnapshot Model

    func testSnapshotOverallCoverage() {
        let snap = CoverageSnapshot(
            files: [
                FileCoverage(filePath: "a.swift", linesCovered: 50, linesTotal: 100),
                FileCoverage(filePath: "b.swift", linesCovered: 30, linesTotal: 50)
            ],
            timestamp: Date(),
            source: "test"
        )
        XCTAssertEqual(snap.totalLinesCovered, 80)
        XCTAssertEqual(snap.totalLinesTotal, 150)
        XCTAssertEqual(snap.overallLineCoveragePercent, 80.0 / 150.0 * 100, accuracy: 0.1)
    }

    func testSnapshotEmptyFiles() {
        let snap = CoverageSnapshot(files: [], timestamp: Date(), source: "test")
        XCTAssertEqual(snap.overallLineCoveragePercent, 0)
    }

    // MARK: - Codable Round-Trip

    func testCoverageSnapshotCodable() throws {
        let original = CoverageSnapshot(
            files: [
                FileCoverage(
                    filePath: "src/main.swift",
                    linesCovered: 80,
                    linesTotal: 100,
                    branchesCovered: 5,
                    branchesTotal: 10,
                    uncoveredLines: [15, 22, 45, 67]
                )
            ],
            timestamp: Date(),
            source: "xccov"
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(CoverageSnapshot.self, from: data)

        XCTAssertEqual(decoded.files.count, 1)
        XCTAssertEqual(decoded.files[0].filePath, "src/main.swift")
        XCTAssertEqual(decoded.files[0].linesCovered, 80)
        XCTAssertEqual(decoded.files[0].uncoveredLines, [15, 22, 45, 67])
        XCTAssertEqual(decoded.source, "xccov")
    }
}
