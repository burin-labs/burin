//
//  LifecycleBreakpointTests.swift
//  BurinAppTests
//
//  Covers persistence + filter-id round-trip for the Harn-lifecycle
//  breakpoint toggles surfaced through the Breakpoints sidebar
//  (B-06 of epic #940). The DAP wire send is exercised end-to-end in
//  the integration tests; this suite locks the encoding contract.
//

@testable import BurinApp
import XCTest
import AcceptanceSupport

final class LifecycleBreakpointTests: XCTestCase {
    func testEveryCaseHasDistinctFilterId() {
        let ids = LifecycleBreakpoint.allCases.map(\.rawValue)
        XCTAssertEqual(Set(ids).count, ids.count, "filter ids must be unique")
        for id in ids {
            XCTAssertFalse(id.isEmpty)
            XCTAssertTrue(id.hasPrefix("break-on-"), "filter ids must use DAP convention")
        }
    }

    func testRoundTripThroughUserDefaults() {
        let defaults = makeIsolatedDefaults()
        let original: Set<LifecycleBreakpoint> = [.suspend, .drainDecision]
        LifecycleBreakpoint.persist(original, defaults: defaults)
        let recovered = LifecycleBreakpoint.restorePersisted(defaults: defaults)
        XCTAssertEqual(recovered, original)
    }

    func testEmptyPersistenceRecoversEmptySet() {
        let defaults = makeIsolatedDefaults()
        let recovered = LifecycleBreakpoint.restorePersisted(defaults: defaults)
        XCTAssertTrue(recovered.isEmpty)
    }

    func testUnknownFilterIdsAreDroppedOnRestore() {
        let defaults = makeIsolatedDefaults()
        defaults.set(["break-on-suspend", "break-on-galaxy"], forKey: LifecycleBreakpoint.persistenceKey)
        let recovered = LifecycleBreakpoint.restorePersisted(defaults: defaults)
        XCTAssertEqual(recovered, [.suspend])
    }

    func testDisplayLabelsAreUserFacing() {
        for filter in LifecycleBreakpoint.allCases {
            XCTAssertTrue(filter.displayLabel.hasPrefix("Stop on"))
        }
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "LifecycleBreakpointTests-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}
