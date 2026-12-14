import XCTest
@testable import LSPClient

/// Covers the pure, self-contained parts of the stderr-drain / UTF-16 /
/// heartbeat-timeout fixes. The stderr pipe drain itself needs a live child
/// process to exercise and is verified manually (see the PR body); these tests
/// pin the behavior that is a pure function of the parsing / policy paths.
final class LSPClientStderrUtf16PingTests: XCTestCase {

    // MARK: - Defect 3: heartbeat ping timeout budget

    func testHarnPingUsesFiveSecondBudget() {
        XCTAssertEqual(DebugAdapterClient.timeoutNanos(for: "harnPing"), 5_000_000_000)
    }

    func testHarnPingMatchesOtherFastMetadataQueries() {
        // harnPing must share the fast lane, not fall through to the 30s default.
        XCTAssertEqual(
            DebugAdapterClient.timeoutNanos(for: "harnPing"),
            DebugAdapterClient.timeoutNanos(for: "threads")
        )
        XCTAssertNotEqual(
            DebugAdapterClient.timeoutNanos(for: "harnPing"),
            DebugAdapterClient.timeoutNanos(for: "someUnknownCommand")
        )
    }

    func testUnknownCommandStillFallsToDefault() {
        XCTAssertEqual(DebugAdapterClient.timeoutNanos(for: "someUnknownCommand"), 30_000_000_000)
    }

    // MARK: - Defect 2: UTF-16 code-unit offsets for ParameterInformation.label

    func testAsciiOffsetsSliceAsExpected() {
        // "fn add(a: i32, b: i32)" — the "a: i32" parameter spans UTF-16 [7, 13).
        let label = "fn add(a: i32, b: i32)"
        XCTAssertEqual(
            LanguageServerClient.parameterLabelSlice(offsets: [7, 13], in: label),
            "a: i32"
        )
    }

    func testEmojiInLabelUsesUtf16NotGraphemeOffsets() {
        // "🚀 f(x)" — the rocket is 2 UTF-16 code units (one surrogate pair) but a
        // single grapheme. The parameter "x" sits at UTF-16 offsets [5, 6).
        // Grapheme-based indexing (the old bug) would have sliced the wrong span.
        let label = "🚀 f(x)"
        XCTAssertEqual(label.utf16.count, 7)
        XCTAssertEqual(
            LanguageServerClient.parameterLabelSlice(offsets: [5, 6], in: label),
            "x"
        )
    }

    func testOffsetsBeyondLabelAreClamped() {
        let label = "abc"
        XCTAssertEqual(
            LanguageServerClient.parameterLabelSlice(offsets: [1, 999], in: label),
            "bc"
        )
    }

    func testReversedRangeFallsBackToWholeLabel() {
        let label = "abc"
        XCTAssertEqual(
            LanguageServerClient.parameterLabelSlice(offsets: [2, 1], in: label),
            label
        )
    }

    func testNegativeStartIsClampedToZero() {
        let label = "abc"
        XCTAssertEqual(
            LanguageServerClient.parameterLabelSlice(offsets: [-5, 2], in: label),
            "ab"
        )
    }
}
