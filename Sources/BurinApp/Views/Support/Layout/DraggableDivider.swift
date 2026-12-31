//
//  DraggableDivider.swift
//  burin
//
//  A reusable draggable divider for resizing adjacent panes.
//

import SwiftUI
import AppKit

/// A major, non-resizable seam between adjacent product regions.
///
/// Every workbench seam, resizable or not, draws this one 1pt boundary
/// color. The system separator is overlaid rather than layered under it, so
/// the two colors never stack into a darker bar.
struct PanelBoundaryDivider: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        // A color fills a safe area it touches, which here is the title bar:
        // the line under the tabs would cover them.
        Divider().overlay(
            BurinColors.boundary(.panel, increasedContrast: contrast == .increased),
            ignoresSafeAreaEdges: []
        )
    }
}

struct DraggableDivider: View {
    /// The size (width or height) of the pane being resized.
    @Binding var size: CGFloat

    /// Whether this divider splits panes left-right or top-bottom.
    let direction: Direction

    /// Minimum allowed size for the bound pane.
    let minSize: CGFloat

    /// Maximum allowed size for the bound pane.
    let maxSize: CGFloat

    /// Set to true when the pane grows in the opposite direction of the drag
    /// (e.g. the pane is on the trailing side of the divider).
    let inverted: Bool

    /// Called when the user double-clicks to collapse/restore the pane.
    var onDoubleClick: (() -> Void)?

    @State private var isHovering = false
    @State private var dragStartSize: CGFloat?
    @Environment(\.colorSchemeContrast) private var contrast

    /// Hit area width/height. It overhangs the neighboring panes instead of
    /// taking layout space, so the seam is one line rather than a gutter of
    /// window background.
    private static let hitArea: CGFloat = 13

    enum Direction {
        case vertical   // left | right  (divider is a vertical line)
        case horizontal // top / bottom  (divider is a horizontal line)
    }

    // MARK: - Initializer

    init(
        size: Binding<CGFloat>,
        direction: Direction,
        minSize: CGFloat = 100,
        maxSize: CGFloat = 600,
        inverted: Bool = false,
        onDoubleClick: (() -> Void)? = nil
    ) {
        self._size = size
        self.direction = direction
        self.minSize = minSize
        self.maxSize = maxSize
        self.inverted = inverted
        self.onDoubleClick = onDoubleClick
    }

    // MARK: - Body

    var body: some View {
        // Visible divider line (1pt default, 3pt on hover)
        dividerLine
            .frame(
                width: direction == .vertical ? WorkbenchColumnLayout.dividerWidth : nil,
                height: direction == .horizontal ? WorkbenchColumnLayout.dividerWidth : nil
            )
            .overlay(hitTarget)
            .zIndex(1)
    }

    /// Invisible wider hit area for comfortable grabbing.
    private var hitTarget: some View {
        Color.clear
            .frame(
                width: direction == .vertical ? Self.hitArea : nil,
                height: direction == .horizontal ? Self.hitArea : nil
            )
            .contentShape(Rectangle())
            // The top of a vertical divider is in the title bar.
            .background { if direction == .vertical { WindowDragArea() } }
            .onHover { hovering in
                isHovering = hovering
                updateCursor(hovering: hovering)
            }
            .onTapGesture(count: 2) {
                onDoubleClick?()
            }
            .gesture(dragGesture)
            .accessibilityLabel(direction == .vertical ? L10n.Accessibility.verticalResize : L10n.Accessibility.horizontalResize)
            .accessibilityHint(L10n.Tooltip.resizeHandle)
            .accessibilityAddTraits(.allowsDirectInteraction)
    }

    // MARK: - Subviews

    private var dividerLine: some View {
        let lineThickness: CGFloat = isHovering ? 3 : 1
        return Rectangle()
            .fill(
                isHovering ? BurinColors.accent.opacity(0.6) :
                    BurinColors.boundary(.panel, increasedContrast: contrast == .increased)
            )
            .frame(
                width: direction == .vertical ? lineThickness : nil,
                height: direction == .horizontal ? lineThickness : nil
            )
            .shadow(color: isHovering ? BurinColors.accent.opacity(0.3) : .clear, radius: 4)
            .animation(BurinMotion.quick, value: isHovering)
    }

    // MARK: - Gesture

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if dragStartSize == nil {
                    dragStartSize = size
                }
                guard let startSize = dragStartSize else { return }

                let delta: CGFloat
                switch direction {
                case .vertical:
                    delta = value.translation.width
                case .horizontal:
                    delta = value.translation.height
                }

                let newSize = inverted ? startSize - delta : startSize + delta
                size = min(max(newSize, minSize), maxSize)
            }
            .onEnded { _ in
                dragStartSize = nil
            }
    }

    // MARK: - Cursor

    private func updateCursor(hovering: Bool) {
        DispatchQueue.main.async {
            if hovering {
                switch direction {
                case .vertical:
                    NSCursor.resizeLeftRight.set()
                case .horizontal:
                    NSCursor.resizeUpDown.set()
                }
            } else {
                NSCursor.arrow.set()
            }
        }
    }
}
