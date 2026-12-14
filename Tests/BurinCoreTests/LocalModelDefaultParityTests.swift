import Foundation
import XCTest
@testable import BurinCore

final class LocalModelDefaultParityTests: XCTestCase {
    private struct Fixture: Decodable {
        let cases: [Case]
    }

    private struct Case: Decodable {
        let name: String
        let provider: String?
        let served: [String]?
        let expected: String
    }

    func testDefaultsFollowSharedTerminalInventoryContract() async throws {
        let registry = ProviderRegistry.bundledCatalogRegistry()
        let preferred = try XCTUnwrap(registry.resolve(modelID: "local"))
        let qc = try XCTUnwrap(registry.qcDefaultModel(provider: preferred.provider))
        XCTAssertNotEqual(preferred.modelID, qc, "variant/QC control must differ")
        let otherProvider = try XCTUnwrap(registry.providers()
            .filter { $0.name != preferred.provider && $0.classification.lowercased() == "local" }
            .sorted { $0.name < $1.name }
            .first { registry.qcDefaultModel(provider: $0.name) != nil })
        let otherQC = try XCTUnwrap(registry.qcDefaultModel(provider: otherProvider.name))
        let untagged = try XCTUnwrap(registry.modelCatalog().first {
            $0.provider == preferred.provider && !$0.id.contains(":")
        })
        func resolve(_ role: String) -> String {
            switch role {
            case "preferred": preferred.modelID
            case "qc": qc
            case "other-qc": otherQC
            case "other-qc:latest": "\(otherQC):latest"
            case "untagged": untagged.id
            case "untagged:latest": "\(untagged.id):latest"
            case "preferred-other": "\(preferred.modelID)-other"
            default: role
            }
        }
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("spec/local-model-default-cases.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertEqual(fixture.cases.count, 9)
        func provider(of role: String?) -> String {
            role == "other" || role == "other-qc" ? otherProvider.name : preferred.provider
        }
        for item in fixture.cases {
            let servedProvider = provider(of: item.provider)
            let inventory = item.served.map {
                ProviderRegistry.LocalModelInventory([servedProvider: $0.map(resolve)])
            } ?? .unknown
            let route = try await registry.defaultModel(for: .local, localInventory: inventory)
            let selected = try XCTUnwrap(route, item.name)
            XCTAssertEqual(selected.provider, provider(of: item.expected), item.name)
            XCTAssertEqual(selected.modelID, resolve(item.expected), item.name)
        }
    }
}
