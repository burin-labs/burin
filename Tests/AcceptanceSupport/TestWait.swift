import Foundation
import XCTest

/// Waits for a state instead of for an amount of time. A fixed pause is right on
/// one machine and too short on a busy one, and then the test fails on whatever it
/// checks next. These say what they waited for and what they last saw.
///
/// The limit only decides how long a broken test takes to fail.
public enum TestWait {
    /// Runs the main run loop until `reached` holds. `what` completes "never saw …";
    /// `lastSeen` is worked out only when the wait gives up.
    @MainActor
    @discardableResult
    public static func until(
        _ what: String, limit: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line,
        lastSeen: @autoclosure () -> String = "", _ reached: () -> Bool
    ) -> Bool {
        let start = Date()
        while !reached() {
            guard -start.timeIntervalSinceNow < limit else {
                XCTFail(failure(what, start, lastSeen()), file: file, line: line)
                return false
            }
            turn()
        }
        return true
    }

    /// The same for an async test, whose main actor tasks need the actor to be free.
    @MainActor
    @discardableResult
    public static func until(
        _ what: String, limit: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line,
        lastSeen: @autoclosure () -> String = "", _ reached: () -> Bool
    ) async -> Bool {
        let start = Date()
        while !reached() {
            guard -start.timeIntervalSinceNow < limit, !Task.isCancelled else {
                XCTFail(failure(what, start, lastSeen()), file: file, line: line)
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Runs the main run loop until `value` is the same for `turns` turns in a row, and
    /// returns it. For layout that arrives in steps with no end to ask about. It counts
    /// turns, not time, so a slow machine gets as many chances to change the value as a
    /// fast one. Work still on another thread is not seen: where there is a state to ask
    /// for, use `until`.
    @MainActor
    @discardableResult
    public static func steady<Value: Equatable>(
        _ what: String, turns: Int = 10, limit: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line,
        _ value: () -> Value
    ) -> Value {
        let start = Date()
        var last = value()
        var same = 0
        while same < turns {
            guard -start.timeIntervalSinceNow < limit else {
                XCTFail(failure("\(what) stop changing", start, "\(last)"), file: file, line: line)
                return last
            }
            turn()
            let now = value()
            same = now == last ? same + 1 : 0
            last = now
        }
        return last
    }

    /// One turn of the main run loop, for work tied to a turn, such as closing an undo
    /// group. It waits for nothing: use `until` or `steady` for anything that takes time.
    @MainActor
    public static func oneTurn() { turn(0.002) }

    /// `run(until:)` returns at once when the loop has nothing to wait on.
    @MainActor
    private static func turn(_ length: TimeInterval = 0.01) {
        let end = Date().addingTimeInterval(length)
        repeat { RunLoop.main.run(until: end) } while Date() < end
    }

    private static func failure(_ what: String, _ start: Date, _ lastSeen: String) -> String {
        let seconds = String(format: "%.1f", -start.timeIntervalSinceNow)
        return "never saw \(what) in \(seconds) s" + (lastSeen.isEmpty ? "" : "; last seen: \(lastSeen)")
    }
}
