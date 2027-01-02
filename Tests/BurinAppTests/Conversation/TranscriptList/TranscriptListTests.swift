import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// Where the transcript leaves the reader: after a jump, while rows grow, load,
/// go or open, and while the pane changes. A lazy SwiftUI stack failed most of these.
@MainActor
final class TranscriptListTests: XCTestCase {
    private var stalls: MainThreadStalls?

    override func setUp() async throws {
        try await super.setUp()
        AccessibilityProbe.enable(for: self)
        continueAfterFailure = true
    }

    override func tearDown() async throws {
        stalls?.stop()
        ListPane.setZoom(0)
        try await super.tearDown()
    }

    private func assertNoGap(_ pane: ListPane, _ label: String, line: UInt = #line) {
        XCTAssertLessThan(pane.tallestGap(), 40, "\(label): \(pane.state())", line: line)
        XCTAssertLessThan(pane.overlap(), 1, "\(label): \(pane.state())", line: line)
    }

    private func assertHeld(_ before: [String: CGRect], _ pane: ListPane, _ label: String, line: UInt = #line) {
        guard let shift = ListPane.shift(before, pane.shown()) else {
            return XCTFail("\(label): nothing that was read is still shown, \(pane.state())", line: line)
        }
        XCTAssertLessThanOrEqual(abs(shift), 1.5, "\(label): moved by \(shift), \(pane.state())", line: line)
    }

    private func assertJumps(_ pane: ListPane, _ order: [Int], _ label: String) {
        for index in order {
            pane.jump(to: pane.id(index))
            pane.wait()
            XCTAssertNotNil(pane.shown()[pane.id(index)], "\(label), to \(index): \(pane.state())")
            assertNoGap(pane, "\(label), to \(index)")
        }
    }

    func testAFarJumpEndsAtItsMessage() {
        stalls = MainThreadStalls(upTo: 10, seed: 1)
        for setup in ListSetup.all {
            let pane = ListPane(ListChat(count: 300), setup)
            assertJumps(pane, [0, 151, 299, 40], "\(setup)")
            pane.close()
        }
    }

    func testAJumpWhileTheMainQueueIsHeldUp() async {
        var queueRan = false
        DispatchQueue.main.async { queueRan = true }
        for setup in ListSetup.all {
            let pane = ListPane(ListChat(count: 300), setup)
            assertJumps(pane, [40, 299, 151, 0], "\(setup)")
            pane.close()
        }
        XCTAssertFalse(queueRan, "the queue was not held up, so this proves nothing")
    }

    func testTheReaderScrollsAwayFromAJump() {
        stalls = MainThreadStalls(upTo: 10, seed: 3)
        for setup in ListSetup.all {
            for gesture in [true, false] {
                let pane = ListPane(ListChat(count: 300), setup)
                pane.jump(to: pane.id(151))
                if gesture { pane.scroll(by: -2_000) } else { pane.move(by: -2_000) }
                for _ in 0..<100 where pane.shown().isEmpty { pane.step() }
                let reading = pane.shown()
                pane.wait()
                assertHeld(reading, pane, "\(setup), gesture \(gesture)")
                XCTAssertNil(pane.shown()[pane.id(151)])
                assertNoGap(pane, "\(setup)")
                pane.close()
            }
        }
    }

    func testMomentumIsNotPulledBack() {
        stalls = MainThreadStalls(upTo: 10, seed: 7)
        for setup in ListSetup.all {
            let pane = ListPane(ListChat(count: 300), setup)
            pane.scroll(by: -2_000)
            pane.wait()
            var before = pane.shown()
            pane.scroll(by: -2_000, steps: 8) {
                let now = pane.shown()
                let shift = ListPane.shift(before, now, expected: 250)
                XCTAssertEqual(shift ?? .nan, 250, accuracy: 1.5, "\(setup): \(pane.state())")
                before = now
                pane.step()
                self.assertHeld(before, pane, "\(setup), between two steps")
                before = pane.shown()
            }
            let rest = pane.shown()
            pane.wait()
            assertHeld(rest, pane, "\(setup), at rest")
            assertNoGap(pane, "\(setup)")
            pane.close()
        }
    }

