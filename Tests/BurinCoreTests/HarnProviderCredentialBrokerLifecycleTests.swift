import AcceptanceSupport
import XCTest
@testable import BurinCore

final class HarnProviderCredentialBrokerLifecycleTests: XCTestCase {
    func testDeadlineKillsAnUncooperativeHelperAndRedactsItsFinalDiagnostic() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("uncooperative-helper")
        try "#!/bin/sh\ntrap '' TERM\n/bin/cat >&2\nexec /bin/sleep 30\n"
            .write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let credential = "synthetic-\(UUID().uuidString)"
        let started = ContinuousClock.now
        let result = HarnProviderCredentialBroker.runHarn(
            binaryPath: helper.path,
            program: "nil",
            input: ["probe": credential],
            redacting: [credential],
            inheritedEnvironment: [:],
            deadlineSeconds: 1
        )

        let reason = try XCTUnwrap(result.reason)
        XCTAssertTrue(reason.contains("did not exit within"), reason)
        XCTAssertTrue(reason.contains("<redacted>"), "The helper must reach its final diagnostic before hanging")
        XCTAssertFalse(reason.contains(credential))
        XCTAssertFalse(reason.contains("reader completion is unmeasured"), reason)
        XCTAssertLessThan(started.duration(to: .now), .seconds(8))
    }

    func testFileBackedHelpersSurviveRepeatedStagingVerificationAndDeletion() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("broker-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = HarnProviderCredentialBroker.CredentialHelperBackend.file(
            path: directory.appendingPathComponent("secrets.json").path
        )
        let account = "burin.provider_auth_lifecycle/probe"
        let credential = "synthetic-\(UUID().uuidString)"
        let otherCredential = "synthetic-\(UUID().uuidString)"
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))

        func run<Input: Encodable>(
            _ iteration: Int,
            _ phase: String,
            program: String,
            input: Input
        ) -> HarnProviderCredentialBroker.CredentialHelperResult {
            // A fatal runtime signal bypasses XCTest assertions. Keep the last
            // reached helper phase in the subprocess runner's captured stderr.
            FileHandle.standardError.write(Data("broker lifecycle \(iteration)/32 \(phase)\n".utf8))
            return HarnProviderCredentialBroker.runHarn(
                binaryPath: binary,
                program: program,
                input: input,
                redacting: [credential, otherCredential],
                backend: backend,
                inheritedEnvironment: [:]
            )
        }

        for iteration in 1...32 {
            guard ContinuousClock.now < deadline else {
                XCTFail("Broker lifecycle probe exceeded its 120s budget at iteration \(iteration)")
                return
            }
            let staged = run(iteration, "stage", program: HarnProviderCredentialBroker.stageProgram,
                             input: [account: credential])
            XCTAssertEqual(staged, .succeeded)
            guard staged.succeeded else { return }

            let verified = run(
                iteration, "verify", program: HarnProviderCredentialBroker.verificationProgram,
                input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [account: credential])
            )
            XCTAssertEqual(verified, .succeeded)
            guard verified.succeeded else { return }

            let mismatch = run(
                iteration, "mismatch", program: HarnProviderCredentialBroker.verificationProgram,
                input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [account: otherCredential])
            )
            let mismatchReason = try XCTUnwrap(mismatch.reason)
            XCTAssertTrue(mismatchReason.contains("does not match"), mismatchReason)

            let missing = run(iteration, "missing digest", program: HarnProviderCredentialBroker.verificationProgram,
                              input: [account: String?.none])
            let missingReason = try XCTUnwrap(missing.reason)
            XCTAssertTrue(missingReason.contains("received no digest"), missingReason)
            for reason in [mismatchReason, missingReason] {
                XCTAssertFalse(reason.contains(credential))
                XCTAssertFalse(reason.contains(otherCredential))
                XCTAssertFalse(reason.contains("reader completion is unmeasured"), reason)
            }

            let deleted = run(iteration, "delete", program: HarnProviderCredentialBroker.deleteProgram,
                              input: [account])
            XCTAssertEqual(deleted, .succeeded)
            guard deleted.succeeded else { return }
            let afterDelete = run(
                iteration, "verify deleted", program: HarnProviderCredentialBroker.verificationProgram,
                input: HarnProviderCredentialBroker.verificationExpectedDigests(for: [account: credential])
            )
            XCTAssertFalse(afterDelete.succeeded, "Deletion must remove the previously verified value")
            let deletedReason = try XCTUnwrap(afterDelete.reason)
            XCTAssertFalse(deletedReason.contains(credential))
            XCTAssertFalse(deletedReason.contains("reader completion is unmeasured"), deletedReason)
            XCTAssertFalse(deletedReason.contains("did not exit within"), deletedReason)
        }
        XCTAssertLessThan(ContinuousClock.now, deadline, "All helper phases must finish inside the probe budget")
        FileHandle.standardError.write(Data("broker lifecycle complete: 32 cycles, 192 helpers\n".utf8))
    }
}
