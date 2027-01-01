import SwiftUI
import XCTest
@testable import BurinApp

/// Tabs, chat tabs and sidebar rows all take their presses this way.
@MainActor
final class PressGestureTests: XCTestCase {
    private final class Presses { var count = 0 }
    private let presses = Presses()
    private var window: FrontWindow!

    private struct Row: View {
        let presses: Presses
        let isDraggable: Bool

        var body: some View {
            let row = Color.blue.frame(width: 200, height: 40).onPress { presses.count += 1 }
            if isDraggable { row.onDrag { NSItemProvider(object: "row" as NSString) } } else { row }
        }
    }

    private func show(isDraggable: Bool) {
        window = FrontWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 40), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Row(presses: presses, isDraggable: isDraggable))
        window.takePresses()
    }

    override func tearDown() async throws {
        window?.orderOut(nil)
        window?.contentView = nil
    }

    func testAPressCountsOnceAndBeforeItIsLetGo() throws {
        show(isDraggable: false)
        for expected in 1...3 {
            try send(.leftMouseDown)
            XCTAssertEqual(presses.count, expected)
            try send(.leftMouseDragged, movedBy: 2)
            try send(.leftMouseUp, movedBy: 2)
            XCTAssertEqual(presses.count, expected)
        }
    }

    /// The system's drag takes the press over, and its end never reaches the row.
    func testAPressCountsAfterOneThatADragTookOver() throws {
        show(isDraggable: true)
        try send(.leftMouseDown)
        XCTAssertEqual(presses.count, 1)
        for distance in [5, 10, 15] { try send(.leftMouseDragged, movedBy: CGFloat(distance)) }
        settle()

        try send(.leftMouseDown)
        XCTAssertEqual(presses.count, 2, "the press was ignored")
        try send(.leftMouseUp)
    }

    private func send(_ type: NSEvent.EventType, movedBy distance: CGFloat = 0) throws {
        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: CGPoint(x: 100 + distance, y: 20), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        )))
        settle()
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
}
