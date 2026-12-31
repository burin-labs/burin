//
//  SidebarListDetail.swift
//  burin
//

import AppKit
import SwiftUI

/// A list above the item it selects. The sidebar is too narrow for two readable
/// columns side by side, so every list-and-detail page in it stacks.
struct SidebarListDetail<List: View, Detail: View>: View {
    @ViewBuilder let list: () -> List
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        VSplitView {
            list()
                .frame(maxWidth: .infinity, minHeight: 120, idealHeight: 260, maxHeight: .infinity)
            detail()
                .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
        }
    }
}

extension View {
    /// Draws a list row's selection in the theme's colour. The system highlight
    /// ignores the theme and turns the row's text white.
    func sidebarRow(isSelected: Bool) -> some View {
        listRowBackground(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .fill(isSelected ? BurinColors.surfaceSelected : .clear)
                .padding(.horizontal, BurinSpacing.sm)
                .background(SystemRowHighlightOff())
        )
    }
}

/// Sits in a row's background and turns off the highlight of the table around it.
/// Arrow keys and VoiceOver still select rows.
private struct SystemRowHighlightOff: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Marker() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Marker)?.apply() }

    private final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            var ancestor = superview
            while let view = ancestor {
                if let table = view as? NSTableView {
                    if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
                    return
                }
                ancestor = view.superview
            }
        }
    }
}

/// A count small enough for a tab badge. Past 99 it says so instead of stopping there.
func sidebarBadgeText(_ count: Int) -> String {
    count > 99 ? "99+" : "\(count)"
}
