//
//  AgentProgressActivityStampTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

/// `AgentProgress.lastActivityAt` is the liveness signal the IDE/TUI heartbeat
/// ages. Every fresh progress object *is* an activity event, so it must default
/// to the construction instant, and an explicit value must round-trip.
final class AgentProgressActivityStampTests: XCTestCase {
    func testLastActivityDefaultsToConstructionInstant() {
        let before = Date()
        let progress = AgentProgress(currentStep: 1, description: "edit", startTime: before)
        let after = Date()
        XCTAssertGreaterThanOrEqual(progress.lastActivityAt, before)
        XCTAssertLessThanOrEqual(progress.lastActivityAt, after)
    }

    func testLastActivityRoundTripsExplicitValue() {
        let stamp = Date(timeIntervalSince1970: 1_000_000)
        let progress = AgentProgress(
            currentStep: 2,
            description: "verify",
            startTime: Date(),
            lastActivityAt: stamp
        )
        XCTAssertEqual(progress.lastActivityAt, stamp)
    }
}
