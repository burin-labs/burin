import AcceptanceSupport
import AppKit
import XCTest
@testable import BurinApp

@MainActor
final class TranscriptScrollFollowerTests: XCTestCase {
    /// SwiftUI guesses the height of rows it has not drawn, so the document can
    /// go on below every row. The end of a chat is its newest row all the same.
    func testTheEndIsTheNewestRowAndAJumpHoldsUntilTheReaderMoves() {
        final class Document: NSView { override var isFlipped: Bool { true } }
        let document = Document(frame: CGRect(x: 0, y: 0, width: 300, height: 5_000))
        let list = NSScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        list.documentView = document
        let window = NSWindow(contentRect: list.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        defer { window.close() }
        let follower = TranscriptScrollFollower()
        defer { follower.detach() }
        /// What was queued before this has run when it returns.
        func finishTurn() {
            var isOver = false
            DispatchQueue.main.async { isOver = true }
            TestWait.until("the turn to end", limit: 10) { isOver }
        }
        func setHeight(_ height: CGFloat) {
            document.setFrameSize(NSSize(width: 300, height: height))
            finishTurn()
        }

        let row = NSView(frame: CGRect(x: 0, y: 3_900, width: 300, height: 100))
        document.addSubview(row)
        follower.newestRow = row
        follower.attach(to: list)
        XCTAssertEqual(list.contentView.bounds.maxY, 4_000, "opened at the newest row")
        setHeight(4_100)
        XCTAssertEqual(list.contentView.bounds.maxY, 4_000, "a smaller wrong guess")
        setHeight(4_000)
        XCTAssertEqual(list.contentView.bounds.maxY, 4_000, "the right height")

        list.contentView.scroll(to: NSPoint(x: 0, y: 1_000))
        XCTAssertFalse(follower.isFollowing)
        setHeight(5_000)
        XCTAssertEqual(list.contentView.bounds.minY, 1_000, "somebody is reading further up")

        var jumps = 0
        follower.hold { jumps += 1 }
        XCTAssertEqual(jumps, 1)
        list.setFrameSize(NSSize(width: 300, height: 355))
        XCTAssertEqual(jumps, 2, "a bar appeared, and the message of the jump must not move away")
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list)
        list.contentView.scroll(to: NSPoint(x: 0, y: 900))
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: list)
        list.setFrameSize(NSSize(width: 300, height: 400))
        XCTAssertEqual(jumps, 2, "the reader has moved on")
        XCTAssertEqual(list.contentView.bounds.minY, 900)

        follower.follow()
        XCTAssertEqual(list.contentView.bounds.maxY, 4_000, "jump to latest")
    }
}
