//
//  WorkbenchColumnLayout.swift
//  burin
//
//  Owns how the workbench's side panes share the window width with the
//  editor and terminal column.
//

import CoreGraphics

/// Resolves the workbench's columns for one container width.
///
/// The editor and terminal column never drops below `centerMinimumWidth`.
/// When the open side panes don't fit beside it, they give way in
/// `Pane` order: each shrinks to its own minimum first, lowest priority
/// first, and only then does the lowest-priority pane collapse. The pane a
/// person last asked for gives way after all the others. The
/// resolved columns plus their dividers always sum to the container width,
/// so no pane is laid out past the window's edge.
struct WorkbenchColumnLayout: Equatable {
    /// Side panes, declared from the first to give way to the last.
    enum Pane: Int, CaseIterable, Comparable {
        case sessions
        case debugSidebar
        case fileTree
        case agent

        static func < (lhs: Pane, rhs: Pane) -> Bool { lhs.rawValue < rhs.rawValue }

        var minimumWidth: CGFloat {
            switch self {
            case .sessions: return 280
            case .debugSidebar: return 220
            case .fileTree: return 160
            case .agent: return 360
            }
        }
    }

    /// Every side pane sits behind one 1pt divider.
    static let dividerWidth: CGFloat = 1

    /// Fits `terminalMinimumColumns` of the default 13pt terminal font plus
    /// the terminal's scroller, and an editor gutter plus about 45 columns.
    static let centerMinimumWidth: CGFloat = 440

    /// Columns the terminal keeps at `centerMinimumWidth`.
    static let terminalMinimumColumns = 50

    /// Resolved width of each visible side pane.
    let paneWidths: [Pane: CGFloat]
    /// Open panes that collapsed because the window is too narrow for them.
    let collapsedPanes: Set<Pane>
    let centerWidth: CGFloat

    /// The width to lay `pane` out at, or nil when it is closed or collapsed.
    func width(of pane: Pane) -> CGFloat? {
        paneWidths[pane]
    }

    /// - Parameters:
    ///   - requested: the width each open pane asks for. Closed panes are absent.
    ///   - askedFor: the pane the person last opened, if any.
    static func resolve(
        containerWidth: CGFloat, requested: [Pane: CGFloat], askedFor: Pane? = nil
    ) -> WorkbenchColumnLayout {
        func yieldsBefore(_ lhs: Pane, _ rhs: Pane) -> Bool {
            if lhs == askedFor || rhs == askedFor { return rhs == askedFor && lhs != rhs }
            return lhs < rhs
        }
        let container = max(containerWidth, 0)
        var open = requested
        var collapsed: Set<Pane> = []
        var widths = fit(open, in: container, inOrder: yieldsBefore)
        while widths == nil, let yielding = open.keys.min(by: yieldsBefore) {
            open.removeValue(forKey: yielding)
            collapsed.insert(yielding)
            widths = fit(open, in: container, inOrder: yieldsBefore)
        }
        let paneWidths = widths ?? [:]
        let used = paneWidths.values.reduce(0, +) + CGFloat(paneWidths.count) * dividerWidth
        return WorkbenchColumnLayout(
            paneWidths: paneWidths,
            collapsedPanes: collapsed,
            centerWidth: max(container - used, 0)
        )
    }

    /// Widths for `open` beside a minimum-width center column, shrinking the
    /// lowest-priority panes first, or nil when even their minimums overflow.
    private static func fit(
        _ open: [Pane: CGFloat], in container: CGFloat, inOrder yieldsBefore: (Pane, Pane) -> Bool
    ) -> [Pane: CGFloat]? {
        var widths: [Pane: CGFloat] = [:]
        for (pane, width) in open {
            widths[pane] = max(width, pane.minimumWidth)
        }
        let budget = container - centerMinimumWidth - CGFloat(open.count) * dividerWidth
        var overflow = widths.values.reduce(0, +) - budget
        for pane in widths.keys.sorted(by: yieldsBefore) where overflow > 0 {
            let current = widths[pane] ?? pane.minimumWidth
            let give = min(current - pane.minimumWidth, overflow)
            widths[pane] = current - give
            overflow -= give
        }
        return overflow <= 0 || open.isEmpty ? widths : nil
    }
}
