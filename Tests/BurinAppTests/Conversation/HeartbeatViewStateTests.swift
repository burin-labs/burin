//
//  HeartbeatViewStateTests.swift
//  BurinAppTests
//

import BurinCore
import XCTest
@testable import BurinApp

/// Mirrors the TUI heartbeat chip's acceptance (#2697, wording #6632): hidden
/// off-turn, hidden while active, hidden while the quiet age still restates the
/// turn timer, warning/danger lanes with inclusive thresholds, fresh-on-missing,
/// and compact quiet-age formatting.
final class HeartbeatViewStateTests: XCTestCase {
    /// A run that has been going for `elapsed` and last did something
    /// `activityAgo` seconds back.
    private func progress(
        activityAgo seconds: TimeInterval,
        elapsed: TimeInterval = 120,
        now: Date
    ) -> AgentProgress {
        AgentProgress(
            currentStep: 1,
            description: "edit",
            startTime: now.addingTimeInterval(-elapsed),
            lastActivityAt: now.addingTimeInterval(-seconds)
        )
    }

    func testHiddenWhenNoActiveRun() {
        XCTAssertNil(HeartbeatViewState.chip(for: nil))
    }

    /// The defect behind "Thinking… working" (#6632, #6611): the chip used to
    /// render a calm "working" label directly beside the processing row, which
    /// already says the agent is working. Two words for one state.
    func testRecentActivityShowsNoChipBesideTheProcessingRow() {
        let now = Date()
        XCTAssertNil(HeartbeatViewState.chip(for: progress(activityAgo: 3, now: now), now: now))
    }

    func testGoingQuietSurfacesAgeInWarningLane() {
        let now = Date()
        let chip = HeartbeatViewState.chip(for: progress(activityAgo: 24, now: now), now: now)
        XCTAssertEqual(chip?.lane, .quietWarning)
        XCTAssertEqual(chip?.label, "nothing new for 24s")
        XCTAssertEqual(chip?.lane.foregroundColor, .orange)
        XCTAssertEqual(chip?.lane.isBold, false)
    }

    func testLongSilenceEscalatesToBoldDanger() {
        let now = Date()
        let chip = HeartbeatViewState.chip(for: progress(activityAgo: 130, elapsed: 400, now: now), now: now)
        XCTAssertEqual(chip?.lane, .quietDanger)
        XCTAssertEqual(chip?.label, "nothing new for 2:10")
        XCTAssertEqual(chip?.lane.foregroundColor, .red)
        XCTAssertEqual(chip?.lane.isBold, true)
    }

    /// The label has to say what the state means, not name the lane.
    func testLabelIsPlainEnoughToReadOnItsOwn() {
        let now = Date()
        let label = HeartbeatViewState.chip(for: progress(activityAgo: 24, now: now), now: now)?.label
        XCTAssertEqual(label, L10n.AgentMode.heartbeatQuiet("24s"))
        XCTAssertFalse(label?.contains("quiet") ?? true, "internal lane name leaked into the label: \(label ?? "nil")")
        XCTAssertFalse(label?.contains("working") ?? true, "restates the processing row: \(label ?? "nil")")
    }

    func testThresholdsAreInclusiveAtTheirBoundaries() {
        let now = Date()
        // Exactly at the warn boundary → warning lane.
        XCTAssertEqual(
            HeartbeatViewState.chip(for: progress(activityAgo: 20, now: now), now: now)?.lane,
            .quietWarning
        )
        // One below → no chip at all.
        XCTAssertNil(HeartbeatViewState.chip(for: progress(activityAgo: 19, now: now), now: now))
        // Exactly at the stall boundary → danger lane.
        XCTAssertEqual(
            HeartbeatViewState.chip(for: progress(activityAgo: 90, elapsed: 400, now: now), now: now)?.lane,
            .quietDanger
        )
        // One below the stall boundary → still warning.
        XCTAssertEqual(
            HeartbeatViewState.chip(for: progress(activityAgo: 89, elapsed: 400, now: now), now: now)?.lane,
            .quietWarning
        )
    }

    /// Nothing has landed yet, so the quiet age tracks the turn timer exactly. A
    /// chip here would climb in lockstep with a counter the user can already
    /// see. Mirrors the TUI's `no_output_yet_is_deduped_to_a_single_counter`.
    func testNoOutputYetIsDedupedAgainstTheTurnTimer() {
        let now = Date()
        XCTAssertNil(
            HeartbeatViewState.chip(for: progress(activityAgo: 45, elapsed: 45, now: now), now: now)
        )
    }

    /// A first tool call wedged from the start still has to shout past the stall
    /// line, dedupe or not.
    func testStallFromTheStartStillEscalates() {
        let now = Date()
        let chip = HeartbeatViewState.chip(for: progress(activityAgo: 95, elapsed: 95, now: now), now: now)
        XCTAssertEqual(chip?.lane, .quietDanger)
        XCTAssertEqual(chip?.label, "nothing new for 1:35")
    }

    func testGoneQuietAfterRealActivityStillShowsTheDistinctChip() {
        let now = Date()
        let chip = HeartbeatViewState.chip(for: progress(activityAgo: 45, elapsed: 300, now: now), now: now)
        XCTAssertEqual(chip?.lane, .quietWarning)
        XCTAssertEqual(chip?.label, "nothing new for 45s")
    }

    func testFutureActivityReadsAsFreshlyActive() {
        // Clock skew producing a future `lastActivityAt` clamps to age zero, not
        // a negative age or a false stall.
        let now = Date()
        XCTAssertNil(HeartbeatViewState.chip(for: progress(activityAgo: -30, now: now), now: now))
    }

    func testQuietAgeFormatting() {
        XCTAssertEqual(HeartbeatViewState.formatQuiet(0), "0s")
        XCTAssertEqual(HeartbeatViewState.formatQuiet(24), "24s")
        XCTAssertEqual(HeartbeatViewState.formatQuiet(59), "59s")
        XCTAssertEqual(HeartbeatViewState.formatQuiet(60), "1:00")
        XCTAssertEqual(HeartbeatViewState.formatQuiet(130), "2:10")
        XCTAssertEqual(HeartbeatViewState.formatQuiet(605), "10:05")
    }
}
