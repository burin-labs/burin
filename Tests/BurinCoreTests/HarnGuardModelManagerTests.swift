import XCTest
@testable import BurinCore

final class HarnGuardModelManagerTests: XCTestCase {
    func testParseModelsMergesCatalogAndInstalledStatus() {
        let catalog = """
        Installed models (1):
          deberta-v3-prompt-injection-v2   ProtectAI DeBERTa-v3 prompt-injection v2  [Apache-2.0]  *default

        Available to install:
          llama-prompt-guard-2-86m         Meta Llama Prompt Guard 2  [Llama-Community]  (gated - needs HF_TOKEN)
            Higher recall, but gated by Hugging Face access.
        """
        let status = """
        deberta-v3-prompt-injection-v2 \u{2014} ProtectAI DeBERTa-v3 prompt-injection v2 [Apache-2.0]
          integrity: ok
          model.onnx 738563188 bytes sha256:01234567
        """

        let models = HarnGuardModelManager.parseModels(catalogOutput: catalog, statusOutput: status)

        let defaultModel = models.first { $0.id == HarnGuardModelManager.recommendedModelID }
        XCTAssertEqual(defaultModel?.displayName, "ProtectAI DeBERTa-v3 prompt-injection v2")
        XCTAssertEqual(defaultModel?.licenseId, "Apache-2.0")
        XCTAssertEqual(defaultModel?.isDefault, true)
        XCTAssertEqual(defaultModel?.isInstalled, true)
        XCTAssertEqual(defaultModel?.integrity, .ok)
        XCTAssertEqual(defaultModel?.estimatedSizeBytes, 747_213_088)

        let gatedModel = models.first { $0.id == "llama-prompt-guard-2-86m" }
        XCTAssertEqual(gatedModel?.licenseId, "Llama-Community")
        XCTAssertEqual(gatedModel?.isGated, true)
        XCTAssertEqual(gatedModel?.isInstalled, false)
        XCTAssertEqual(gatedModel?.integrity, .notInstalled)
    }

    func testParseModelsKeepsInstalledModelWhenCatalogOmitsIt() {
        let models = HarnGuardModelManager.parseModels(
            catalogOutput: "Installed models (0):\n  (none)",
            statusOutput: "custom-guard \u{2014} Custom Guard [Internal]\n  integrity: FAILED"
        )

        let model = models.first { $0.id == "custom-guard" }
        XCTAssertEqual(model?.displayName, "custom-guard")
        XCTAssertEqual(model?.licenseId, "unknown")
        XCTAssertEqual(model?.isInstalled, true)
        XCTAssertEqual(model?.integrity, .failed)
    }
}
