//
//  BurinOTelSettingsTests.swift
//  BurinCoreTests
//
//  Coverage for the local OpenTelemetry exporter settings facade —
//  env-var precedence, UserDefaults round-trip, and the
//  `applyToEnvironment` contract that hands `HARN_OTEL_*` env vars
//  through to spawned Harn child processes.
//

import XCTest
@testable import BurinCore
import AcceptanceSupport

final class BurinOTelSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        // Unique suite per test so self-hosted CI runners can't leak
        // state between invocations — `removePersistentDomain` only
        // evicts in-memory state lazily on macOS, which makes the
        // "stored value from a previous test" flake visible in the
        // wrong order.
        suiteName = "BurinOTelSettingsTests.\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testDisabledByDefault() {
        XCTAssertFalse(BurinOTelSettings.isEnabled(userDefaults: defaults, environment: [:]))
    }

    func testEnabledViaUserDefaults() {
        BurinOTelSettings.save(
            enabled: true,
            endpoint: "http://localhost:4318",
            serviceName: nil,
            userDefaults: defaults
        )
        XCTAssertTrue(BurinOTelSettings.isEnabled(userDefaults: defaults, environment: [:]))
        XCTAssertEqual(
            BurinOTelSettings.endpoint(userDefaults: defaults, environment: [:]),
            "http://localhost:4318"
        )
        XCTAssertEqual(
            BurinOTelSettings.serviceName(userDefaults: defaults, environment: [:]),
            BurinOTelSettings.defaultServiceName
        )
    }

    func testEnvVarOverridesEnabled() {
        // UserDefaults says false, but env var asserts enabled.
        XCTAssertTrue(BurinOTelSettings.isEnabled(
            userDefaults: defaults,
            environment: [BurinOTelSettings.enabledEnvKey: "1"]
        ))
    }

    func testEnvVarOverridesEndpointAndServiceName() {
        BurinOTelSettings.save(
            enabled: true,
            endpoint: "http://stored.example:4318",
            serviceName: "stored-service",
            userDefaults: defaults
        )

        let env = [
            BurinOTelSettings.endpointEnvKey: "http://env.example:4318",
            BurinOTelSettings.serviceNameEnvKey: "env-service"
        ]
        XCTAssertEqual(
            BurinOTelSettings.endpoint(userDefaults: defaults, environment: env),
            "http://env.example:4318",
            "env override must win over stored UserDefaults value"
        )
        XCTAssertEqual(
            BurinOTelSettings.serviceName(userDefaults: defaults, environment: env),
            "env-service"
        )
    }

    func testWhitespaceOnlyEndpointTreatedAsUnset() {
        defaults.set("   ", forKey: BurinOTelSettings.endpointDefaultsKey)
        XCTAssertNil(BurinOTelSettings.endpoint(userDefaults: defaults, environment: [:]))
    }

    func testApplyToEnvironmentNoopWhenDisabled() {
        BurinOTelSettings.save(
            enabled: false,
            endpoint: "http://localhost:4318",
            serviceName: nil,
            userDefaults: defaults
        )

        let result = BurinOTelSettings.applyToEnvironment(
            baseEnvironment: ["EXISTING": "value"],
            userDefaults: defaults,
            hostEnvironment: [:]
        )
        XCTAssertEqual(result, ["EXISTING": "value"])
        XCTAssertNil(result[BurinOTelSettings.endpointHarnEnvKey])
        XCTAssertNil(result[BurinOTelSettings.serviceNameHarnEnvKey])
    }

    func testApplyToEnvironmentNoopWhenEnabledButEndpointMissing() {
        defaults.set(true, forKey: BurinOTelSettings.enabledDefaultsKey)
        // No endpoint stored or in env. The exporter must NOT activate
        // — a half-configured state has to stay quiet.
        let result = BurinOTelSettings.applyToEnvironment(
            baseEnvironment: [:],
            userDefaults: defaults,
            hostEnvironment: [:]
        )
        XCTAssertNil(result[BurinOTelSettings.endpointHarnEnvKey])
    }

    func testApplyToEnvironmentInjectsHarnVars() {
        BurinOTelSettings.save(
            enabled: true,
            endpoint: "http://localhost:4318",
            serviceName: "burin-tui",
            userDefaults: defaults
        )

        let result = BurinOTelSettings.applyToEnvironment(
            baseEnvironment: [:],
            userDefaults: defaults,
            hostEnvironment: [:]
        )
        XCTAssertEqual(
            result[BurinOTelSettings.endpointHarnEnvKey],
            "http://localhost:4318"
        )
        XCTAssertEqual(
            result[BurinOTelSettings.serviceNameHarnEnvKey],
            "burin-tui"
        )
    }

    func testApplyToEnvironmentDoesNotClobberExistingHarnVars() {
        // Existing Harn-side env wins — operators can override
        // per-invocation without changing settings.
        BurinOTelSettings.save(
            enabled: true,
            endpoint: "http://stored.example:4318",
            serviceName: "stored-service",
            userDefaults: defaults
        )

        let result = BurinOTelSettings.applyToEnvironment(
            baseEnvironment: [
                BurinOTelSettings.endpointHarnEnvKey: "http://override.example:4318",
                BurinOTelSettings.serviceNameHarnEnvKey: "override-service"
            ],
            userDefaults: defaults,
            hostEnvironment: [:]
        )

        XCTAssertEqual(
            result[BurinOTelSettings.endpointHarnEnvKey],
            "http://override.example:4318"
        )
        XCTAssertEqual(
            result[BurinOTelSettings.serviceNameHarnEnvKey],
            "override-service"
        )
    }

    func testSaveClearsServiceNameWhenDefault() {
        BurinOTelSettings.save(
            enabled: true,
            endpoint: "http://localhost:4318",
            serviceName: BurinOTelSettings.defaultServiceName,
            userDefaults: defaults
        )
        // Don't store the default — keeps UserDefaults clean and the
        // user can rename the default in a future release without
        // upgrading every existing install.
        XCTAssertNil(defaults.string(forKey: BurinOTelSettings.serviceNameDefaultsKey))
    }

    func testSaveClearsEmptyEndpoint() {
        defaults.set("http://stale.example:4318", forKey: BurinOTelSettings.endpointDefaultsKey)
        BurinOTelSettings.save(
            enabled: false,
            endpoint: "",
            serviceName: nil,
            userDefaults: defaults
        )
        XCTAssertNil(defaults.string(forKey: BurinOTelSettings.endpointDefaultsKey))
    }
}
