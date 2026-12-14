import XCTest
@testable import BurinCore

final class CommandKeyTests: XCTestCase {

    func testParseSimpleKey() {
        let key = CommandKey.parse("f12")
        XCTAssertEqual(key?.modifiers, [])
        XCTAssertEqual(key?.key, "f12")
    }

    func testParseCmdShift() {
        let key = CommandKey.parse("cmd+shift+f")
        XCTAssertEqual(key?.modifiers, [.cmd, .shift])
        XCTAssertEqual(key?.key, "f")
    }

    func testParseCtrlAlt() {
        let key = CommandKey.parse("ctrl+alt+up")
        XCTAssertEqual(key?.modifiers, [.ctrl, .alt])
        XCTAssertEqual(key?.key, "up")
    }

    func testMetaAndCmdAreAliases() {
        XCTAssertEqual(CommandKey.parse("meta+p"), CommandKey.parse("cmd+p"))
        XCTAssertEqual(CommandKey.parse("super+p"), CommandKey.parse("cmd+p"))
        XCTAssertEqual(CommandKey.parse("win+p"), CommandKey.parse("cmd+p"))
    }

    func testOptionAndAltAreAliases() {
        XCTAssertEqual(CommandKey.parse("option+up"), CommandKey.parse("alt+up"))
        XCTAssertEqual(CommandKey.parse("opt+up"), CommandKey.parse("alt+up"))
    }

    func testCaseInsensitiveTokens() {
        XCTAssertEqual(CommandKey.parse("CTRL+Shift+F"), CommandKey.parse("ctrl+shift+f"))
    }

    func testRejectsEmpty() {
        XCTAssertNil(CommandKey.parse(""))
        XCTAssertNil(CommandKey.parse("   "))
    }

    func testRejectsUnknownModifier() {
        XCTAssertNil(CommandKey.parse("hyper+p"))
    }

    func testRejectsMalformedKeystrokesAndSequences() {
        for input in ["cmd++s", "+s", "cmd+", "cmd", "ctrl", "f25", "ctrl+k ctrl+c", "unknown", "ctrl+\n"] {
            XCTAssertNil(CommandKey.parse(input), input)
        }
        XCTAssertEqual(CommandKey.parse("cmd+plus"), CommandKey(modifiers: [.cmd], key: "+"))
        XCTAssertEqual(CommandKey.parse("cmd+return"), CommandKey(modifiers: [.cmd], key: "return"))
        XCTAssertEqual(CommandKey.parse("space"), CommandKey(key: " "))
    }

    func testConstructionAndDecodingEnforceTheSameKeystroke() throws {
        XCTAssertNil(CommandKey(key: "ctrl+k ctrl+c"))
        let valid = Data(#"{"modifiers":["cmd"],"key":"RETURN"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(CommandKey.self, from: valid), CommandKey.parse("cmd+enter"))
        let invalid = Data(#"{"modifiers":[],"key":"unknown"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(CommandKey.self, from: invalid))
    }

    func testFormattedCanonicalOrder() {
        let key = CommandKey(modifiers: [.cmd, .ctrl, .shift, .alt], key: "f")
        XCTAssertEqual(key?.formatted(), "ctrl+shift+alt+cmd+f")
    }

    func testNormalizedKeys() {
        XCTAssertEqual(CommandKey.parse("return")?.key, "enter")
        XCTAssertEqual(CommandKey.parse("esc")?.key, "escape")
        XCTAssertEqual(CommandKey.parse("del")?.key, "delete")
        XCTAssertEqual(CommandKey.parse("pgup")?.key, "pageup")
    }

    func testRoundTrip() {
        let inputs = ["cmd+p", "shift+cmd+f", "ctrl+k", "f12", "alt+up", "ctrl+shift+alt+cmd+a"]
        for raw in inputs {
            guard let parsed = CommandKey.parse(raw) else {
                XCTFail("Expected \(raw) to parse")
                continue
            }
            let formatted = parsed.formatted()
            let reparsed = CommandKey.parse(formatted)
            XCTAssertEqual(parsed, reparsed)
        }
    }
}
