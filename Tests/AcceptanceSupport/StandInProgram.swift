import Foundation

/// For tests that start programs which ignore every polite stop.
public enum StandInProgram {
    /// Shell condition: this test process still exists. Endless loops use it, as
    /// no teardown runs when the test process itself is killed or crashes.
    public static let testIsRunning = "kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null"
}
