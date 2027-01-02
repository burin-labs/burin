import XCTest
@testable import BurinCore

/// Native file-reader and observer checks through the shared Rust resolver.
/// All filesystem access goes through a tmpdir so the tests don't touch
/// the developer's real ~/.burin/.
final class FeatureFlagsTests: XCTestCase {

    private var tmpdir: URL!
    private let fixtureNow = ISO8601DateFormatter().date(from: "2026-05-27T00:05:00Z")!

    override func setUpWithError() throws {
        tmpdir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-flags-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpdir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpdir)
    }

    private func makeFlags() -> FeatureFlags {
        FeatureFlags(
            basePath: { [tmpdir] in tmpdir! },
            now: { [fixtureNow] in fixtureNow }
        )
    }

    private func writeCache(_ json: String) throws {
        try json.write(
            to: tmpdir.appendingPathComponent("flags.json"),
            atomically: true,
            encoding: .utf8
        )
    }

    private func writeOverlay(_ json: String) throws {
        try json.write(
            to: tmpdir.appendingPathComponent("flags.local.json"),
            atomically: true,
            encoding: .utf8
        )
    }

    func testFallbackWhenCacheMissing() {
        let flags = makeFlags()
        flags.refreshFromDisk()
        XCTAssertEqual(
            flags.variant("portal.session_breakdown").variant,
            "off"
        )
        XCTAssertEqual(
            flags.variant("portal.session_breakdown").source,
            .default
        )
    }

    func testServerCacheValuesAreResolved() throws {
        try writeCache(#"""
        {
          "evaluated_at": "2026-05-27T00:00:00Z",
          "context": { "userId": "u-1", "project": "/proj", "env": "production", "role": "admin" },
          "flags": {
            "portal.session_breakdown": { "variant": "on", "source": "rollout" },
            "ui.dark_default": { "variant": "off", "source": "default" }
          }
        }
        """#)
        let flags = makeFlags()
        flags.refreshFromDisk()
        XCTAssertTrue(flags.isEnabled("portal.session_breakdown"))
        XCTAssertEqual(flags.variant("portal.session_breakdown").source, .rollout)
        XCTAssertFalse(flags.isEnabled("ui.dark_default"))
    }

    func testConstructorReadsExistingCache() throws {
        try writeCache(#"""
        {
          "evaluated_at": "2026-05-27T00:00:00Z",
          "context": { "userId": "u-1", "project": "/proj", "env": "production", "role": "admin" },
          "flags": { "x.y": { "variant": "on", "source": "rollout" } }
        }
        """#)

        let flags = makeFlags()

        XCTAssertTrue(flags.isEnabled("x.y"))
        XCTAssertEqual(flags.variant("x.y").source, .rollout)
    }

    func testLocalOverlayBeatsServerCache() throws {
        try writeCache(#"""
        {
          "evaluated_at": "2026-05-27T00:00:00Z",
          "context": { "userId": "u-1", "project": null, "env": "production", "role": "member" },
          "flags": { "x.y": { "variant": "on", "source": "rollout" } }
        }
        """#)
        try writeOverlay(#"""
        { "x.y": "off", "p.q": true }
        """#)
        let flags = makeFlags()
        flags.refreshFromDisk()
        let xy = flags.variant("x.y")
        XCTAssertEqual(xy.variant, "off")
        XCTAssertEqual(xy.source, .local)
        let pq = flags.variant("p.q")
        XCTAssertEqual(pq.variant, "on")
        XCTAssertEqual(pq.source, .local)
    }

    func testEffectiveVariantsMergesOverlayOverCache() throws {
        // bc#4282: the host injects this merged map into pipeline_input so the
        // sandboxed agent loop resolves harn-side flags without reading ~/.burin.
        try writeCache(#"""
        {
          "evaluated_at": "2026-05-27T00:00:00Z",
          "context": { "userId": "u-1", "project": null, "env": "production", "role": "member" },
          "flags": {
            "agent.a": { "variant": "on", "source": "rollout" },
            "agent.b": { "variant": "low", "source": "rollout" }
          }
        }
        """#)
        // Overlay flips agent.a off (wins over cache) and still names a flag that is gone.
        try writeOverlay(#"{ "agent.a": false, "agent.stop_policy": "escalate_single" }"#)
        let flags = makeFlags()
        flags.refreshFromDisk()
        let variants = flags.effectiveVariants()
        XCTAssertEqual(variants["agent.a"], "off")
        XCTAssertEqual(variants["agent.b"], "low")
        XCTAssertEqual(variants["agent.stop_policy"], "escalate_single")
        // A flag present in neither file is absent (harn resolves it to fallback).
        XCTAssertNil(variants["agent.missing"])
    }

    func testEffectiveVariantsIsEmptyWhenNoFlags() {
        let flags = makeFlags()
        flags.refreshFromDisk()
        XCTAssertTrue(flags.effectiveVariants().isEmpty)
    }

    func testRequestedSnapshotDistinguishesUnreadableOverlayAndTracksRequestsWithoutValueChanges() throws {
        let flags = makeFlags()
        XCTAssertTrue(flags.snapshot().requestsValid)
        try Data([0xff]).write(to: tmpdir.appendingPathComponent("flags.local.json"))
        flags.refreshFromDisk()
        XCTAssertFalse(flags.snapshot().requestsValid)
        XCTAssertTrue(flags.snapshot().requestedVariants.isEmpty)
        try writeCache(#"{"evaluated_at":"2026-05-27T00:00:00Z","flags":{"same":{"variant":"on","source":"local"}}}"#)
        try writeOverlay("{}")
        flags.refreshFromDisk()
        XCTAssertTrue(flags.snapshot().requestsValid)
        XCTAssertTrue(flags.snapshot().requestedVariants.isEmpty)
        try writeOverlay(#"{"same":true}"#)
        flags.refreshFromDisk()
        XCTAssertEqual(flags.snapshot().variants, ["same": "on"])
        XCTAssertEqual(flags.snapshot().requestedVariants, ["same": "on"])
    }

    func testBooleanOverlayShorthand() throws {
        try writeOverlay(#"""
        { "a.b": true, "c.d": false, "e.f": "experimental" }
        """#)
        let flags = makeFlags()
        flags.refreshFromDisk()
        XCTAssertEqual(flags.variant("a.b").variant, "on")
        XCTAssertEqual(flags.variant("c.d").variant, "off")
        XCTAssertEqual(flags.variant("e.f").variant, "experimental")
    }

    func testMalformedCacheReturnsFallback() throws {
        try writeCache("{ not valid json")
        let flags = makeFlags()
        flags.refreshFromDisk()
        XCTAssertEqual(flags.variant("anything").variant, "off")
        XCTAssertEqual(flags.variant("anything").source, .default)
    }

    func testStaleCacheFallsBackButLocalOverrideStillWins() throws {
        try writeCache(#"""
        {
          "evaluated_at": "2026-05-26T00:00:00Z",
          "context": {},
          "flags": {
            "server.only": { "variant": "on", "source": "rollout" },
            "locally.pinned": { "variant": "on", "source": "rollout" }
          }
        }
        """#)
        try writeOverlay(#"{ "locally.pinned": true }"#)

        let flags = makeFlags()

        XCTAssertEqual(flags.variant("server.only").source, .default)
        XCTAssertEqual(flags.variant("server.only").variant, "off")
        XCTAssertEqual(flags.variant("locally.pinned").source, .local)
        XCTAssertEqual(flags.variant("locally.pinned").variant, "on")
    }

    func testCachePolicyFixtureDefinesThreeRefreshIntervalsOfFreshness() {
        XCTAssertEqual(FeatureFlagCachePolicy.shared.refreshIntervalSeconds, 300)
        XCTAssertEqual(FeatureFlagCachePolicy.shared.maximumCacheAgeSeconds, 900)
        XCTAssertEqual(FeatureFlagCachePolicy.shared.maximumFutureSkewSeconds, 300)
    }

    func testObserverFiresOnChange() throws {
        try writeCache(#"""
        {
          "evaluated_at": "2026-05-27T00:00:00Z",
          "context": { "userId": null, "project": null, "env": "production", "role": "member" },
          "flags": { "x.y": { "variant": "off", "source": "default" } }
        }
        """#)
        let flags = makeFlags()
        flags.refreshFromDisk()

        let expectation = XCTestExpectation(description: "observer called with new variant")
        let token = flags.observe { key, value in
            if key == "x.y" && value.variant == "on" {
                expectation.fulfill()
            }
        }
        defer { flags.cancel(token) }

        try writeCache(#"""
        {
          "evaluated_at": "2026-05-27T00:00:01Z",
          "context": { "userId": null, "project": null, "env": "production", "role": "member" },
          "flags": { "x.y": { "variant": "on", "source": "rollout" } }
        }
        """#)
        flags.refreshFromDisk()
        wait(for: [expectation], timeout: 1.0)
    }

    func testObserversReceiveResolvedFallbackWhenAnOverrideDisappears() throws {
        for replacement in ["{}", "malformed", nil] as [String?] {
            try writeOverlay(#"{ "launch.ipadCompanion": true }"#)
            let flags = makeFlags()
            var changes: [(String, FlagValue)] = []
            let token = flags.observe { changes.append(($0, $1)) }
            defer { flags.cancel(token) }
            if let replacement {
                try writeOverlay(replacement)
            } else {
                try FileManager.default.removeItem(at: tmpdir.appendingPathComponent("flags.local.json"))
            }

            XCTAssertTrue(flags.refreshFromDisk())
            XCTAssertEqual(changes.map { $0.0 }, ["launch.ipadCompanion"])
            XCTAssertEqual(changes.map { $0.1 }, [FlagValue(variant: "off", source: .default)])
            XCTAssertEqual(flags.variant("launch.ipadCompanion"), changes.first?.1)
            XCTAssertFalse(flags.refreshFromDisk())
            XCTAssertEqual(changes.count, 1)
        }
    }

    func testRemovedServerCacheNotifiesWithTheResolvedDefault() throws {
        try writeCache(#"""
        {
          "evaluated_at": "2026-05-27T00:00:00Z",
          "context": {},
          "flags": { "launch.ipadCompanion": { "variant": "on", "source": "rollout" } }
        }
        """#)
        let flags = makeFlags()
        var changes: [FlagValue] = []
        let token = flags.observe { _, value in changes.append(value) }
        defer { flags.cancel(token) }
        try FileManager.default.removeItem(at: tmpdir.appendingPathComponent("flags.json"))

        XCTAssertTrue(flags.refreshFromDisk())
        XCTAssertEqual(changes, [FlagValue(variant: "off", source: .default)])
        XCTAssertEqual(flags.variant("launch.ipadCompanion"), changes.first)
    }

    func testRemovedOverrideNotifiesWithTheRemainingServerValue() throws {
        try writeCache(#"""
        {
          "evaluated_at": "2026-05-27T00:00:00Z",
          "context": {},
          "flags": { "launch.ipadCompanion": { "variant": "on", "source": "rollout" } }
        }
        """#)
        try writeOverlay(#"{ "launch.ipadCompanion": false }"#)
        let flags = makeFlags()
        var changes: [FlagValue] = []
        let token = flags.observe { _, value in changes.append(value) }
        defer { flags.cancel(token) }
        try writeOverlay("{}")

        XCTAssertTrue(flags.refreshFromDisk())
        XCTAssertEqual(changes, [FlagValue(variant: "on", source: .rollout)])
        XCTAssertEqual(flags.variant("launch.ipadCompanion"), changes.first)
    }

    func testMalformedOverlayRefusesAllLocalEntriesAndKeepsServerValues() throws {
        try writeCache(#"{"evaluated_at":"2026-05-27T00:00:00Z","flags":{"server":{"variant":"enabled","source":"rollout"}}}"#)
        try writeOverlay(#"{"local":true}"#)
        let flags = makeFlags()
        XCTAssertTrue(flags.isEnabled("local"), "the known overlay must be reached")
        XCTAssertTrue(flags.isEnabled("server"), "the known cache must be reached")

        for invalid in ["17", "1", "null", "{}", "[]"] {
            try writeOverlay("{\"local\":true,\"invalid\":\(invalid)}")
            flags.refreshFromDisk()
            XCTAssertEqual(flags.effectiveVariants(), ["server": "enabled"])
            XCTAssertFalse(flags.isEnabled("local"))
            XCTAssertEqual(flags.variant("server").source, .rollout)
        }
    }

    func testNativeFreshnessLimitsAreInclusiveAndExpiryNotifiesOnce() throws {
        try writeCache(#"{"evaluated_at":"2026-05-27T00:00:00Z","flags":{"server":{"variant":"true","source":"override"}}}"#)
        let evaluatedAt = ISO8601DateFormatter().date(from: "2026-05-27T00:00:00Z")!
        let clock = MutexBox<Date>(initialState: evaluatedAt.addingTimeInterval(-300))
        let flags = FeatureFlags(basePath: { [tmpdir] in tmpdir! }, now: { clock.withLock { $0 } })
        XCTAssertTrue(flags.isEnabled("server"), "the future-skew boundary is inclusive")
        clock.withLock { $0 = evaluatedAt.addingTimeInterval(-300.001) }
        XCTAssertTrue(flags.refreshFromDisk())
        XCTAssertFalse(flags.isEnabled("server"), "excessively future-dated values are refused")
        clock.withLock { $0 = evaluatedAt.addingTimeInterval(-300) }
        XCTAssertTrue(flags.refreshFromDisk())
        clock.withLock { $0 = evaluatedAt.addingTimeInterval(900) }
        XCTAssertFalse(flags.refreshFromDisk())
        XCTAssertTrue(flags.isEnabled("server"), "the expiry boundary is inclusive")
        var changes: [FlagValue] = []
        let token = flags.observe { _, value in changes.append(value) }
        defer { flags.cancel(token) }
        clock.withLock { $0 = evaluatedAt.addingTimeInterval(900.001) }
        XCTAssertTrue(flags.refreshFromDisk())
        XCTAssertEqual(changes, [FlagValue(variant: "off", source: .default)])
        XCTAssertFalse(flags.refreshFromDisk())
        XCTAssertEqual(flags.variant("unknown", fallback: "enabled").isOn, true)
        XCTAssertEqual(flags.variant("unknown", fallback: "experimental").isOn, false)
    }

    func testPreEpochFractionRetainsItsSignAtTheFreshnessCutoff() throws {
        try writeCache(#"{"evaluated_at":"1969-12-31T23:45:00Z","flags":{"server":{"variant":"on","source":"rollout"}}}"#)
        let clock = MutexBox<Date>(initialState: Date(timeIntervalSince1970: -0.5))
        let flags = FeatureFlags(basePath: { [tmpdir] in tmpdir! }, now: { clock.withLock { $0 } })
        XCTAssertTrue(flags.isEnabled("server"), "negative fractional time must remain before expiry")
        clock.withLock { $0 = Date(timeIntervalSince1970: 0) }
        XCTAssertFalse(flags.refreshFromDisk())
        XCTAssertTrue(flags.isEnabled("server"), "the epoch is exactly the inclusive expiry boundary")
        clock.withLock { $0 = Date(timeIntervalSince1970: 0.5) }
        XCTAssertTrue(flags.refreshFromDisk())
        XCTAssertFalse(flags.isEnabled("server"), "positive fractional time must expire the same cache")
    }

    func testDerivedEnabledStateDoesNotChangeTheCodableShape() throws {
        let original = FlagValue(variant: "enabled", source: .override)
        let encoded = try JSONEncoder().encode(original)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: String])
        XCTAssertEqual(fields, ["variant": "enabled", "source": "override"])
        XCTAssertEqual(try JSONDecoder().decode(FlagValue.self, from: encoded), original)
    }

    func testChurnGroundedEnrichmentResolverDefaultsOffAndHonorsOverrides() throws {
        let flags = makeFlags()

        XCTAssertFalse(
            IncrementalContextMaintenanceCoordinator.resolvedChurnGroundedEnrichmentEnabled(
                featureFlags: flags,
                environment: [:]
            )
        )

        try writeOverlay(#"""
        { "context.churn_grounded_enrichment": true }
        """#)
        flags.refreshFromDisk()

        XCTAssertTrue(
            IncrementalContextMaintenanceCoordinator.resolvedChurnGroundedEnrichmentEnabled(
                featureFlags: flags,
                environment: [:]
            )
        )
        XCTAssertFalse(
            IncrementalContextMaintenanceCoordinator.resolvedChurnGroundedEnrichmentEnabled(
                featureFlags: flags,
                environment: ["BURIN_CHURN_GROUNDED_ENRICHMENT": "off"]
            )
        )
        XCTAssertTrue(
            IncrementalContextMaintenanceCoordinator.resolvedChurnGroundedEnrichmentEnabled(
                featureFlags: flags,
                environment: ["BURIN_CHURN_GROUNDED_ENRICHMENT": "on"]
            )
        )
    }
}
