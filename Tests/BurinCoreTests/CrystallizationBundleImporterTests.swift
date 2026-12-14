import XCTest
@testable import BurinCore

/// Tests for the workflow-crystallization bundle importer (issue #377).
///
/// Fixtures under `Tests/BurinCoreTests/Fixtures/CrystallizationBundles/` are
/// mined by the pinned Harn (`scripts/regenerate-crystallization-fixtures.sh`).
/// The importer accepts only the generated `CrystallizationBundle.schemaVersion`,
/// so a repin that moves the schema fails these tests until the fixtures are
/// re-mined.
final class CrystallizationBundleImporterTests: XCTestCase {

    private var fixturesRoot: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/CrystallizationBundles", isDirectory: true)
            .path
    }

    private var versionBumpBundle: String {
        (fixturesRoot as NSString).appendingPathComponent("version-bump")
    }

    func testReadsRealHarnVersionBumpBundle() throws {
        let record = try CrystallizationBundleImporter.read(directory: versionBumpBundle)

        XCTAssertEqual(record.manifest.schema, CrystallizationBundle.schema)
        XCTAssertEqual(record.manifest.schemaVersion, CrystallizationBundle.schemaVersion)
        XCTAssertEqual(record.manifest.kind, .candidate)
        XCTAssertEqual(record.manifest.externalKey, "version-bump")
        XCTAssertEqual(record.manifest.workflow.name, "version_bump")
        XCTAssertEqual(record.manifest.workflow.packageName, "release-workflows")
        XCTAssertEqual(record.manifest.team, "platform")
        XCTAssertEqual(record.manifest.repo, "burin-labs/harn")

        XCTAssertEqual(record.manifest.deterministicSteps.count, 3)
        XCTAssertTrue(record.manifest.fuzzySteps.isEmpty)
        XCTAssertEqual(record.manifest.deterministicSteps.map(\.name), [
            "git.checkout_branch",
            "update_manifest_version",
            "prepare_release_notes"
        ])

        let manifestSideEffectKinds = Set(record.manifest.sideEffects.map(\.kind))
        XCTAssertEqual(manifestSideEffectKinds, ["file_write", "git_ref"])
        XCTAssertEqual(Set(record.manifest.capabilities), ["fs.write", "git.write"])
        XCTAssertEqual(record.manifest.requiredSecrets, ["CRATES_IO_TOKEN"])

        XCTAssertEqual(record.manifest.shadow.pass, true)
        XCTAssertEqual(record.manifest.shadow.comparedTraces, 5)
        XCTAssertEqual(record.manifest.shadow.traces.count, 5)

        XCTAssertEqual(record.manifest.fixtures.count, 5)
        XCTAssertTrue(record.manifest.fixtures.allSatisfy(\.redacted))

        XCTAssertEqual(record.manifest.promotion.author, "ops@example.com")
        XCTAssertEqual(record.manifest.promotion.approver, "lead@example.com")
        XCTAssertEqual(record.manifest.promotion.rolloutPolicy, "shadow_then_canary")

        XCTAssertEqual(record.manifest.redaction.applied, true)
        XCTAssertEqual(record.manifest.redaction.fixtureCount, 5)
        XCTAssertTrue(record.manifest.redaction.rules.contains("sensitive_keys"))

        XCTAssertNotNil(record.workflowSource)
        XCTAssertTrue(record.workflowSource?.contains("pipeline version_bump(") ?? false)

        XCTAssertNotNil(record.evalPackPath)
        XCTAssertNotNil(record.evalPackTOML)
        XCTAssertEqual(record.fixturePaths.count, 5)
    }

    func testDiscoveryPicksUpBundleDirectories() {
        let discovered = CrystallizationBundleImporter.discoverBundles(under: fixturesRoot)
        let names = discovered.map { ($0 as NSString).lastPathComponent }
        XCTAssertEqual(names, ["composition-read-trace", "version-bump"])
    }

    func testHelpersDeriveAllSteps() throws {
        let record = try CrystallizationBundleImporter.read(directory: versionBumpBundle)
        XCTAssertEqual(record.manifest.allSteps.map(\.index), [1, 2, 3])
        XCTAssertFalse(record.manifest.hasFuzzySteps)
    }

    func testRejectsUnknownSchema() throws {
        let temp = makeTempBundleCopy()
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let manifestPath = (temp as NSString).appendingPathComponent("candidate.json")
        var manifest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: manifestPath))
        ) as? [String: Any] ?? [:]
        manifest["schema"] = "evil.schema"
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
            .write(to: URL(fileURLWithPath: manifestPath))

        XCTAssertThrowsError(try CrystallizationBundleImporter.read(directory: temp)) { error in
            guard case CrystallizationBundleImportError.unknownSchema(let schema) = error else {
                return XCTFail("Expected unknownSchema, got \(error)")
            }
            XCTAssertEqual(schema, "evil.schema")
        }
    }

    /// Harn's `crystallize validate` accepts exactly its own schema version;
    /// the importer matches it in both directions.
    func testRejectsOtherSchemaVersions() throws {
        for version in [CrystallizationBundle.schemaVersion - 1, CrystallizationBundle.schemaVersion + 1] {
            let temp = makeTempBundleCopy()
            defer { try? FileManager.default.removeItem(atPath: temp) }
            let manifestPath = (temp as NSString).appendingPathComponent("candidate.json")
            var manifest = try JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: manifestPath))
            ) as? [String: Any] ?? [:]
            manifest["schema_version"] = version
            try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
                .write(to: URL(fileURLWithPath: manifestPath))

            XCTAssertThrowsError(try CrystallizationBundleImporter.read(directory: temp)) { error in
                XCTAssertEqual(
                    error as? CrystallizationBundleImportError,
                    .unsupportedSchemaVersion(found: version, supported: CrystallizationBundle.schemaVersion)
                )
            }
        }
    }

    func testRejectsUnredactedFixtureClaim() throws {
        let temp = makeTempBundleCopy()
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let manifestPath = (temp as NSString).appendingPathComponent("candidate.json")
        var manifest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: manifestPath))
        ) as? [String: Any] ?? [:]
        if var fixtures = manifest["fixtures"] as? [[String: Any]], !fixtures.isEmpty {
            fixtures[0]["redacted"] = false
            manifest["fixtures"] = fixtures
        }
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
            .write(to: URL(fileURLWithPath: manifestPath))

        XCTAssertThrowsError(try CrystallizationBundleImporter.read(directory: temp)) { error in
            if case CrystallizationBundleImportError.unredactedFixture = error {
                return
            }
            XCTFail("Expected unredactedFixture, got \(error)")
        }
    }

    func testRejectsRawSecretValueInRequiredSecrets() throws {
        let temp = makeTempBundleCopy()
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let manifestPath = (temp as NSString).appendingPathComponent("candidate.json")
        var manifest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: manifestPath))
        ) as? [String: Any] ?? [:]
        manifest["required_secrets"] = ["sk-abcdefghijklmnopqrstuvwx"]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
            .write(to: URL(fileURLWithPath: manifestPath))

        XCTAssertThrowsError(try CrystallizationBundleImporter.read(directory: temp)) { error in
            if case CrystallizationBundleImportError.secretShapedRequiredSecret = error {
                return
            }
            XCTFail("Expected secretShapedRequiredSecret, got \(error)")
        }
    }

    /// Harn writes every non-optional field, so a missing or null one is a
    /// malformed bundle, never a default. `generator` and `promotion` carry
    /// serde defaults Swift cannot mirror (tool `harn`, `shadow_then_canary`),
    /// and `required_secrets: null` is a list Harn itself refuses.
    func testRejectsMissingOrNullRequiredFields() throws {
        let edits: [(String, ([String: Any]) -> [String: Any])] = [
            ("missing generator", { manifest in var m = manifest; m.removeValue(forKey: "generator"); return m }),
            ("null required_secrets", { manifest in var m = manifest; m["required_secrets"] = NSNull(); return m }),
            ("null promotion", { manifest in var m = manifest; m["promotion"] = NSNull(); return m }),
            ("missing rollout_policy", { manifest in
                var m = manifest
                var promotion = m["promotion"] as? [String: Any] ?? [:]
                promotion.removeValue(forKey: "rollout_policy")
                m["promotion"] = promotion
                return m
            })
        ]
        for (label, edit) in edits {
            let temp = makeTempBundleCopy()
            defer { try? FileManager.default.removeItem(atPath: temp) }
            let manifestPath = (temp as NSString).appendingPathComponent("candidate.json")
            let manifest = try JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: manifestPath))
            ) as? [String: Any] ?? [:]
            try JSONSerialization.data(withJSONObject: edit(manifest), options: [.prettyPrinted])
                .write(to: URL(fileURLWithPath: manifestPath))

            XCTAssertThrowsError(try CrystallizationBundleImporter.read(directory: temp), label) { error in
                if case CrystallizationBundleImportError.manifestDecodeFailed = error { return }
                XCTFail("\(label): expected manifestDecodeFailed, got \(error)")
            }
        }
    }

    func testRejectsMissingWorkflowFile() throws {
        let temp = makeTempBundleCopy()
        defer { try? FileManager.default.removeItem(atPath: temp) }
        let workflowPath = (temp as NSString).appendingPathComponent("workflow.harn")
        try FileManager.default.removeItem(atPath: workflowPath)

        XCTAssertThrowsError(try CrystallizationBundleImporter.read(directory: temp)) { error in
            if case CrystallizationBundleImportError.missingFile = error {
                return
            }
            XCTFail("Expected missingFile, got \(error)")
        }
    }

    // MARK: - Helpers

    private func makeTempBundleCopy() -> String {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("crystallization-test-\(UUID().uuidString)", isDirectory: true)
            .path
        try? FileManager.default.copyItem(atPath: versionBumpBundle, toPath: dest)
        return dest
    }
}
