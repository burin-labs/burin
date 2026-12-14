import XCTest

@testable import BurinCore

final class PackageIndexTests: XCTestCase {
    // Mirrors the real harn-package-index.toml shape.
    private let sample = """
        version = 1

        [[package]]
        name = "@burin/harn-openapi"
        description = "Pure-Harn OpenAPI 3.1 parser and SDK codegen helpers."
        repository = "https://github.com/burin-labs/harn-openapi"
        license = "MIT OR Apache-2.0"
        harn = ">=0.8,<0.9"
        exports = ["default", "types"]
        docs_url = "https://github.com/burin-labs/harn-openapi#readme"
        provenance = "https://github.com/burin-labs/harn-openapi"

        [[package.version]]
        version = "0.1.1-rc.1"
        git = "https://github.com/burin-labs/harn-openapi"
        rev = "v0.1.1-rc.1"
        package = "harn-openapi"

        [[package]]
        name = "@burin/github-connector"
        description = "Pure-Harn GitHub App connector."
        repository = "https://github.com/burin-labs/harn-github-connector"
        license = "MIT OR Apache-2.0"
        harn = ">=0.7,<0.8"
        exports = ["default"]
        connector_contract = "v1"

        [[package.version]]
        version = "0.2.0"
        git = "https://github.com/burin-labs/harn-github-connector"
        rev = "v0.2.0"

        [[package.version]]
        version = "0.3.0"
        git = "https://github.com/burin-labs/harn-github-connector"
        rev = "v0.3.0"
        """

    func testParsesIndex() throws {
        let index = try PackageIndex.parse(toml: sample)
        XCTAssertEqual(index.version, 1)
        XCTAssertEqual(index.package.count, 2)

        let openapi = try XCTUnwrap(index.package.first { $0.name == "@burin/harn-openapi" })
        XCTAssertEqual(openapi.license, "MIT OR Apache-2.0")
        XCTAssertEqual(openapi.docsURL, "https://github.com/burin-labs/harn-openapi#readme")
        XCTAssertEqual(openapi.exports, ["default", "types"])
        XCTAssertEqual(openapi.latestVersion, "0.1.1-rc.1")
        XCTAssertNil(openapi.connectorContract)

        let gh = try XCTUnwrap(index.package.first { $0.name == "@burin/github-connector" })
        XCTAssertEqual(gh.connectorContract, "v1")
        // Index appends versions chronologically; latest is last.
        XCTAssertEqual(gh.latestVersion, "0.3.0")
        XCTAssertEqual(gh.version?.count, 2)
    }

    func testFetchRejectsInvalidURL() async {
        // `URL(string:)` returns nil for an empty string (modern Foundation
        // percent-encodes most other malformed inputs rather than failing).
        do {
            _ = try await PackageIndex.fetch(from: "")
            XCTFail("expected invalidURL")
        } catch let error as PackageIndexError {
            XCTAssertEqual(error, .invalidURL(""))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }
}
