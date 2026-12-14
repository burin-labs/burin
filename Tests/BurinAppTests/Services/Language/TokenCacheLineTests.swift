import XCTest
@testable import BurinApp

final class TokenCacheLineTests: XCTestCase {
    let highlighter = MultiLanguageHighlighter()

    func testTokensPreserveAllContent() {
        // Verify tokenizer output covers every character (no gaps)
        let code = "const x = 42;\nlet y = \"hello\";\n// comment"
        let tokens = highlighter.highlightCode(code, language: "ts")
        let reconstructed = tokens.map(\.0).joined()
        XCTAssertEqual(reconstructed, code, "Token strings must reconstruct the original code")
    }

    func testTokensCoverMultilineContent() {
        let code = "func a() {\n    return 1\n}\n"
        let tokens = highlighter.highlightCode(code, language: "swift")
        let reconstructed = tokens.map(\.0).joined()
        XCTAssertEqual(reconstructed, code)
    }

    func testTokenUTF16LengthMatchesNSString() {
        // Verify that using NSString.length for token offsets is correct
        let code = "let emoji = \"🎉\"\nlet next = 1"
        let tokens = highlighter.highlightCode(code, language: "ts")

        // Reconstruct and verify total UTF-16 length matches
        let reconstructed = tokens.map(\.0).joined()
        let expectedLength = (code as NSString).length
        let actualLength = (reconstructed as NSString).length
        XCTAssertEqual(actualLength, expectedLength,
            "Reconstructed tokens UTF-16 length must match original")
    }

    func testColorForTokenTypeConsistency() {
        // Verify the public colorForTokenType matches getAttributedString output
        let colors = ThemeColors.builtIn(pack: .cornflowerGarden, scheme: .dark)
        let code = "const x = 42"
        let tokens = highlighter.highlightCode(code, language: "ts")
        let attributed = highlighter.getAttributedString(
            for: code, language: "ts", colors: colors, fontSize: 13
        )

        // Check that the color from colorForTokenType matches what getAttributedString produces
        var offset = 0
        for (tokenString, tokenType) in tokens {
            let expectedColor = highlighter.colorForTokenType(tokenType, colors: colors)
            let len = (tokenString as NSString).length
            if len > 0 && offset < attributed.length {
                let attrColor = attributed.attribute(
                    .foregroundColor, at: offset, effectiveRange: nil
                ) as? NSColor
                XCTAssertEqual(
                    attrColor, expectedColor,
                    "Color mismatch for token '\(tokenString)' of type \(tokenType)"
                )
            }
            offset += len
        }
    }
}
