//
//  EnvironmentToolCatalogRegistryTests.swift
//  EnvironmentScannerTests
//
//  The registry is the one owner of the tool facts (bc#8991), so this asserts
//  that the Swift reader carries every field the file states, for every tool.
//  A reader that drops a field is the failure this exists to catch: the field
//  simply goes missing at runtime, and nothing about an absent install hint or
//  version pattern looks like an error from the outside.
//

import XCTest
@testable import BurinCore

final class EnvironmentToolCatalogRegistryTests: XCTestCase {
    /// The registry as it sits in the repository, read independently of the
    /// reader under test so the comparison has two sides.
    private func registryDocument() throws -> [String: Any] {
        let here = URL(fileURLWithPath: #filePath)
        let root = here
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root
            .appendingPathComponent("Sources/BurinCore/Resources/environment-tool-catalog.json")
        let raw = try JSONSerialization.jsonObject(with: try Data(contentsOf: url))
        return try XCTUnwrap(raw as? [String: Any])
    }

    /// Positive control for every other case here: an unread registry produces
    /// an empty catalog, which is a legitimate state for a host with no tools
    /// and would let a field-by-field comparison over nothing pass.
    func testTheRegistryLoadsAtAll() throws {
        let document = try registryDocument()
        let rows = try XCTUnwrap(document["tools"] as? [[String: Any]])
        XCTAssertFalse(rows.isEmpty, "the registry itself is empty")
        XCTAssertEqual(
            EnvironmentCatalog.tools.count,
            rows.count,
            "the reader kept \(EnvironmentCatalog.tools.count) of \(rows.count) tools"
        )
    }

    func testTheReaderCarriesEveryFieldTheRegistryStates() throws {
        let document = try registryDocument()
        let rows = try XCTUnwrap(document["tools"] as? [[String: Any]])
        for row in rows {
            let id = try XCTUnwrap(row["id"] as? String)
            guard let tool = EnvironmentCatalog.definition(id: id) else {
                XCTFail("the reader dropped \(id)")
                continue
            }
            XCTAssertEqual(tool.displayName, row["displayName"] as? String, id)
            XCTAssertEqual(tool.category.rawValue, row["category"] as? String, id)
            XCTAssertEqual(tool.checkCommand, row["checkCommand"] as? String, id)
            XCTAssertEqual(tool.versionRegex, row["versionRegex"] as? String, id)
            XCTAssertEqual(tool.installHint, row["installHint"] as? String, id)
            XCTAssertEqual(tool.docsURL, row["docsURL"] as? String, id)
            XCTAssertEqual(tool.binaryName, row["binaryName"] as? String, id)
            let install = try XCTUnwrap(row["installCommands"] as? [String: Any])
            XCTAssertEqual(tool.installCommands.macOS, install["macOS"] as? String, id)
            XCTAssertEqual(tool.installCommands.linuxApt, install["linuxApt"] as? String, id)
            XCTAssertEqual(tool.installCommands.linuxPacman, install["linuxPacman"] as? String, id)
            XCTAssertEqual(
                tool.installCommands.windowsWinget,
                install["windowsWinget"] as? String,
                id
            )
            XCTAssertEqual(tool.installCommands.generic, install["generic"] as? String, id)
        }
    }

    /// Category display names are what a surface renders, so they come from
    /// the registry too rather than from a second table.
    func testEveryCategoryTheRegistryNamesHasItsDisplayName() throws {
        let document = try registryDocument()
        let rows = try XCTUnwrap(document["categories"] as? [[String: Any]])
        XCTAssertFalse(rows.isEmpty, "the registry names no categories")
        for row in rows {
            let id = try XCTUnwrap(row["id"] as? String)
            let displayName = try XCTUnwrap(row["displayName"] as? String)
            let category = try XCTUnwrap(ToolCategory(rawValue: id), "unknown category \(id)")
            XCTAssertEqual(EnvironmentCatalog.categoryDisplayName(category), displayName, id)
        }
    }
}

/// The scan wire status maps to the typed status the surfaces switch on.
///
/// bc#8991: `never_answered` is the kind a probe that timed out, or that the
/// scan's overall budget cut, comes back as. Decoding it to `notFound` would
/// tell a person to install a tool that may already be there, on the strength
/// of a check that measured nothing, so the mapping is asserted rather than
/// assumed from the switch reading correctly.
final class EnvironmentScanStatusWireTests: XCTestCase {
    private func decode(_ json: String) throws -> ToolStatus {
        let data = Data(json.utf8)
        return try JSONDecoder().decode(ScannedStatus.self, from: data).toolStatus()
    }

    func testEveryScanStatusKindMapsToItsOwnTypedStatus() throws {
        XCTAssertEqual(
            try decode(#"{"kind":"found","version":"2.4.0","path":"/usr/bin/git"}"#),
            .found(version: "2.4.0", path: "/usr/bin/git")
        )
        XCTAssertEqual(try decode(#"{"kind":"not_found"}"#), .notFound)
        XCTAssertEqual(
            try decode(#"{"kind":"never_answered","reason":"the scan's overall time budget ran out"}"#),
            .neverAnswered(reason: "the scan's overall time budget ran out")
        )
        XCTAssertEqual(
            try decode(#"{"kind":"version_mismatch","found":"1.0","required":"2.0"}"#),
            .versionMismatch(found: "1.0", required: "2.0")
        )
    }

    /// The negative control for the case above. A tool the budget cut must not
    /// arrive as `notFound`, which is what the previous wire shape produced.
    func testABudgetCutToolIsNotDecodedAsNotInstalled() throws {
        let status = try decode(#"{"kind":"never_answered","reason":"nothing was measured"}"#)
        XCTAssertNotEqual(status, .notFound)
        guard case .neverAnswered(let reason) = status else {
            return XCTFail("expected neverAnswered, got \(status)")
        }
        XCTAssertEqual(reason, "nothing was measured")
    }
}
