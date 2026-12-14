//
//  NoticeLinkTextTests.swift
//  BurinAppTests
//
//  A system notice may carry a way out (an email draft or a web page). Only
//  those links become clickable; any other scheme stays plain text.
//

import Foundation
import XCTest

@testable import BurinApp

final class NoticeLinkTextTests: XCTestCase {
    private func links(_ text: String) -> [String: String] {
        let attributed = NoticeLinkText.attributed(text)
        var found: [String: String] = [:]
        for run in attributed.runs {
            guard let link = run.link else { continue }
            found[String(attributed[run.range].characters)] = link.absoluteString
        }
        return found
    }

    func testAllowanceNoticeLinksAreClickable() {
        let text = "Your free allowance is used up. [Email us](mailto:billing@example.com) or see https://example.com/pricing."
        XCTAssertEqual(links(text), [
            "Email us": "mailto:billing@example.com",
            "https://example.com/pricing": "https://example.com/pricing"
        ])
        XCTAssertEqual(
            String(NoticeLinkText.attributed(text).characters),
            "Your free allowance is used up. Email us or see https://example.com/pricing."
        )
    }

    /// A gateway's allowance remedy: a bare address that ends a sentence. The
    /// period is the sentence's, not the address's.
    func testGatewayAllowanceRemedyLinksTheBareAddress() {
        let text = "Your gateway allowance is used up. Ask your gateway admin: mailto:billing@example.com. Then retry."
        XCTAssertEqual(links(text), ["mailto:billing@example.com": "mailto:billing@example.com"])
        XCTAssertEqual(String(NoticeLinkText.attributed(text).characters), text)
    }

    /// NEGATIVE CONTROL: a notice is not a place to open arbitrary schemes.
    func testOtherSchemesStayPlainText() {
        let text = "[Run](javascript:alert(1)) [Open](file:///etc/passwd) http://example.com x-burin://open"
        XCTAssertEqual(links(text), [:])
        XCTAssertEqual(String(NoticeLinkText.attributed(text).characters), text)
    }

    func testMarkdownLookalikesInNoticesAreNotRestyled() {
        let text = "Edited my_file_name.py and *notes*.md"
        XCTAssertEqual(String(NoticeLinkText.attributed(text).characters), text)
        XCTAssertEqual(links(text), [:])
    }
}