    /// An image that comes into view at the top can load during the gesture, and
    /// pushed down what was being read.
    func testAnImageLoadsAboveWhileTheReaderScrollsUp() {
        stalls = MainThreadStalls(upTo: 2, seed: 8)
        defer { LateImage.delay = 0.05 }
        // Rows are made ready before they come into view, so the image needs
        // longer than that to load on screen.
        for (setup, delay) in zip(ListSetup.all, [0.2, 0.4, 0.6]) {
            LateImage.delay = delay
            let pane = ListPane(ListChat(count: 60), setup)
            pane.scroll(by: -300)
            pane.wait()
            var before = pane.shown()
            pane.scroll(by: -3_000, steps: 30) {
                pane.settle(10)
                let now = pane.shown()
                if let lowest = before.filter({ now[$0.key] != nil }).max(by: { $0.value.minY < $1.value.minY }) {
                    XCTAssertEqual((now[lowest.key]?.minY ?? .nan) - lowest.value.minY, 100, accuracy: 1.5, "\(setup), \(delay): \(pane.state())")
                }
                before = now
            }
            let rest = pane.shown()
            pane.wait()
            assertHeld(rest, pane, "\(setup), at rest")
            assertNoGap(pane, "\(setup)")
            pane.close()
        }
    }

    func testTheMessageOfAJumpGoes() {
        stalls = MainThreadStalls(upTo: 10, seed: 4)
        for setup in ListSetup.all {
            let pane = ListPane(ListChat(count: 300), setup)
            let next = pane.id(41)
            pane.jump(to: pane.id(40))
            pane.chat.entries.remove(at: 40)
            pane.wait()
            XCTAssertNotNil(pane.shown()[next], "\(setup), deleted: \(pane.state())")
            assertNoGap(pane, "\(setup), deleted")
            pane.jump(to: pane.id(150))
            pane.chat.show(ListChat(count: 60))
            pane.wait()
            XCTAssertLessThan(abs(pane.distanceFromEnd), 1, "\(setup), another chat: \(pane.state())")
            assertNoGap(pane, "\(setup), another chat")
            pane.close()
        }
    }

    func testAChatOpensAtItsEnd() {
        stalls = MainThreadStalls(upTo: 10, seed: 5)
        for setup in ListSetup.all {
            for count in [0, 4, 30, 60] {
                let pane = ListPane(ListChat(count: count), setup)
                pane.chat.show(ListChat(count: 60))
                for frame in 0..<6 {
                    pane.step()
                    guard pane.shown()[pane.id(59)] != nil || frame > 0 else { continue }
                    XCTAssertLessThan(abs(pane.distanceFromEnd), 1, "\(setup), after \(count), frame \(frame): \(pane.state())")
                    assertNoGap(pane, "\(setup), after \(count), frame \(frame)")
                }
                pane.close()
            }
        }
    }

    func testALongReplyAfterAFewMessagesIsOnScreen() {
        for setup in ListSetup.all {
            let pane = ListPane(ListChat(count: 6), setup)
            pane.wait()
            pane.chat.entries.append(ChatEntry(
                kind: .assistantText, text: AssistantPaneFixture.longReply(), stream: .conversation, timestamp: Date()
            ))
            pane.wait()
            XCTAssertTrue(pane.words().contains(/one ?3|line: 3/), "\(setup): \(pane.state()), words \(pane.words().suffix(300))")
            XCTAssertLessThan(abs(pane.distanceFromEnd), 1, "\(setup): \(pane.state())")
            assertNoGap(pane, "\(setup)")
            pane.close()
        }
    }

    // MARK: What else moves a list

