//
//  PermissionsSettingsDecodeTests.swift
//  BurinCoreTests
//
//  bc#8378. `permissions.wildcardRules` is read by two surfaces from the same
//  `~/.burin/config.json`. The TUI names a value it could not use; this surface
//  swallowed it with `try?`, so the identical typo was loud in the terminal and
//  silent in the IDE. These tests hold the two absences apart: a key nobody set
//  and a key set to something that is not a level.
//

import Foundation
import XCTest
@testable import BurinCore

final class PermissionsSettingsDecodeTests: XCTestCase {
    private func decode(_ json: String) throws -> PermissionsSettings {
        try JSONDecoder().decode(
            PermissionsSettings.self,
            from: XCTUnwrap(json.data(using: .utf8))
        )
    }

    /// THE falsifier for the asymmetry. Before the fix the rejected text was
    /// discarded inside the decoder and no caller could report it.
    func testAnUnrecognizedLevelIsNamedAndNotOnlyReplaced() throws {
        let settings = try decode(#"{"wildcardRules": "trustedonly"}"#)
        XCTAssertEqual(settings.wildcardRules, .trustedOnly, "the safe default still applies")
        XCTAssertEqual(settings.unrecognizedWildcardRules, "trustedonly")
        let notice = try XCTUnwrap(settings.configNotice)
        XCTAssertTrue(notice.contains("trustedonly"), "the notice must quote what was written")
        XCTAssertTrue(notice.contains("permissions.wildcardRules"), "and name the key to edit")
    }

    /// The negative control, and the half that makes the test above mean
    /// something: an absent key is a different state from a rejected one, and
    /// it must stay silent. A notice that fires on every default install is a
    /// notice a person learns to ignore.
    func testAnAbsentKeyIsSilent() throws {
        let settings = try decode("{}")
        XCTAssertEqual(settings.wildcardRules, .trustedOnly)
        XCTAssertNil(settings.unrecognizedWildcardRules)
        XCTAssertNil(settings.configNotice)
    }

    func testAValidLevelIsSilentAndHonored() throws {
        let settings = try decode(#"{"wildcardRules": "never"}"#)
        XCTAssertEqual(settings.wildcardRules, .never)
        XCTAssertNil(settings.configNotice)
    }

    /// A non-string value is still rejected safely, and reports nothing rather
    /// than inventing text nobody wrote.
    func testANonStringValueFallsBackWithoutQuotingAValue() throws {
        let settings = try decode(#"{"wildcardRules": 7}"#)
        XCTAssertEqual(settings.wildcardRules, .trustedOnly)
        XCTAssertNil(settings.unrecognizedWildcardRules)
    }

    /// Round-tripping a document with a rejected value writes the level that is
    /// actually in force, never the rejected text. `config.json` is written by
    /// both surfaces, so re-encoding a value the schema does not admit would
    /// persist one surface's confusion into the other's read.
    func testEncodingNeverWritesBackTheRejectedValue() throws {
        let settings = try decode(#"{"wildcardRules": "trustedonly"}"#)
        let data = try JSONEncoder().encode(settings)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object.keys.sorted(), ["inheritWorktreeTrust", "wildcardRules"])
        XCTAssertEqual(object["wildcardRules"] as? String, "trustedOnly")
        XCTAssertEqual(object["inheritWorktreeTrust"] as? Bool, true)
    }

    func testWorktreeInheritanceDefaultsOnAndMalformedValueFailsClosed() throws {
        XCTAssertTrue(try decode("{}").inheritWorktreeTrust)
        XCTAssertFalse(try decode(#"{"inheritWorktreeTrust": false}"#).inheritWorktreeTrust)
        XCTAssertFalse(try decode(#"{"inheritWorktreeTrust": "true"}"#).inheritWorktreeTrust)
    }
}
