import XCTest

@testable import BurinCore

final class ContributionTests: XCTestCase {
    /// The signed bundle's `metadata` map, as `harn pack` emits it: a
    /// `[[contributes]]` block plus the `extension` identity object. Decoding
    /// this `[String: JSONValue]` from JSON exercises the same path
    /// `HarnWorkflowPreview.metadata` flows through.
    private let metadataJSON = """
        {
          "extension": {
            "name": "harn-latex",
            "version": "0.1.0",
            "publisher": "Burin Labs",
            "contact": "ext@burincode.com",
            "description": "LaTeX language + preview",
            "license": "MIT",
            "permissions": ["workspace:read_text", "process:exec"],
            "host_requirements": ["editor.preview"]
          },
          "contributes": [
            {
              "kind": "editor.language",
              "id": "latex",
              "title": "LaTeX",
              "when": "*.tex",
              "scopes": ["workspace:read_text"],
              "platforms": ["macos", "linux"],
              "languageId": "latex",
              "extensions": [".tex", ".sty"]
            },
            {
              "kind": "editor.preview",
              "id": "latex-pdf",
              "scopes": ["process:exec"],
              "globs": ["*.tex"],
              "entry": "assets/preview.html"
            }
          ]
        }
        """

    private func makePreview(metadata: [String: JSONValue]?) -> HarnWorkflowPreview {
        HarnWorkflowPreview(
            schemaVersion: 2,
            bundleId: "harn-latex",
            bundleVersion: "0.1.0",
            workflowId: "noop",
            workflowVersion: 1,
            graphDigest: "blake3:deadbeef",
            validation: HarnWorkflowPreviewValidation(
                valid: true,
                bundleId: "harn-latex",
                workflowId: "noop",
                graphDigest: "blake3:deadbeef",
                errors: [],
                warnings: []
            ),
            triggers: [],
            connectors: [],
            environment: HarnWorkflowPreviewEnvironment(
                repoSetupProfile: nil, worktreePolicy: "none", commandGates: []
            ),
            nodes: [],
            edges: [],
            metadata: metadata
        )
    }

    private func decodeMetadata() throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: Data(metadataJSON.utf8))
    }

    func testPreviewDecodesContributions() throws {
        let preview = makePreview(metadata: try decodeMetadata())
        XCTAssertTrue(preview.isExtension)
        let contributions = preview.contributions
        XCTAssertEqual(contributions.count, 2)

        let language = try XCTUnwrap(contributions.first { $0.id == "latex" })
        XCTAssertEqual(language.kind, ContributionKind.language)
        XCTAssertEqual(language.title, "LaTeX")
        XCTAssertEqual(language.activation, "*.tex")
        XCTAssertEqual(language.scopes, ["workspace:read_text"])
        XCTAssertEqual(language.platforms, ["macos", "linux"])
        XCTAssertNil(language.config["kind"])
        XCTAssertEqual(language.config["languageId"]?.stringValue, "latex")
        XCTAssertEqual(language.config["extensions"]?.stringArray, [".tex", ".sty"])
    }

    func testPreviewDecodesExtensionIdentity() throws {
        let preview = makePreview(metadata: try decodeMetadata())
        let identity = try XCTUnwrap(preview.extensionIdentity)
        XCTAssertEqual(identity.name, "harn-latex")
        XCTAssertEqual(identity.publisher, "Burin Labs")
        XCTAssertEqual(identity.contact, "ext@burincode.com")
        XCTAssertEqual(identity.description, "LaTeX language + preview")
        XCTAssertEqual(identity.license, "MIT")
        XCTAssertEqual(identity.permissions, ["workspace:read_text", "process:exec"])
        XCTAssertEqual(identity.hostRequirements, ["editor.preview"])
    }

    func testPlatformMatrixGating() throws {
        let preview = makePreview(metadata: try decodeMetadata())
        let language = try XCTUnwrap(preview.contributions.first { $0.id == "latex" })
        XCTAssertTrue(language.appliesTo(platform: "macos"))
        XCTAssertFalse(language.appliesTo(platform: "windows"))

        let pdf = try XCTUnwrap(preview.contributions.first { $0.id == "latex-pdf" })
        XCTAssertTrue(pdf.appliesTo(platform: "windows"))  // empty list = all
    }

    func testMalformedContributionIsSkipped() {
        // Missing `id` → nil, dropped by compactMap.
        let bad = JSONValue.object(["kind": .string("editor.theme")])
        XCTAssertNil(Contribution(json: bad))
    }

    func testNonExtensionPreviewHasNoContributions() {
        let preview = makePreview(metadata: nil)
        XCTAssertFalse(preview.isExtension)
        XCTAssertTrue(preview.contributions.isEmpty)
        XCTAssertNil(preview.extensionIdentity)
    }
}