    func testAGrowingReply() {
        for setup in ListSetup.all {
            for isAtEnd in [true, false] {
                let pane = ListPane(ListChat(count: 60), setup)
                let reply = pane.chat.beginReply()
                pane.chat.stream("First words. ", to: reply)
                pane.wait()
                if !isAtEnd {
                    pane.scroll(by: -700)
                    pane.wait()
                }
                let reading = pane.shown()
                let length = pane.scrollView.documentView?.frame.height ?? 0
                for chunk in AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply(), count: 30) {
                    pane.chat.stream(chunk, to: reply)
                    pane.step()
                    if isAtEnd {
                        XCTAssertLessThan(abs(pane.distanceFromEnd), 1, "\(setup): \(pane.state())")
                    } else {
                        assertHeld(reading, pane, "\(setup)")
                    }
                }
                assertNoGap(pane, "\(setup), at the end \(isAtEnd)")
                // Out of view nothing needs a height yet.
                if isAtEnd {
                    XCTAssertGreaterThan(pane.scrollView.documentView?.frame.height ?? 0, length + 1_500, "the reply must have grown")
                }
                pane.close()
            }
        }
    }

    func testAToolRowOpensAndAnImageLoads() {
        for setup in ListSetup.all {
            let pane = ListPane(ListChat(count: 120), setup)
            pane.jump(to: pane.id(64))
            pane.wait()
            let key = ListChat.toolID(65)
            let before = pane.shown()
            let height = before[ListChat.toolID(65)]?.height ?? 0
            pane.chat.expansion.setExpanded(key, true)
            pane.wait()
            let after = pane.shown()
            XCTAssertGreaterThan(after[ListChat.toolID(65)]?.height ?? 0, height, "\(setup): it must open, \(pane.state())")
            XCTAssertEqual(after[pane.id(64)]?.minY ?? .nan, before[pane.id(64)]?.minY ?? 0, accuracy: 1.5, "\(setup)")
            // Away and back: it must still be open.
            pane.jump(to: pane.id(0))
            pane.wait()
            pane.jump(to: pane.id(64))
            pane.wait()
            XCTAssertEqual(pane.shown()[ListChat.toolID(65)]?.height ?? 0, after[ListChat.toolID(65)]?.height ?? -1, accuracy: 1, "\(setup)")

            // Opened with a click while the gesture upward still holds a row below it.
            pane.chat.expansion.setExpanded(key, false)
            pane.wait()
            pane.scroll(by: -20)
            let closed = pane.shown()
            pane.click(key)
            pane.chat.expansion.setExpanded(key, true)
            pane.wait()
            XCTAssertEqual(pane.shown()[key]?.minY ?? .nan, closed[key]?.minY ?? 0, accuracy: 1.5, "\(setup), clicked")

            // The image above the text being read loads 50 ms after it is drawn.
            pane.jump(to: pane.id(89))
            pane.scroll(by: -30)
            let reading = pane.shown()
            XCTAssertNotNil(reading[pane.id(88)], "\(setup): \(pane.state())")
            pane.wait()
            XCTAssertEqual(pane.shown()[pane.id(89)]?.minY ?? .nan, reading[pane.id(89)]?.minY ?? 0, accuracy: 1.5, "\(setup), image")
            pane.close()
        }
    }

    /// In every frame of the animation, not only once it is over.
    func testARowStaysWhereItIsWhileItOpensAndCloses() {
        let pane = ListPane(ListChat(count: 120))
        let key = ListChat.toolID(65)
        pane.jump(to: pane.id(64))
        pane.wait()
        for isOpen in [true, false] {
            let before = pane.shown()
            withAnimation(BurinMotion.standard) { pane.chat.expansion.setExpanded(key, isOpen) }
            let start = Date()
            while -start.timeIntervalSinceNow < BurinMotion.Speed.standard.duration + 0.1 {
                pane.step()
                XCTAssertEqual(pane.shown()[key]?.minY ?? .nan, before[key]?.minY ?? 0, accuracy: 1.5, "open \(isOpen)")
            }
            let height = pane.shown()[key]?.height ?? 0
            XCTAssertEqual(height > before[key]?.height ?? 0, isOpen, "it must have changed: \(height)")
        }
        pane.close()
    }

    func testResizingKeepsThePlace() {
        for setup in ListSetup.all {
            let pane = ListPane(ListChat(count: 120), setup)
            for width in stride(from: CGFloat(300), through: 700, by: 40) {
                pane.resize(to: width)
                XCTAssertLessThan(abs(pane.distanceFromEnd), 1, "\(setup) to \(width): \(pane.state())")
            }
            pane.jump(to: pane.id(63))
            pane.wait()
            let top = pane.shown()[pane.id(63)]?.minY ?? .nan
            for width in Array(stride(from: CGFloat(700), through: 300, by: -40)) + [700, 420, 300] {
                pane.resize(to: width)
                XCTAssertEqual(pane.shown()[pane.id(63)]?.minY ?? .nan, top, accuracy: 1.5, "\(setup) to \(width): \(pane.state())")
                assertNoGap(pane, "\(setup) to \(width)")
            }
            pane.close()
        }
    }

    func testZoomingKeepsThePlace() {
        for setup in [ListSetup(width: 300), ListSetup(width: 700)] {
            let pane = ListPane(ListChat(count: 120), setup)
            pane.jump(to: pane.id(63))
            pane.wait()
            let before = pane.shown()[pane.id(63)] ?? .zero
            for zoom in [6, 0] {
                ListPane.setZoom(zoom)
                pane.wait()
                let after = pane.shown()[pane.id(63)] ?? .zero
                XCTAssertEqual(after.minY, before.minY, accuracy: 1.5, "\(setup), zoom \(zoom): \(pane.state())")
                if zoom == 6 { XCTAssertGreaterThan(after.height, before.height * 1.2, "the text must have grown") }
                assertNoGap(pane, "\(setup), zoom \(zoom)")
            }
            pane.close()
        }
    }

}
