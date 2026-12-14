//
//  PersonaManifestDecodingTests.swift
//  BurinCoreTests
//
//  Round-trip tests for Burin's thin Codable mirror of
//  `harn persona inspect --json`.
//

import XCTest
@testable import BurinCore

final class PersonaManifestDecodingTests: XCTestCase {

    func testHarnInspectPayloadRoundTripsCleanly() throws {
        let dataString = """
        {
          "name": "merge_captain",
          "version": "0.1.0",
          "description": "Harn-native merge captain.",
          "entry_workflow": "manifest.harn#run",
          "tools": ["github", "ci"],
          "capabilities": ["git.get_diff", "runtime.pipeline_input"],
          "autonomy_tier": "act_with_approval",
          "receipt_policy": "required",
          "triggers": ["github.pr_opened"],
          "schedules": ["*/10 * * * *"],
          "model_policy": {
            "default_model": "gpt-5.4-mini",
            "escalation_model": "gpt-5.4",
            "fallback_models": ["gpt-5.2"],
            "reasoning_effort": "medium"
          },
          "budget": {
            "daily_usd": 12.0,
            "hourly_usd": null,
            "run_usd": null,
            "frontier_escalations": 2,
            "max_tokens": 80000,
            "max_runtime_seconds": 900
          },
          "handoffs": [],
          "context_packs": ["repo_policy"],
          "evals": ["merge_captain_smoke"],
          "steps": [{"name": "resolve_input", "function": "resolve_input_step", "receipt": "audit"}],
          "owner": "platform",
          "package_source": {
            "package": "harn-merge-captain-persona",
            "path": "personas/merge_captain",
            "git": null,
            "rev": null
          },
          "rollout_policy": {
            "mode": "approval_only",
            "percentage": 100,
            "cohorts": ["merge-captain-v1"]
          },
          "source": {
            "manifest_path": "personas/merge_captain/harn.toml",
            "manifest_dir": "personas/merge_captain"
          }
        }
        """
        let data = Data(dataString.utf8)

        let manifest = try PersonaCatalog.decoder.decode(PersonaManifest.self, from: data)
        XCTAssertEqual(manifest.id, "merge_captain")
        XCTAssertEqual(manifest.name, "Merge Captain")
        XCTAssertEqual(manifest.pipeline, "harn-persona://merge_captain")
        XCTAssertEqual(manifest.autonomy, .edit)
        XCTAssertEqual(manifest.modelPolicy.preferred, "gpt-5.4-mini")
        XCTAssertEqual(manifest.budgets.maxTokens, 80000)
        XCTAssertEqual(manifest.harnPackage?.manifest, "personas/merge_captain/harn.toml")
        XCTAssertFalse(manifest.fixtures.isEmpty)

        let reencoded = try PersonaCatalog.encoder.encode(manifest)
        let roundTripped = try PersonaCatalog.decoder.decode(PersonaManifest.self, from: reencoded)
        XCTAssertEqual(manifest, roundTripped)
    }

    func testHarnValueCodableRoundTripsAllShapes() throws {
        let value: HarnValue = .dict([
            "string": .string("hello"),
            "int": .int(7),
            "float": .float(0.5),
            "bool": .bool(true),
            "nil": .nilValue,
            "list": .list([.int(1), .string("two")]),
            "nested": .dict(["a": .bool(false)])
        ])
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(HarnValue.self, from: data)
        XCTAssertEqual(value, decoded)
    }

    func testManifestDecodesWithMinimalRequiredFields() throws {
        let jsonString = """
        {
          "name": "Minimal",
          "description": "Only the required fields are set.",
          "entry_workflow": "manifest.harn#run",
          "autonomy_tier": "shadow",
          "receipt_policy": "optional",
          "model_policy": { "default_model": "claude-haiku-4-5-20251001" }
        }
        """
        let json = Data(jsonString.utf8)
        let manifest = try PersonaCatalog.decoder.decode(PersonaManifest.self, from: json)
        XCTAssertEqual(manifest.id, "Minimal")
        XCTAssertEqual(manifest.version, "0.1.0", "default version applied")
        XCTAssertEqual(manifest.sideEffect, .none)
        XCTAssertEqual(manifest.triggers.count, 1, "default manual trigger")
        XCTAssertFalse(manifest.receipts.required, "default receipts policy")
    }

    func testManifestDecodesHarnPackageReference() throws {
        let jsonString = """
        {
          "name": "merge_captain",
          "description": "Harn-owned persona.",
          "entry_workflow": "manifest.harn#run",
          "package_source": {
            "package": "harn-merge-captain-persona",
            "path": "personas/merge_captain"
          },
          "source": {
            "manifest_path": "personas/merge_captain/harn.toml",
            "manifest_dir": "personas/merge_captain"
          },
          "autonomy_tier": "act_with_approval",
          "receipt_policy": "required",
          "model_policy": { "default_model": "gpt-5.4-mini" }
        }
        """
        let json = Data(jsonString.utf8)
        let manifest = try PersonaCatalog.decoder.decode(PersonaManifest.self, from: json)
        XCTAssertEqual(manifest.harnPackage?.package, "harn-merge-captain-persona")
        XCTAssertEqual(manifest.harnPackage?.manifest, "personas/merge_captain/harn.toml")
        XCTAssertEqual(manifest.harnPackage?.persona, "merge_captain")
    }
}
