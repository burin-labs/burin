import Foundation
import XCTest

@testable import BurinCore

/// Guards the canonical "collapse-to-nil" String helpers in
/// `Sources/BurinCore/Common/StringTrimming.swift`. The two variants exist
/// precisely because ~35 call sites split on trim-vs-no-trim semantics; a
/// regression that merged them would silently change behavior at every site
/// that relied on the distinction, so both are pinned here.
final class StringTrimmingTests: XCTestCase {
    // MARK: - trimmedNonEmpty (trims first, then nils-if-empty)

    func testTrimmedNonEmptyReturnsTrimmedValue() {
        XCTAssertEqual("  hello  ".trimmedNonEmpty, "hello")
        XCTAssertEqual("\n\tworld\n".trimmedNonEmpty, "world")
        XCTAssertEqual("plain".trimmedNonEmpty, "plain")
    }

    func testTrimmedNonEmptyNilsWhitespaceOnly() {
        XCTAssertNil("".trimmedNonEmpty)
        XCTAssertNil("   ".trimmedNonEmpty)
        XCTAssertNil("\n\t  \n".trimmedNonEmpty)
    }

    func testTrimmedNonEmptyOptional() {
        let present: String? = "  x  "
        let blank: String? = "   "
        let none: String? = nil
        XCTAssertEqual(present.trimmedNonEmpty, "x")
        XCTAssertNil(blank.trimmedNonEmpty)
        XCTAssertNil(none.trimmedNonEmpty)
    }

    // MARK: - nilIfEmpty (NO trim — whitespace is significant)

    func testNilIfEmptyDoesNotTrim() {
        // The whole point: a whitespace-only string is NOT empty here.
        XCTAssertEqual("   ".nilIfEmpty, "   ")
        XCTAssertEqual("  hello  ".nilIfEmpty, "  hello  ")
        XCTAssertEqual("plain".nilIfEmpty, "plain")
    }

    func testNilIfEmptyNilsOnlyTrulyEmpty() {
        XCTAssertNil("".nilIfEmpty)
    }

    func testNilIfEmptyOptional() {
        let present: String? = "  x  "
        let empty: String? = ""
        let none: String? = nil
        XCTAssertEqual(present.nilIfEmpty, "  x  ")
        XCTAssertNil(empty.nilIfEmpty)
        XCTAssertNil(none.nilIfEmpty)
    }

    // MARK: - The two variants diverge on whitespace-only input

    func testVariantsDivergeOnWhitespace() {
        let whitespace = "   \n  "
        XCTAssertNil(whitespace.trimmedNonEmpty)
        XCTAssertEqual(whitespace.nilIfEmpty, whitespace)
    }
}
