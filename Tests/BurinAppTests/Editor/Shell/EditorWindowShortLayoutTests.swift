import AcceptanceSupport
import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import BurinApp

/// Hosts the real first-run editor window offscreen at short sizes. Before,
/// a window shorter than its fixed content centered the column row, so the
/// tab bar and the AI Assistant header slid off the top under the title bar.
/// The status bar shows only when there is something to report.
/// Set `BURIN_LAYOUT_SNAPSHOT_DIR` to keep the PNGs for inspection.
@MainActor
final class EditorWindowShortLayoutTests: XCTestCase {
    func testEveryPaneHeaderStaysInsideShortEmptyWindows() throws {
        try checkShortWindows(statusBars: 0)
    }

    func testOneStatusBarStaysInsideShortWindowsWithAnErrorToReport() throws {
        let manager = NotificationManager.shared
        let before = manager.notifications
        defer { manager.notifications = before }
        manager.addNotification(.error("Could not start"))
        try checkShortWindows(statusBars: 1)
    }

    private func checkShortWindows(statusBars: Int) throws {
        let outputDir = ProcessInfo.processInfo.environment["BURIN_LAYOUT_SNAPSHOT_DIR"]
        for size in [MainWindowFramePolicy.minimumContentSize, CGSize(width: 1000, height: 650)] {
            let chrome = ChromeFrames()
            let hosting = NSHostingView(
                rootView: EditorView(initialProjectPath: nil, launchOptions: FirstRunLaunchOptions(arguments: []))
                    .onPreferenceChange(WorkbenchChromeFramesKey.self) { frames in
                        MainActor.assumeIsolated { chrome.frames = frames }
                    }
            )
            hosting.frame = CGRect(origin: .zero, size: size)
            // The tab bar and the AI Assistant panel header, at least.
            TestWait.until("two pane headers at \(size)", lastSeen: "\(chrome.frames)") {
                hosting.layoutSubtreeIfNeeded()
                return chrome.frames.filter { $0.role == .paneHeader }.count >= 2
            }
            TestWait.steady("the headers and bars at \(size)", turns: 30) {
                hosting.layoutSubtreeIfNeeded()
                return chrome.frames
            }
            XCTAssertEqual(chrome.frames.filter { $0.role == .statusBar }.count, statusBars, "status bars at \(size)")
            for item in chrome.frames {
                XCTAssertGreaterThan(item.frame.height, 0, "\(item.role) collapsed at \(size)")
                XCTAssertGreaterThanOrEqual(item.frame.minY, 0, "\(item.role) \(item.frame) leaves the top of \(size)")
                XCTAssertLessThanOrEqual(
                    item.frame.maxY, size.height, "\(item.role) \(item.frame) leaves the bottom of \(size)"
                )
            }

            if let outputDir {
                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: outputDir)
                    .appendingPathComponent("editor-\(Int(size.width))x\(Int(size.height))-status\(statusBars).png"))
            }
        }
    }
}

@MainActor
private final class ChromeFrames {
    var frames: [WorkbenchChromeFrame] = []
}
