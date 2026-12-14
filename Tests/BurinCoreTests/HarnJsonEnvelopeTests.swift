//
//  HarnJsonEnvelopeTests.swift
//  BurinCoreTests
//
//  Covers the canonical `HarnJsonEnvelope<T>` decoder that every
//  Burin-side shell-out to `harn ... --json` routes through (harn#1796,
//  bundled in Harn v0.8.25+). The contract is exercised end-to-end by
//  the per-subcommand tests (e.g. `HarnSkillsCLICanonicalTests`); this
//  file pins the lower-level guarantees: schema validation, error
//  variants, missing-data handling, malformed JSON.
//

import XCTest
@testable import BurinCore

final class HarnJsonEnvelopeTests: XCTestCase {
    struct SamplePayload: Decodable, Equatable {
        let name: String
        let value: Int
    }

    func testDecodeUnwrapsOkEnvelopeData() throws {
        let stdout = """
        {
          "schemaVersion": 1,
          "ok": true,
          "data": { "name": "alpha", "value": 7 },
          "error": null,
          "warnings": []
        }
        """
        let payload = try HarnJsonEnvelopeDecoder.decode(SamplePayload.self, from: stdout)
        XCTAssertEqual(payload, SamplePayload(name: "alpha", value: 7))
    }

    func testDecodeEnvelopeReturnsWarningsAndSchemaVersion() throws {
        let stdout = """
        {
          "schemaVersion": 2,
          "ok": true,
          "data": { "name": "beta", "value": 9 },
          "error": null,
          "warnings": ["deprecation: foo"]
        }
        """
        let envelope = try HarnJsonEnvelopeDecoder.decodeEnvelope(
            SamplePayload.self,
            from: stdout
        )
        XCTAssertEqual(envelope.schemaVersion, 2)
        XCTAssertTrue(envelope.ok)
        XCTAssertEqual(envelope.warnings, ["deprecation: foo"])
        XCTAssertEqual(envelope.data, SamplePayload(name: "beta", value: 9))
    }

    func testDecodeRaisesEnvelopeErrorOnOkFalse() {
        let stdout = """
        {
          "schemaVersion": 1,
          "ok": false,
          "data": null,
          "error": { "code": "not_found", "message": "missing thing" },
          "warnings": []
        }
        """
        XCTAssertThrowsError(
            try HarnJsonEnvelopeDecoder.decode(SamplePayload.self, from: stdout)
        ) { error in
            guard case HarnJsonEnvelopeDecodingError.envelopeError(let code, let message) = error else {
                XCTFail("expected envelopeError, got \(error)")
                return
            }
            XCTAssertEqual(code, "not_found")
            XCTAssertEqual(message, "missing thing")
        }
    }

    func testDecodeRaisesMissingDataWhenOkButPayloadOmitted() {
        let stdout = """
        {
          "schemaVersion": 1,
          "ok": true,
          "error": null,
          "warnings": []
        }
        """
        XCTAssertThrowsError(
            try HarnJsonEnvelopeDecoder.decode(SamplePayload.self, from: stdout)
        ) { error in
            guard case HarnJsonEnvelopeDecodingError.missingData = error else {
                XCTFail("expected missingData, got \(error)")
                return
            }
        }
    }

    func testDecodeRaisesMalformedOnInvalidJSON() {
        let stdout = "this is not json"
        XCTAssertThrowsError(
            try HarnJsonEnvelopeDecoder.decode(SamplePayload.self, from: stdout)
        ) { error in
            // Either notJSON or malformed (depending on JSONDecoder
            // path) — both are acceptable for non-JSON input.
            switch error {
            case HarnJsonEnvelopeDecodingError.malformed,
                 HarnJsonEnvelopeDecodingError.notJSON:
                return
            default:
                XCTFail("expected malformed or notJSON, got \(error)")
            }
        }
    }

    func testDecodeTreatsHigherSchemaVersionAsValid() throws {
        // Schema-version advancement should not block decode; callers
        // that care about per-subcommand versions inspect the
        // envelope's `schemaVersion` themselves (`harn doctor --json`
        // is at `schemaVersion: 2`, for example).
        let stdout = """
        {
          "schemaVersion": 99,
          "ok": true,
          "data": { "name": "gamma", "value": 1 },
          "error": null,
          "warnings": ["future schema"]
        }
        """
        let envelope = try HarnJsonEnvelopeDecoder.decodeEnvelope(
            SamplePayload.self,
            from: stdout
        )
        XCTAssertEqual(envelope.schemaVersion, 99)
        XCTAssertEqual(envelope.data, SamplePayload(name: "gamma", value: 1))
    }

    func testDecodeAcceptsAbsentWarnings() throws {
        // Harn emits `"warnings": []` today but the contract leaves
        // the field optional. Make sure a missing key decodes as an
        // empty list.
        let stdout = """
        {
          "schemaVersion": 1,
          "ok": true,
          "data": { "name": "delta", "value": 0 }
        }
        """
        let envelope = try HarnJsonEnvelopeDecoder.decodeEnvelope(
            SamplePayload.self,
            from: stdout
        )
        XCTAssertEqual(envelope.warnings, [])
        XCTAssertTrue(envelope.ok)
    }
}
