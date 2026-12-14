import Foundation
import AppKit
import XCTest
@testable import BurinApp

@MainActor
final class SecretClipboardReceiptTests: XCTestCase {
    private func withClipboard(_ check: (NSPasteboard) throws -> Void) rethrows {
        // AppKit's generated names can collide across parallel test processes.
        let board = NSPasteboard(name: .init("burin-code-tests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        try check(board)
    }

    private func writeCanary(to board: NSPasteboard) throws {
        board.clearContents()
        let written = board.writeObjects(["private-clipboard-canary" as NSString])
        let readable = board.string(forType: .string) == "private-clipboard-canary"
        _ = try XCTUnwrap(
            written && readable ? board : nil,
            "Private clipboard setup failed: write=\(written), readback=\(readable), types=\(board.types ?? []), changeCount=\(board.changeCount)"
        )
    }

    func testSuccessfulPasteCanClearOnlyTheUnchangedClipboard() throws {
        try withClipboard { board in
            try writeCanary(to: board)
            let receipt = SecretClipboardReceipt(changeCount: board.changeCount, pastedValue: "private-clipboard-canary")
            XCTAssertTrue(receipt.eraseIfUnchanged(addedValue: "private-clipboard-canary", pasteboard: board))
            XCTAssertNil(board.string(forType: .string))
        }
    }

    func testCopyingAgainPreservesTheClipboardEvenWhenTheValueIsIdentical() throws {
        try withClipboard { board in
            try writeCanary(to: board)
            let receipt = SecretClipboardReceipt(changeCount: board.changeCount, pastedValue: "private-clipboard-canary")
            try writeCanary(to: board)
            XCTAssertNotEqual(receipt.changeCount, board.changeCount)
            XCTAssertFalse(receipt.eraseIfUnchanged(addedValue: "private-clipboard-canary", pasteboard: board))
            XCTAssertEqual(board.string(forType: .string), "private-clipboard-canary")
        }
    }

    func testEditingThePastedValuePreservesTheClipboard() throws {
        try withClipboard { board in
            try writeCanary(to: board)
            let receipt = SecretClipboardReceipt(changeCount: board.changeCount, pastedValue: "private-clipboard-canary")
            XCTAssertFalse(receipt.eraseIfUnchanged(addedValue: "edited-canary", pasteboard: board))
            XCTAssertEqual(board.string(forType: .string), "private-clipboard-canary")
        }
    }
}
