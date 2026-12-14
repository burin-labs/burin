import Foundation
import AppKit

/// Keeps persisted main-window geometry inside the screen area that is usable
/// after accounting for the menu bar and Dock.
enum MainWindowFramePolicy {
    private static let autosaveName = "BurinMainWindow"

    /// The smallest editor window whose chrome still fits: the center column
    /// and agent panel side by side, with the other panes collapsed. A larger
    /// minimum than the window can get (a small display, a clamped restore)
    /// overflows the content and clips the pane headers under the title bar.
    static let minimumContentSize = CGSize(width: 860, height: 560)

    static func clampedFrame(_ frame: CGRect, to visibleFrame: CGRect) -> CGRect {
        let width = min(frame.width, visibleFrame.width)
        let height = min(frame.height, visibleFrame.height)

        let minimumX = visibleFrame.minX
        let maximumX = visibleFrame.maxX - width
        let minimumY = visibleFrame.minY
        let maximumY = visibleFrame.maxY - height

        return CGRect(
            x: min(max(frame.minX, minimumX), maximumX),
            y: min(max(frame.minY, minimumY), maximumY),
            width: width,
            height: height
        )
    }

    @MainActor
    @discardableResult
    static func restoreAndClamp(
        _ window: NSWindow,
        userDefaults: UserDefaults = .standard
    ) -> CGRect? {
        let hasAutosavedFrame = userDefaults.string(
            forKey: "NSWindow Frame \(autosaveName)"
        ) != nil
        window.setFrameAutosaveName(autosaveName)
        guard let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else {
            return nil
        }
        return apply(
            to: window,
            hasAutosavedFrame: hasAutosavedFrame,
            visibleFrame: visibleFrame
        )
    }

    @MainActor
    @discardableResult
    static func apply(
        to window: NSWindow,
        hasAutosavedFrame: Bool,
        visibleFrame: CGRect
    ) -> CGRect {
        let targetFrame = hasAutosavedFrame
            ? clampedFrame(window.frame, to: visibleFrame)
            : visibleFrame
        if targetFrame != window.frame {
            window.setFrame(targetFrame, display: true)
        }
        return targetFrame
    }
}
