import XCTest
@testable import BurinCore

/// Tests for the context-pack suggestion importer + acceptance writer
/// (issue #276 acceptance criterion 6). The fixture under
/// `Fixtures/CrystallizationContextPacks/incident-triage.json` mirrors the
/// `_type: "context_pack_suggestion"` shape emitted by Harn's friction
/// pipeline (Harn issue #452).
final class ContextPackSuggestionTests: XCTestCase {

    private var fixturePath: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/CrystallizationContextPacks/incident-triage.json")
            .path
    }

    func testReadsRealSuggestionFixture() throws {
        let record = try ContextPackSuggestionImporter.read(path: fixturePath)
        XCTAssertEqual(record.suggestion.suggestionId, "ctx_incident_triage_v1")
        XCTAssertEqual(record.suggestion.candidateManifest.name, "Incident triage")
        XCTAssertEqual(record.suggestion.candidateManifest.includedQueries.count, 2)
        XCTAssertEqual(record.suggestion.candidateManifest.includedDocs.count, 1)
        XCTAssertEqual(record.suggestion.candidateManifest.capabilities, ["splunk.read", "honeycomb.read", "pagerduty.write"])
        XCTAssertEqual(record.suggestion.estimatedSavings.occurrences, 8)
        XCTAssertEqual(record.suggestion.evidence.count, 2)
    }

    func testRejectsWrongTypeMarker() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("evil.json")
        let body = #"{"_type":"workflow_suggestion","id":"x","title":"x","recommended_artifact":"x","confidence":0.5,"candidate_manifest":{"version":1,"id":"y","name":"y","owner":"o","triggers":[],"inputs":[],"included_queries":[],"included_docs":[],"included_tools":[],"refresh_policy":{"mode":"on_demand"},"secrets":[],"capabilities":[],"output_slots":[]},"evidence":[],"examples":[],"estimated_savings":{"occurrences":0,"estimated_time_saved_ms":0,"estimated_cost_saved_usd":0},"risk_privacy_notes":[],"source_event_ids":[],"created_at":"2026-01-01"}"#
        try body.write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try ContextPackSuggestionImporter.read(path: path)) { error in
            if case ContextPackSuggestionImportError.wrongType = error { return }
            XCTFail("expected wrongType, got \(error)")
        }
    }

    func testRejectsMissingOwner() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("missing-owner.json")
        let body = #"{"_type":"context_pack_suggestion","id":"x","title":"x","recommended_artifact":"x","confidence":0.5,"candidate_manifest":{"version":1,"id":"y","name":"name","owner":"","triggers":[],"inputs":[],"included_queries":[],"included_docs":[],"included_tools":[],"refresh_policy":{"mode":"on_demand"},"secrets":[],"capabilities":[],"output_slots":[]},"evidence":[],"examples":[],"estimated_savings":{"occurrences":0,"estimated_time_saved_ms":0,"estimated_cost_saved_usd":0},"risk_privacy_notes":[],"source_event_ids":[],"created_at":"2026-01-01"}"#
        try body.write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try ContextPackSuggestionImporter.read(path: path)) { error in
            if case ContextPackSuggestionImportError.missingRequiredField(let field) = error {
                XCTAssertEqual(field, "candidate_manifest.owner")
                return
            }
            XCTFail("expected missingRequiredField, got \(error)")
        }
    }

    func testRejectsRawSecretShape() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("raw-secret.json")
        // The secret name is shaped like a real `sk-…` token.
        let body = #"{"_type":"context_pack_suggestion","id":"x","title":"x","recommended_artifact":"x","confidence":0.5,"candidate_manifest":{"version":1,"id":"y","name":"name","owner":"o","triggers":[],"inputs":[],"included_queries":[],"included_docs":[],"included_tools":[],"refresh_policy":{"mode":"on_demand"},"secrets":[{"name":"sk-abcdefghijklmnopqrstuvwx","capability":null,"required":true}],"capabilities":[],"output_slots":[]},"evidence":[],"examples":[],"estimated_savings":{"occurrences":0,"estimated_time_saved_ms":0,"estimated_cost_saved_usd":0},"risk_privacy_notes":[],"source_event_ids":[],"created_at":"2026-01-01"}"#
        try body.write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try ContextPackSuggestionImporter.read(path: path)) { error in
            if case ContextPackSuggestionImportError.secretShapedSecretRef = error { return }
            XCTFail("expected secretShapedSecretRef, got \(error)")
        }
    }

    func testAcceptanceWriterEmitsManifestAndProvenance() throws {
        let record = try ContextPackSuggestionImporter.read(path: fixturePath)
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let dest = (dir as NSString).appendingPathComponent("incident-triage.json")

        let result = try ContextPackAcceptanceWriter.accept(record: record, destinationPath: dest)
        XCTAssertEqual(result.manifestDestination, dest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.manifestDestination))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.provenanceDestination))

        // Manifest is just the candidate_manifest blob, not the suggestion wrapper.
        let manifestData = try Data(contentsOf: URL(fileURLWithPath: result.manifestDestination))
        let manifest = try JSONDecoder().decode(ContextPackManifest.self, from: manifestData)
        XCTAssertEqual(manifest.name, "Incident triage")

        // Sidecar carries the audit trail.
        let provenanceData = try Data(contentsOf: URL(fileURLWithPath: result.provenanceDestination))
        let provenance = try JSONDecoder().decode(ContextPackProvenanceSidecar.self, from: provenanceData)
        XCTAssertEqual(provenance.suggestionId, record.suggestion.suggestionId)
        XCTAssertEqual(provenance.evidence.count, 2)
        XCTAssertEqual(provenance.suggestionPath, fixturePath)
    }

    func testAcceptanceWriterRefusesOverwrite() throws {
        let record = try ContextPackSuggestionImporter.read(path: fixturePath)
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let dest = (dir as NSString).appendingPathComponent("collision.json")
        try "existing".write(toFile: dest, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try ContextPackAcceptanceWriter.accept(record: record, destinationPath: dest)) { error in
            if case ContextPackAcceptanceError.destinationConflict = error { return }
            XCTFail("expected destinationConflict, got \(error)")
        }
    }

    func testDiscoveryListsJSONFiles() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.copyItem(
            atPath: fixturePath,
            toPath: (dir as NSString).appendingPathComponent("incident-triage.json")
        )
        try "ignored".write(
            toFile: (dir as NSString).appendingPathComponent("notes.txt"),
            atomically: true,
            encoding: .utf8
        )
        let found = ContextPackSuggestionImporter.discover(under: dir)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual((found[0] as NSString).lastPathComponent, "incident-triage.json")
    }

    private func makeTempDir() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("context-pack-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }
}
