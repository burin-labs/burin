@testable import BurinCore
import Foundation
import XCTest
import AcceptanceSupport

final class CrashReporterTests: XCTestCase {

    // MARK: - CrashEvent codable

    func testCrashEventRoundTripsThroughJSON() throws {
        let event = CrashEvent(
            id: "fixed-id",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            kind: .pipelineFailure,
            host: "BurinApp",
            appVersion: "1.2.3",
            osName: "macOS",
            osVersion: "14.5.0",
            architecture: "arm64",
            message: "Rust VM exited with code 1",
            detail: "stderr tail here",
            sessionID: "session-uuid",
            context: ["pipeline_path": "auto", "model_id": "claude-sonnet-4-6"],
            backtrace: ["frame 0", "frame 1"]
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        let data = try encoder.encode(event)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(CrashEvent.self, from: data)

        XCTAssertEqual(decoded, event)
        XCTAssertEqual(decoded.schema, CrashEvent.schemaVersion)
    }

    func testPipelineFailureFactoryPopulatesContext() {
        let event = CrashEvent.pipelineFailure(
            host: "BurinApp",
            message: "boom",
            sessionID: "abc",
            pipelinePath: "auto",
            modelID: "claude-sonnet-4-6",
            provider: "anthropic",
            projectRoot: "/tmp/project",
            phase: "vm.run",
            exitCode: 137,
            detail: "signal 9"
        )

        XCTAssertEqual(event.kind, .pipelineFailure)
        XCTAssertEqual(event.host, "BurinApp")
        XCTAssertEqual(event.sessionID, "abc")
        XCTAssertEqual(event.detail, "signal 9")
        XCTAssertEqual(event.context["pipeline_path"], "auto")
        XCTAssertEqual(event.context["model_id"], "claude-sonnet-4-6")
        XCTAssertEqual(event.context["provider"], "anthropic")
        XCTAssertEqual(event.context["project_root"], "/tmp/project")
        XCTAssertEqual(event.context["phase"], "vm.run")
        XCTAssertEqual(event.context["exit_code"], "137")
    }

    // MARK: - Consent resolution

    func testConsentDefaultsToDisabled() {
        let defaults = makeIsolatedDefaults()
        let result = CrashConsent.resolve(environment: [:], userDefaults: defaults)
        XCTAssertFalse(result)
    }

    func testConsentEnvVarOverridesUserDefaults() {
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: CrashConsent.userDefaultsKey)

        // Env var set to "0" must beat the persisted true.
        XCTAssertFalse(CrashConsent.resolve(
            environment: ["BURIN_CRASH_REPORTING": "0"],
            userDefaults: defaults
        ))

        // And vice versa: env "1" enables even if defaults are false.
        defaults.set(false, forKey: CrashConsent.userDefaultsKey)
        XCTAssertTrue(CrashConsent.resolve(
            environment: ["BURIN_CRASH_REPORTING": "1"],
            userDefaults: defaults
        ))
    }

    func testConsentReadsUserDefaultsWhenEnvAbsent() {
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: CrashConsent.userDefaultsKey)
        XCTAssertTrue(CrashConsent.resolve(environment: [:], userDefaults: defaults))
    }

    // MARK: - LocalCrashReporter file persistence

    func testLocalCrashReporterPersistsEventToDisk() throws {
        let dir = makeTempDirectory()
        let reporter = LocalCrashReporter(
            host: "TestHost",
            appVersion: "0.0.1",
            crashesDirectory: dir
        )
        let event = CrashEvent(
            kind: .pipelineFailure,
            host: "TestHost",
            message: "test failure",
            context: ["k": "v"]
        )

        reporter.reportSync(event)

        let entries = try FileManager.default
            .contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".json") }
        XCTAssertEqual(entries.count, 1)

        let file = dir.appendingPathComponent(entries[0])
        let data = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(CrashEvent.self, from: data)

        XCTAssertEqual(decoded.message, "test failure")
        XCTAssertEqual(decoded.host, "TestHost")
        XCTAssertEqual(decoded.context["k"], "v")
    }

    func testLocalCrashReporterIsThreadSafe() throws {
        let dir = makeTempDirectory()
        let reporter = LocalCrashReporter(
            host: "TestHost",
            crashesDirectory: dir
        )

        let group = DispatchGroup()
        for index in 0..<20 {
            group.enter()
            DispatchQueue.global().async {
                reporter.report(CrashEvent(
                    kind: .pipelineFailure,
                    host: "TestHost",
                    message: "concurrent-\(index)"
                ))
                group.leave()
            }
        }
        group.wait()
        XCTAssertTrue(reporter.flush(timeout: 5.0), "Reporter write queue should drain")

        let entries = try FileManager.default
            .contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".json") }
        XCTAssertEqual(entries.count, 20)
    }

    // MARK: - Bootstrap / NoOp gating

    func testBootstrapInstallsNoOpReporterWhenConsentDenied() {
        let reporter = CrashReporting.bootstrap(host: "TestHost", consentOverride: false)
        XCTAssertFalse(reporter.isEnabled)
        XCTAssertTrue(CrashReporting.shared is NoOpCrashReporter)
        // Reset for downstream tests.
        CrashReporting.register(NoOpCrashReporter())
    }

    func testBootstrapInstallsLocalReporterWhenConsentGranted() {
        let reporter = CrashReporting.bootstrap(host: "TestHost", consentOverride: true)
        XCTAssertTrue(reporter.isEnabled)
        XCTAssertEqual(reporter.host, "TestHost")
        XCTAssertTrue(CrashReporting.shared is LocalCrashReporter)
        // Reset for downstream tests.
        CrashReporting.register(NoOpCrashReporter())
    }

    func testNoOpReporterDropsEventsSilently() {
        let reporter = NoOpCrashReporter()
        XCTAssertFalse(reporter.isEnabled)
        // No file system side effects to assert — just that this does
        // not crash and the protocol contract is upheld.
        reporter.install()
        reporter.report(CrashEvent(kind: .pipelineFailure, host: "x", message: "y"))
    }

    // MARK: - Helpers

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-reporter-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "CrashReporterTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        // Clean up via the suite name (a `Sendable` String) rather than
        // capturing the non-`Sendable` `UserDefaults` instance in the
        // `@Sendable` teardown block. `removePersistentDomain(forName:)`
        // clears the same backing store regardless of which handle calls it.
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        return defaults
    }
}
