import Foundation
import AppKit
import XCTest
@testable import BurinApp

@MainActor
final class MainWindowFramePolicyTests: XCTestCase {
    func testValidSavedFrameIsPreservedExactly() {
        let visibleFrame = CGRect(x: 0, y: 40, width: 1_440, height: 860)
        let savedFrame = CGRect(x: 120, y: 100, width: 1_100, height: 700)

        XCTAssertEqual(
            MainWindowFramePolicy.clampedFrame(savedFrame, to: visibleFrame),
            savedFrame
        )
    }

    func testDisplayRemovalRepositionsFormerSecondaryDisplayFrame() {
        let visibleFrame = CGRect(x: 0, y: 25, width: 1_280, height: 755)
        let savedFrame = CGRect(x: 1_728, y: 100, width: 1_200, height: 800)

        XCTAssertEqual(
            MainWindowFramePolicy.clampedFrame(savedFrame, to: visibleFrame),
            CGRect(x: 80, y: 25, width: 1_200, height: 755)
        )
    }

    func testResolutionOrScalingChangeShrinksOnlyOversizedDimensions() {
        let visibleFrame = CGRect(x: 0, y: 40, width: 1_280, height: 720)
        let savedFrame = CGRect(x: 40, y: 80, width: 1_440, height: 680)

        XCTAssertEqual(
            MainWindowFramePolicy.clampedFrame(savedFrame, to: visibleFrame),
            CGRect(x: 0, y: 80, width: 1_280, height: 680)
        )
    }

    func testDockOrMenuBarChangeMovesAndShrinksOnlyInvalidEdges() {
        let visibleFrame = CGRect(x: 80, y: 24, width: 1_200, height: 776)
        let savedFrame = CGRect(x: 0, y: 0, width: 1_280, height: 800)

        XCTAssertEqual(
            MainWindowFramePolicy.clampedFrame(savedFrame, to: visibleFrame),
            visibleFrame
        )
    }

    func testCompactDisplayKeepsBottomTerminalPromptAndResizeHandleReachable() {
        let visibleFrame = CGRect(x: 0, y: 24, width: 1_280, height: 756)
        let savedFrame = CGRect(x: -120, y: -180, width: 1_440, height: 900)
        let terminalHeight = LayoutPreference.defaultLayout.terminalHeight

        let restoredFrame = MainWindowFramePolicy.clampedFrame(savedFrame, to: visibleFrame)
        let terminalPrompt = CGPoint(x: restoredFrame.midX, y: restoredFrame.minY + 24)
        let resizeHandle = CGPoint(x: restoredFrame.midX, y: restoredFrame.minY + terminalHeight)

        XCTAssertTrue(visibleFrame.contains(terminalPrompt))
        XCTAssertTrue(visibleFrame.contains(resizeHandle))
        XCTAssertEqual(terminalHeight, 180, "Window recovery must not reset the persisted panel layout")
        XCTAssertTrue(
            visibleFrame.contains(restoredFrame),
            "The complete window content, including its bottom terminal and resize edge, must remain visible"
        )
    }

    func testRestoredWindowAppliesClampThroughAppKitLaunchSeam() {
        let visibleFrame = CGRect(x: 0, y: 24, width: 1_280, height: 756)
        let savedFrame = CGRect(x: 1_600, y: -120, width: 1_440, height: 900)
        let window = NSWindow(
            contentRect: savedFrame,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.setFrame(savedFrame, display: false)

        let appliedFrame = MainWindowFramePolicy.apply(
            to: window,
            hasAutosavedFrame: true,
            visibleFrame: visibleFrame
        )

        XCTAssertEqual(appliedFrame, visibleFrame)
        XCTAssertEqual(window.frame, visibleFrame)
        XCTAssertTrue(visibleFrame.contains(window.frame))
    }
}
