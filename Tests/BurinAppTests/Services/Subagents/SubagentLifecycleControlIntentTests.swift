//
//  SubagentLifecycleControlIntentTests.swift
//  BurinAppTests
//
//  Covers the lifecycle-control intent envelope routed through
//  NotificationCenter between `SubagentSuspensionView` and
//  `ConversationManager+SubagentLifecycleControl`. Specifically locks
//  the new `.resumeFromSnapshot` shape introduced for B-05 (#945) so a
//  stale row with a snapshot reference reaches the dispatcher with the
//  snapshot path intact.
//

@testable import BurinApp
import BurinCore
import XCTest

@MainActor
final class SubagentLifecycleControlIntentTests: XCTestCase {
    func testIntentRoundTripsResumeFromSnapshot() {
        let intent = SubagentLifecycleControlIntent(
            kind: .resumeFromSnapshot,
            handle: "worker-stale",
            input: nil,
            continueTranscript: true,
            snapshotRef: "/var/.burin/snapshots/worker-stale.json"
        )

        let userInfo = intent.asUserInfo
        let recovered = SubagentLifecycleControlIntent.from(userInfo: userInfo)
        XCTAssertEqual(recovered, intent)
        XCTAssertEqual(recovered?.snapshotRef, "/var/.burin/snapshots/worker-stale.json")
        XCTAssertEqual(recovered?.kind, .resumeFromSnapshot)
    }

    func testResumeIntentDefaultsToNilSnapshotRef() {
        let intent = SubagentLifecycleControlIntent(
            kind: .resume,
            handle: "worker-live"
        )
        XCTAssertNil(intent.snapshotRef)
        XCTAssertTrue(intent.continueTranscript)
    }

    func testForgetIntentRoundTrips() {
        let intent = SubagentLifecycleControlIntent(kind: .forget, handle: "worker-stale")
        let recovered = SubagentLifecycleControlIntent.from(userInfo: intent.asUserInfo)
        XCTAssertEqual(recovered, intent)
    }
}
