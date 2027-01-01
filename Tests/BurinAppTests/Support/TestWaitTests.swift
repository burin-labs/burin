import AcceptanceSupport
import XCTest

/// Every window test relies on these waits, so a wait that gives up quietly would hide failures.
@MainActor
final class TestWaitTests: XCTestCase {
    func testItReturnsWhenTheStateArrives() {
        var arrived = false
        DispatchQueue.main.async { arrived = true }
        XCTAssertTrue(TestWait.until("the block ran") { arrived })
    }

    func testItFailsWithWhatItWaitedForAndLastSaw() {
        XCTExpectFailure("The wait must fail.") {
            $0.compactDescription.contains("never saw the new title") && $0.compactDescription.contains("last seen: old")
        }
        XCTAssertFalse(TestWait.until("the new title", limit: 0.05, lastSeen: { "old" }) { false })
    }

    func testAnAsyncWaitLetsMainActorTasksRun() async {
        var arrived = false
        Task { arrived = true }
        let reached = await TestWait.until("the task ran") { arrived }
        XCTAssertTrue(reached)
    }

    func testSteadyOutlastsAValueThatChangesInSteps() {
        var value = 0
        func step() {
            value += 1
            if value < 20 { DispatchQueue.main.async(execute: step) }
        }
        DispatchQueue.main.async(execute: step)
        XCTAssertEqual(TestWait.steady("the value") { value }, 20)
    }

    func testSteadyFailsWhenTheValueNeverStops() {
        var value = 0
        XCTExpectFailure("The wait must fail.") { $0.compactDescription.contains("the value stop changing") }
        TestWait.steady("the value", limit: 0.05) { value += 1; return value }
    }
}
