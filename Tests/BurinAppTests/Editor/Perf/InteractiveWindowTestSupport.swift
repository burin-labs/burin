import XCTest

enum InteractiveWindowTestSupport {
    static let enableWindowTestsEnvKey = "BURIN_ENABLE_INTERACTIVE_WINDOW_TESTS"

    static func requireRealWindowHost(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment[enableWindowTestsEnvKey] == "1",
            "Requires a real NSWindow host and is skipped by default to keep `swift test` non-intrusive. Re-run with \(enableWindowTestsEnvKey)=1.",
            file: file,
            line: line
        )
    }
}
