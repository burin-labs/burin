import XCTest
import BurinCore
@testable import BurinApp

final class SkillTrustRegistryTests: XCTestCase {
    func testDecodeFixtureNDJSONAndResolveProvenanceStates() throws {
        let fixture = """
        {"id":"deploy","description":"Deploy the service","when_to_use":"Release work","layer":"project","origin":"/tmp/deploy/SKILL.md","shadowed":false}
        {"id":"review","description":"Review the diff","layer":"package","origin":"/tmp/review/SKILL.md","shadowed":false}
        {"id":"notes","description":"Capture notes","layer":"cli","origin":"/tmp/notes/SKILL.md","shadowed":false}
        """

        let records = try HarnSkillsCLI.decodeListOutput(fixture)

        XCTAssertEqual(records.map(\.skillID), ["deploy", "review", "notes"])
        XCTAssertEqual(records.map(\.layer), ["project", "package", "cli"])

        let signedEnvelope = SkillTrustRegistrySignatureEnvelope(
            schema: "harn-skill-sig/v1",
            signerFingerprint: "02488db042c9242ac7cd3554f8bc47099a3e1ff3f0d696906b57678f976f6064"
        )

        XCTAssertEqual(
            SkillTrustRegistryProvenance.resolve(signature: signedEnvelope, verification: HarnSkillVerification(isVerified: true, output: "verified")),
            .trusted
        )
        XCTAssertEqual(
            SkillTrustRegistryProvenance.resolve(signature: signedEnvelope, verification: HarnSkillVerification(isVerified: false, output: "missing signer")),
            .signedUnknownSigner
        )
        XCTAssertEqual(
            SkillTrustRegistryProvenance.resolve(signature: nil, verification: nil),
            .unsigned
        )
    }

    func testImportSignerWritesMetadataAndPermissions() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let service = SkillTrustRegistryService(
            homeURL: { tempHome },
            importSignerCommand: { _, homeURL in
                let registryURL = homeURL
                    .appendingPathComponent(".harn", isDirectory: true)
                    .appendingPathComponent("trusted-signers", isDirectory: true)
                try FileManager.default.createDirectory(at: registryURL, withIntermediateDirectories: true)
                let pubURL = registryURL.appendingPathComponent("abcdef1234567890.pub")
                try Data("PUBLIC KEY".utf8).write(to: pubURL)
                return HarnTrustedSignerImportResult(
                    fingerprint: "abcdef1234567890",
                    path: pubURL.path
                )
            }
        )

        try service.importSigner(
            source: "/tmp/release-signer.pem.pub",
            label: "Release signer",
            projectRoot: ""
        )

        let registryURL = service.trustedSignerDirectory(homeURL: tempHome)
        let pubURL = registryURL.appendingPathComponent("abcdef1234567890.pub")
        let metaURL = registryURL.appendingPathComponent("abcdef1234567890.meta")

        XCTAssertTrue(FileManager.default.fileExists(atPath: pubURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: metaURL.path))
        XCTAssertEqual(try permissions(at: pubURL.path), 0o644)
        XCTAssertEqual(try permissions(at: metaURL.path), 0o600)

        let signers = try service.loadTrustedSigners()
        XCTAssertEqual(signers.count, 1)
        XCTAssertEqual(signers.first?.label, "Release signer")
        XCTAssertEqual(signers.first?.fingerprint, "abcdef1234567890")
    }

    func testRemoveSignerDeletesPubAndMetadata() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let service = SkillTrustRegistryService(homeURL: { tempHome })
        let registryURL = service.trustedSignerDirectory(homeURL: tempHome)
        try FileManager.default.createDirectory(at: registryURL, withIntermediateDirectories: true)

        let pubURL = registryURL.appendingPathComponent("deadbeefdeadbeef.pub")
        let metaURL = registryURL.appendingPathComponent("deadbeefdeadbeef.meta")
        try Data("PUBLIC KEY".utf8).write(to: pubURL)
        try Data("{\"label\":\"Old signer\"}".utf8).write(to: metaURL)

        try service.removeSigner(fingerprint: "deadbeefdeadbeef")

        XCTAssertFalse(FileManager.default.fileExists(atPath: pubURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: metaURL.path))
    }

    private func permissions(at path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let value = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        return value.intValue
    }
}
