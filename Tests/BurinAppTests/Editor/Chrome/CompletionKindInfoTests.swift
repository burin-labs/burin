import XCTest
import SwiftUI
@testable import BurinApp

final class CompletionKindInfoTests: XCTestCase {

    // MARK: - Icon Tests

    func testIconForKnownKinds() {
        XCTAssertEqual(CompletionKindInfo.icon(for: 1), "doc.text", "Kind 1 (Text) should use doc.text")
        XCTAssertEqual(CompletionKindInfo.icon(for: 2), "m.square", "Kind 2 (Method) should use m.square")
        XCTAssertEqual(CompletionKindInfo.icon(for: 3), "f.cursive", "Kind 3 (Function) should use f.cursive")
        XCTAssertEqual(CompletionKindInfo.icon(for: 4), "wrench", "Kind 4 (Constructor) should use wrench")
        XCTAssertEqual(CompletionKindInfo.icon(for: 6), "v.square", "Kind 6 (Variable) should use v.square")
        XCTAssertEqual(CompletionKindInfo.icon(for: 7), "c.square", "Kind 7 (Class) should use c.square")
        XCTAssertEqual(CompletionKindInfo.icon(for: 10), "p.square", "Kind 10 (Property) should use p.square")
        XCTAssertEqual(CompletionKindInfo.icon(for: 13), "e.square", "Kind 13 (Enum) should use e.square")
        XCTAssertEqual(CompletionKindInfo.icon(for: 14), "key", "Kind 14 (Keyword) should use key")
        XCTAssertEqual(CompletionKindInfo.icon(for: 22), "s.square", "Kind 22 (Struct) should use s.square")
    }

    func testIconForUnknownKind() {
        XCTAssertEqual(CompletionKindInfo.icon(for: 0), "circle", "Unknown kind 0 should return circle")
        XCTAssertEqual(CompletionKindInfo.icon(for: 99), "circle", "Unknown kind 99 should return circle")
        XCTAssertEqual(CompletionKindInfo.icon(for: -1), "circle", "Negative kind should return circle")
    }

    func testIconForNil() {
        XCTAssertEqual(CompletionKindInfo.icon(for: nil), "questionmark.circle", "Nil kind should return questionmark.circle")
    }

    // MARK: - Color Tests

    // Callable and value kinds carry no status meaning, so they read two
    // generated theme roles purely to stay apart from each other. Assert the
    // role, not a hue: the hue changes with the selected pack (#5153).
    func testColorForMethodsAndFunctions() {
        XCTAssertEqual(CompletionKindInfo.color(for: 2), BurinColors.accent, "Kind 2 (Method)")
        XCTAssertEqual(CompletionKindInfo.color(for: 3), BurinColors.accent, "Kind 3 (Function)")
        XCTAssertEqual(CompletionKindInfo.color(for: 4), BurinColors.accent, "Kind 4 (Constructor)")
    }

    func testColorForFieldsAndVariables() {
        XCTAssertEqual(CompletionKindInfo.color(for: 5), BurinColors.info, "Kind 5 (Field)")
        XCTAssertEqual(CompletionKindInfo.color(for: 6), BurinColors.info, "Kind 6 (Variable)")
        XCTAssertEqual(CompletionKindInfo.color(for: 10), BurinColors.info, "Kind 10 (Property)")
    }

    func testCallableAndValueKindsStayDistinguishable() {
        XCTAssertNotEqual(
            CompletionKindInfo.color(for: 2),
            CompletionKindInfo.color(for: 6),
            "callable and value kinds must not collapse onto one color"
        )
    }

    func testColorForClassAndStruct() {
        XCTAssertEqual(CompletionKindInfo.color(for: 7), .orange, "Kind 7 (Class) should be orange")
        XCTAssertEqual(CompletionKindInfo.color(for: 22), .orange, "Kind 22 (Struct) should be orange")
    }

    func testColorForEnumAndEnumMember() {
        XCTAssertEqual(CompletionKindInfo.color(for: 13), .green, "Kind 13 (Enum) should be green")
        XCTAssertEqual(CompletionKindInfo.color(for: 20), .green, "Kind 20 (EnumMember) should be green")
    }

    func testColorForSpecialKinds() {
        XCTAssertEqual(CompletionKindInfo.color(for: 8), .cyan, "Kind 8 (Interface) should be cyan")
        XCTAssertEqual(CompletionKindInfo.color(for: 14), .red, "Kind 14 (Keyword) should be red")
        XCTAssertEqual(CompletionKindInfo.color(for: 15), .yellow, "Kind 15 (Snippet) should be yellow")
    }

    func testColorForNilAndUnknown() {
        XCTAssertEqual(CompletionKindInfo.color(for: nil), .gray, "Nil kind should return gray")
        XCTAssertEqual(CompletionKindInfo.color(for: 0), .gray, "Unknown kind 0 should return gray")
        XCTAssertEqual(CompletionKindInfo.color(for: 99), .gray, "Unknown kind 99 should return gray")
    }

    // MARK: - Label Tests

    func testLabelForKnownKinds() {
        XCTAssertEqual(CompletionKindInfo.label(for: 1), "text")
        XCTAssertEqual(CompletionKindInfo.label(for: 2), "method")
        XCTAssertEqual(CompletionKindInfo.label(for: 3), "func")
        XCTAssertEqual(CompletionKindInfo.label(for: 4), "init")
        XCTAssertEqual(CompletionKindInfo.label(for: 5), "field")
        XCTAssertEqual(CompletionKindInfo.label(for: 6), "var")
        XCTAssertEqual(CompletionKindInfo.label(for: 7), "class")
        XCTAssertEqual(CompletionKindInfo.label(for: 8), "interface")
        XCTAssertEqual(CompletionKindInfo.label(for: 9), "module")
        XCTAssertEqual(CompletionKindInfo.label(for: 10), "property")
        XCTAssertEqual(CompletionKindInfo.label(for: 13), "enum")
        XCTAssertEqual(CompletionKindInfo.label(for: 14), "keyword")
        XCTAssertEqual(CompletionKindInfo.label(for: 15), "snippet")
        XCTAssertEqual(CompletionKindInfo.label(for: 20), "case")
        XCTAssertEqual(CompletionKindInfo.label(for: 21), "const")
        XCTAssertEqual(CompletionKindInfo.label(for: 22), "struct")
    }

    func testLabelForNilAndUnknown() {
        XCTAssertEqual(CompletionKindInfo.label(for: nil), "", "Nil kind should return empty string")
        XCTAssertEqual(CompletionKindInfo.label(for: 0), "", "Unknown kind 0 should return empty string")
        XCTAssertEqual(CompletionKindInfo.label(for: 99), "", "Unknown kind 99 should return empty string")
    }

    // MARK: - Exhaustive & Consistency Tests

    func testAllStandardKindsReturnNonDefaultIcon() {
        let defaultIcon = "circle"
        for kind in 1...25 {
            let icon = CompletionKindInfo.icon(for: kind)
            XCTAssertNotEqual(icon, defaultIcon, "LSP kind \(kind) should have a specific icon, not the default")
            XCTAssertNotEqual(icon, "questionmark.circle", "LSP kind \(kind) should not return the nil icon")
        }
    }
}
