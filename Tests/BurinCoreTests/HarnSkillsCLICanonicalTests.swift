//
//  HarnSkillsCLICanonicalTests.swift
//  BurinCoreTests
//
//  Covers the canonical `harn skill list` / `harn skill get` JSON
//  envelope parsing in `HarnSkillsCLI`. Burin-side consumers (IDE
//  skill browser, TUI `/harn-skills`, agent prompt scaffolding) all
//  go through these decoders, so the envelope contract is locked
//  down even when no `harn` binary is available in CI.
//

import XCTest
@testable import BurinCore

final class HarnSkillsCLICanonicalTests: XCTestCase {

    func testDecodeCanonicalListEnvelopeReturnsAllSevenInnerSkills() throws {
        let fixture = """
        {
          "schemaVersion": 1,
          "ok": true,
          "data": {
            "skills": [
              {"name": "harn-agent", "short": "Agent workflows.", "description": "Agent description.", "when_to_use": "Agent use."},
              {"name": "harn-diagnostics", "short": "Diagnostics.", "description": "Diagnostics description.", "when_to_use": "Diagnostics use."},
              {"name": "harn-language", "short": "Language.", "description": "Language description.", "when_to_use": "Language use."},
              {"name": "harn-orchestration", "short": "Orchestration.", "description": "Orchestration description.", "when_to_use": "Orchestration use."},
              {"name": "harn-providers", "short": "Providers.", "description": "Providers description.", "when_to_use": "Providers use."},
              {"name": "harn-testing", "short": "Testing.", "description": "Testing description.", "when_to_use": "Testing use."},
              {"name": "harn-tracing", "short": "Tracing.", "description": "Tracing description.", "when_to_use": "Tracing use."}
            ]
          },
          "error": null,
          "warnings": []
        }
        """

        let skills = try HarnSkillsCLI.decodeCanonicalListOutput(fixture)

        XCTAssertEqual(
            skills.map(\.name).sorted(),
            [
                "harn-agent",
                "harn-diagnostics",
                "harn-language",
                "harn-orchestration",
                "harn-providers",
                "harn-testing",
                "harn-tracing"
            ]
        )
        let language = skills.first(where: { $0.name == "harn-language" })
        XCTAssertEqual(language?.short, "Language.")
        XCTAssertEqual(language?.description, "Language description.")
        XCTAssertEqual(language?.whenToUse, "Language use.")
    }

    func testDecodeCanonicalGetEnvelopeIncludesBodyWhenFullRequested() throws {
        let fixture = """
        {
          "schemaVersion": 1,
          "ok": true,
          "data": {
            "name": "harn-language",
            "short": "Harn syntax, modules, types, diagnostics, and script structure.",
            "description": "Use for Harn language syntax, typechecking, modules, imports, and idiomatic script authoring.",
            "when_to_use": "Use when writing, reviewing, or explaining Harn source code and language-level behavior.",
            "body": "\\n# Harn language\\n\\nFull body here.\\n"
          },
          "error": null,
          "warnings": []
        }
        """

        let skill = try HarnSkillsCLI.decodeCanonicalGetOutput(
            fixture,
            requestedName: "harn-language"
        )

        XCTAssertEqual(skill.name, "harn-language")
        XCTAssertEqual(
            skill.short,
            "Harn syntax, modules, types, diagnostics, and script structure."
        )
        XCTAssertEqual(skill.whenToUse?.contains("writing, reviewing"), true)
        XCTAssertEqual(skill.body?.contains("# Harn language"), true)
    }

    func testDecodeCanonicalGetEnvelopeOmitsBodyWhenFrontmatterOnly() throws {
        let fixture = """
        {
          "schemaVersion": 1,
          "ok": true,
          "data": {
            "name": "harn-agent",
            "short": "Autonomous workflows.",
            "description": "Agent description.",
            "when_to_use": "Agent use."
          },
          "error": null,
          "warnings": []
        }
        """

        let skill = try HarnSkillsCLI.decodeCanonicalGetOutput(
            fixture,
            requestedName: "harn-agent"
        )

        XCTAssertEqual(skill.name, "harn-agent")
        XCTAssertNil(skill.body)
    }

    func testDecodeCanonicalGetEnvelopeRaisesOnErrorPayload() {
        let fixture = """
        {
          "schemaVersion": 1,
          "ok": false,
          "data": null,
          "error": {"code": "skill_not_found", "message": "no skill named `missing`"},
          "warnings": []
        }
        """

        XCTAssertThrowsError(
            try HarnSkillsCLI.decodeCanonicalGetOutput(fixture, requestedName: "missing")
        ) { error in
            if case HarnSkillsCLIError.invalidOutput(let message) = error {
                XCTAssertTrue(message.contains("no skill named `missing`"))
            } else {
                XCTFail("expected invalidOutput, got \(error)")
            }
        }
    }
}
