import XCTest
@testable import BurinCore

final class ProjectRPCTests: XCTestCase {
    func testSymbolRankUsesScanResultProvider() async {
        let projectRoot = NSTemporaryDirectory() + "project-rpc-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }

        let scanResult = ScanResult(
            project: ProjectMetadata(name: "Demo"),
            folders: [],
            files: [],
            symbols: [
                SymbolRecord(
                    id: "1",
                    name: "PaymentValidator",
                    kind: .structDecl,
                    filePath: "Sources/Billing/PaymentValidator.swift",
                    line: 12,
                    signature: "struct PaymentValidator",
                    referenceCount: 3,
                    importanceScore: 8
                ),
                SymbolRecord(
                    id: "2",
                    name: "SearchIndexer",
                    kind: .classDecl,
                    filePath: "Sources/Search/SearchIndexer.swift",
                    line: 4,
                    signature: "final class SearchIndexer",
                    referenceCount: 1,
                    importanceScore: 2
                )
            ],
            dependencies: [],
            repoMap: ""
        )
        let result = await ProjectRPC.handle(
            op: "symbol_rank",
            args: [
                "task": .string("payment validation"),
                "max_results": .int(1)
            ],
            projectRoot: projectRoot,
            metadataManager: MetadataManager(projectRoot: projectRoot),
            scanResultProvider: { scanResult }
        )

        let symbols = result.arrayValue ?? []
        XCTAssertEqual(symbols.count, 1)
        XCTAssertEqual(symbols.first?.objectValue?["name"]?.stringValue, "PaymentValidator")
        XCTAssertGreaterThan(symbols.first?.objectValue?["score"]?.doubleForTest ?? 0, 0)
    }
}

private extension ACPValue {
    var doubleForTest: Double? {
        if case .double(let value) = self {
            return value
        }
        return nil
    }
}
