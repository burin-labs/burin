import AppKit
import BurinCore
import SwiftUI
import XCTest
@testable import BurinApp

/// Hosts the real editor window offscreen and changes the theme while it is
/// open. Every bar must change together. Before, some bars read the saved
/// preference and others the theme manager, so one window could show both a
/// light and a dark theme.
@MainActor
final class EditorWindowThemeTests: XCTestCase {
    private var savedScheme = BurinColorScheme.defaultScheme
    private var savedTheme: String?
    private var savedNotifications: [AppNotification] = []

    override func setUp() async throws {
        savedScheme = ThemeManager.shared.colorScheme
        savedTheme = ThemeManager.shared.selectedExtensionThemeId
        savedNotifications = NotificationManager.shared.notifications
        ThemeManager.shared.selectExtensionTheme(nil)
        // The status bar shows only when there is something to report.
        NotificationManager.shared.addNotification(.error("Could not start"))
    }

    override func tearDown() async throws {
        NSApplication.shared.appearance = nil
        NotificationManager.shared.notifications = savedNotifications
        ThemeManager.shared.selectExtensionTheme(savedTheme)
        ThemeManager.shared.colorScheme = savedScheme
    }

    func testEveryBarFollowsTheAppearanceSettingAndTheSystem() throws {
        setSystem(dark: true)
        ThemeManager.shared.colorScheme = .light
        let window = ThemedWindow()
        try window.check(dark: false, "opened light on a dark system")
        for round in 1...2 {
            ThemeManager.shared.colorScheme = .dark
            try window.check(dark: true, "dark, round \(round)")
            ThemeManager.shared.colorScheme = .light
            try window.check(dark: false, "light, round \(round)")
            setSystem(dark: true)
            ThemeManager.shared.colorScheme = .system
            try window.check(dark: true, "System on a dark system, round \(round)")
            setSystem(dark: false)
            try window.check(dark: false, "the system turned light, round \(round)")
        }
    }

    func testEveryBarFollowsADarkCustomThemeInLightMode() throws {
        setSystem(dark: false)
        ThemeManager.shared.colorScheme = .light
        let window = ThemedWindow()
        ThemeManager.shared.selectExtensionTheme("github-dark")
        try window.check(dark: true, "GitHub Dark in light mode")
        ThemeManager.shared.selectExtensionTheme(nil)
        try window.check(dark: false, "the custom theme turned off")
    }

    private func setSystem(dark: Bool) {
        NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }
}

/// An editor window that is never shown.
@MainActor
private final class ThemedWindow {
    private var bars: [WorkbenchChromeFrame] = []
    private let window: NSWindow
    private var hosting: NSView { window.contentView! }

    init() {
        let frame = CGRect(x: -9000, y: -9000, width: 1000, height: 650)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: EditorView(initialProjectPath: nil, launchOptions: FirstRunLaunchOptions(arguments: []))
                .onPreferenceChange(WorkbenchChromeFramesKey.self) { frames in
                    MainActor.assumeIsolated { self.bars = frames }
                }
        )
        settle()
    }

    func check(dark: Bool, _ step: String, file: StaticString = #filePath, line: UInt = #line) throws {
        settle()
        XCTAssertTrue(bars.contains { $0.role == .statusBar }, "no status bar", file: file, line: line)
        XCTAssertTrue(bars.contains { $0.role == .paneHeader }, "no pane header", file: file, line: line)
        let image = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        for bar in bars {
            let brightness = medianBrightness(of: bar.frame, in: image)
            XCTAssertEqual(
                brightness < 0.5, dark, "\(step): \(bar.role) has brightness \(brightness)", file: file, line: line
            )
        }
        XCTAssertEqual(
            window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua, dark,
            "\(step): window appearance", file: file, line: line
        )
    }

    /// The bar's own fill: text and icons cover less than half of it.
    private func medianBrightness(of frame: CGRect, in image: NSBitmapImageRep) -> CGFloat {
        let scale = CGFloat(image.pixelsWide) / hosting.bounds.width
        let samples = stride(from: frame.minX + 4, to: frame.maxX - 4, by: 5).compactMap { x in
            image.colorAt(x: Int(x * scale), y: Int((frame.minY + 4) * scale))?.usingColorSpace(.sRGB)?.brightnessComponent
        }.sorted()
        return samples.isEmpty ? .nan : samples[samples.count / 2]
    }

    private func settle() {
        let end = Date().addingTimeInterval(1)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.layoutSubtreeIfNeeded()
        }
    }
}
