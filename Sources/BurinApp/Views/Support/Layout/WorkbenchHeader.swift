import SwiftUI

/// One baseline for each column's primary chrome. Secondary navigation and
/// filters sit below this row instead of changing its height.
enum WorkbenchHeader {
    /// The height of the title bar the headers sit in.
    static let height: CGFloat = if #available(macOS 26, *) { 40 } else { 38 }
}

private struct WorkbenchHeaderModifier: ViewModifier {
    @Environment(\.windowButtonSpace) private var windowButtonSpace

    func body(content: Content) -> some View {
        content
            .padding(.leading, windowButtonSpace)
            .frame(height: WorkbenchHeader.height)
            .background(WindowDragArea())
            .reportsWorkbenchChrome(.paneHeader)
    }
}

/// One piece of window chrome and where it was laid out, in window
/// coordinates, so a layout check can prove none of it sits outside the window.
struct WorkbenchChromeFrame: Equatable {
    enum Role: Equatable {
        case paneHeader
        case statusBar
    }

    let role: Role
    let frame: CGRect
}

struct WorkbenchChromeFramesKey: PreferenceKey {
    static let defaultValue: [WorkbenchChromeFrame] = []

    static func reduce(value: inout [WorkbenchChromeFrame], nextValue: () -> [WorkbenchChromeFrame]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    /// Icon-only chrome controls share the theme's muted color, so no icon
    /// resolves its color from the system appearance.
    func chromeIcon(font iconFont: Font = .burin(BurinFontSize.body), side: CGFloat = 24, tint: Color? = nil) -> some View {
        font(iconFont)
            .foregroundStyle(tint ?? BurinColors.textMuted)
            .frame(minWidth: side, minHeight: side)
            .contentShape(Rectangle())
    }

    /// SwiftUI draws the label: AppKit's borderless pop-up ignores the label's
    /// color and stretches across the row. Use for icon-only menus.
    func chromeIconMenu() -> some View {
        menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
    }

    func workbenchHeader() -> some View {
        modifier(WorkbenchHeaderModifier())
    }

    func reportsWorkbenchChrome(_ role: WorkbenchChromeFrame.Role) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(
                key: WorkbenchChromeFramesKey.self,
                value: [WorkbenchChromeFrame(role: role, frame: proxy.frame(in: .global))]
            )
        })
    }
}
