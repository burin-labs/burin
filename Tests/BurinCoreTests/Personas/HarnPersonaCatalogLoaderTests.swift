//
//  HarnPersonaCatalogLoaderTests.swift
//  BurinCoreTests
//
//  Verifies that Burin discovers personas through the Harn CLI contract,
//  not through a Burin-owned bundled manifest format.
//

import Foundation
import XCTest
@testable import BurinCore

final class HarnPersonaCatalogLoaderTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("HarnPersonaCatalogLoaderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratch {
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    func testLoaderDiscoversAndInspectsSeededHarnPackagePersona() throws {
        let personasRoot = scratch.appendingPathComponent("personas", isDirectory: true)
        let packageRoot = personasRoot.appendingPathComponent("merge_captain", isDirectory: true)
        try FileManager.default.createDirectory(at: packageRoot, withIntermediateDirectories: true)
        try Data().write(to: packageRoot.appendingPathComponent("harn.toml"))

        let fakeHarn = scratch.appendingPathComponent("harn")
        try fakeHarnScript.write(to: fakeHarn, atomically: true, encoding: .utf8)

        let loader = HarnPersonaCatalogLoader(
            environment: { ["BURIN_HARN_PERSONAS_ROOT": personasRoot.path] },
            binaryResolver: { "/usr/bin/python3" },
            launchArgumentsPrefix: [fakeHarn.path]
        )

        let personas = loader.loadPackagePersonas(projectRoot: nil)

        XCTAssertEqual(personas.map(\.id), ["merge_captain"])
        let manifest = try XCTUnwrap(personas.first)
        XCTAssertEqual(manifest.source, .package)
        XCTAssertEqual(manifest.name, "Merge Captain")
        XCTAssertEqual(manifest.pipeline, "harn-persona://merge_captain")
        XCTAssertEqual(manifest.autonomy, .edit)
        XCTAssertEqual(manifest.receipts.required, true)
        XCTAssertEqual(
            manifest.harnPackage?.manifest,
            (packageRoot.appendingPathComponent("harn.toml").path as NSString).standardizingPath
        )
        XCTAssertEqual(manifest.tools, ["github", "ci"])
        XCTAssertEqual(
            manifest.triggers.filter { $0.kind == .event }.map(\.value),
            ["github.pr_merged"]
        )
    }

    private var fakeHarnScript: String {
        """
        import json
        import os
        import sys

        if len(sys.argv) < 6 or sys.argv[1] != "persona" or sys.argv[2] != "--manifest":
            raise SystemExit(64)

        manifest = sys.argv[3]
        command = sys.argv[4]
        if command == "list":
            data = [{"name": "merge_captain"}]
        elif command == "inspect":
            if sys.argv[5] != "merge_captain":
                raise SystemExit(65)
            data = {
                "name": "merge_captain",
                "version": "0.1.0",
                "description": "Coordinates safe PR merges.",
                "entry_workflow": "manifest.harn#run",
                "tools": ["github", "ci"],
                "capabilities": ["github.merge_queue.enqueue"],
                "autonomy_tier": "act_with_approval",
                "receipt_policy": "required",
                "triggers": ["github.pr_merged"],
                "model_policy": {"default_model": "gpt-5.4-mini"},
                "source": {
                    "manifest_path": manifest,
                    "manifest_dir": os.path.dirname(manifest),
                },
            }
        else:
            raise SystemExit(66)

        print(json.dumps({
            "schemaVersion": 1,
            "ok": True,
            "data": data,
            "error": None,
            "warnings": [],
        }))
        """
    }
}
