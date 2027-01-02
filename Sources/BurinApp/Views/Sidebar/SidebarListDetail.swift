//
//  SidebarListDetail.swift
//  burin
//

import AppKit
import SwiftUI

/// A list above the item it selects. The sidebar is too narrow for two readable
/// columns side by side, so every list-and-detail page in it stacks.
///
/// The list is as tall as its rows, up to half the page, until the person drags
/// the divider. Then it keeps their height, and a double-click fits it again.
struct SidebarListDetail<List: View, Detail: View>: View {
    private let list: List
    private let detail: Detail
    /// Zero until the person drags the divider.
    @AppStorage private var chosenHeight: Double
    @State private var rowsHeight: CGFloat?

    init(page: String, @ViewBuilder list: () -> List, @ViewBuilder detail: () -> Detail) {
        self.list = list()
        self.detail = detail()
        _chosenHeight = AppStorage(wrappedValue: 0, Self.heightKey(page))
    }

    static func heightKey(_ page: String) -> String { "burin.sidebar.listHeight.\(page)" }

    var body: some View {
        GeometryReader { geometry in
            let most = max(80, geometry.size.height - 160)
            let fitted = min(rowsHeight ?? 260, geometry.size.height / 2)
            let height: CGFloat = min(max(chosenHeight > 0 ? CGFloat(chosenHeight) : fitted, 48), most)
            VStack(spacing: 0) {
                list
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RowsHeightReader { rowsHeight = $0 })
                    .frame(height: height)
                DraggableDivider(
                    size: Binding(get: { height }, set: { chosenHeight = Double($0) }),
                    direction: .horizontal, minSize: 80, maxSize: most,
                    onDoubleClick: { chosenHeight = 0 }
                )
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// Reports how tall the list in front of it would be with every row in view,
/// or nil when there is no list, as on an empty page. macOS 14 has no SwiftUI
/// way to ask a `List` this.
private struct RowsHeightReader: NSViewRepresentable {
    let onChange: (CGFloat?) -> Void

    func makeNSView(context: Context) -> Reader { Reader() }

    func updateNSView(_ view: Reader, context: Context) {
        view.onChange = onChange
        view.scheduleMeasure()
    }

    final class Reader: NSView {
        var onChange: ((CGFloat?) -> Void)?
        private var reported: CGFloat?
        private var isScheduled = false
        private weak var document: NSView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleMeasure()
        }

        override func layout() {
            super.layout()
            scheduleMeasure()
        }

        @objc func scheduleMeasure() {
            guard !isScheduled else { return }
            isScheduled = true
            // The list's own rows are laid out after this view is.
            DispatchQueue.main.async { [weak self] in
                self?.isScheduled = false
                self?.measure()
            }
        }

        private func measure() {
            guard window != nil else { return }
            let scroll = listScrollView()
            if document !== scroll?.documentView { observe(scroll?.documentView) }
            let height = scroll.flatMap { scroll in
                scroll.documentView.map { bounds.height - scroll.frame.height + rowsHeight(in: $0, of: scroll) }
            }
            guard height.map({ $0.rounded(.up) }) != reported else { return }
            reported = height?.rounded(.up)
            onChange?(reported)
        }

        /// A table is never shorter than the space it is shown in, so its rows are asked instead.
        private func rowsHeight(in document: NSView, of scroll: NSScrollView) -> CGFloat {
            let insets = scroll.contentInsets.top + scroll.contentInsets.bottom
            guard let table = document as? NSTableView else { return document.frame.height + insets }
            guard table.numberOfRows > 0 else { return insets }
            return table.rect(ofRow: table.numberOfRows - 1).maxY + table.rect(ofRow: 0).minY + insets
        }

        private func observe(_ view: NSView?) {
            NotificationCenter.default.removeObserver(
                self, name: NSView.frameDidChangeNotification, object: document)
            document = view
            guard let view else { return }
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(scheduleMeasure), name: NSView.frameDidChangeNotification, object: view)
        }

        /// The largest scroll view that lies within this view's own area.
        private func listScrollView() -> NSScrollView? {
            let area = convert(bounds, to: nil).insetBy(dx: -1, dy: -1)
            var ancestor = superview
            while let view = ancestor {
                let found = scrollViews(in: view).filter { area.contains($0.convert($0.bounds, to: nil)) }
                if let largest = found.max(by: { $0.frame.height < $1.frame.height }) { return largest }
                ancestor = view.superview
            }
            return nil
        }

        private func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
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
