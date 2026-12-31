import SwiftUI

/// The sizes the dividers drag. The columns observe them and the window does
/// not, so a drag lays panes out again without rebuilding them.
@MainActor
final class WorkbenchPaneSizes: ObservableObject {
    @Published var fileTree: CGFloat
    @Published var assistant: CGFloat
    @Published var terminal: CGFloat

    init(_ layout: LayoutPreference) {
        fileTree = layout.fileTreeWidth
        assistant = layout.llmPanelWidth
        terminal = layout.terminalHeight
    }
}

/// Places the workbench's panes side by side.
///
/// Panes arrive as built views, not closures. During a drag they compare equal
/// and SwiftUI only moves them.
struct WorkbenchColumns<FileTree: View, Assistant: View, Center: View, DebugSidebar: View, Sessions: View>: View {
    typealias Pane = WorkbenchColumnLayout.Pane

    @ObservedObject var sizes: WorkbenchPaneSizes
    @ObservedObject var buttonSpace: WindowButtonSpace
    let openPanes: Set<Pane>
    let sessionsWidth: CGFloat
    let fileTreeOnLeft: Bool
    let assistantOnRight: Bool
    let fileTree: FileTree
    let assistant: Assistant
    let center: Center
    let debugSidebar: DebugSidebar
    let sessions: Sessions

    private static var debugSidebarWidth: CGFloat { 280 }

    private var requested: [Pane: CGFloat] {
        let widths: [Pane: CGFloat] = [
            .fileTree: sizes.fileTree,
            .agent: sizes.assistant,
            .debugSidebar: Self.debugSidebarWidth,
            .sessions: sessionsWidth
        ]
        return widths.filter { openPanes.contains($0.key) }
    }

    var body: some View {
        GeometryReader { geometry in
            let columns = WorkbenchColumnLayout.resolve(containerWidth: geometry.size.width, requested: requested)
            HStack(alignment: .top, spacing: 0) {
                if fileTreeOnLeft, let width = columns.width(of: .fileTree) {
                    fileTree.frame(width: width)
                        .environment(\.windowButtonSpace, space(for: .fileTree, in: columns))
                    fileTreeDivider
                }
                if !assistantOnRight, let width = columns.width(of: .agent) {
                    assistant.frame(width: width)
                        .environment(\.windowButtonSpace, space(for: .agent, in: columns))
                    assistantDivider
                }

                center
                    .environment(\.workbenchHeight, geometry.size.height)
                    .environment(\.isSessionPaneVisible, columns.width(of: .sessions) != nil)
                    .environment(\.windowButtonSpace, space(for: nil, in: columns))
                    .frame(width: columns.centerWidth)

                if !fileTreeOnLeft, let width = columns.width(of: .fileTree) {
                    fileTreeDivider
                    fileTree.frame(width: width)
                }
                if assistantOnRight, let width = columns.width(of: .agent) {
                    assistantDivider
                    assistant.frame(width: width)
                }
                if let width = columns.width(of: .debugSidebar) {
                    PanelBoundaryDivider()
                    debugSidebar.frame(width: width)
                }
                if let width = columns.width(of: .sessions) {
                    PanelBoundaryDivider()
                    sessions.frame(width: width)
                }
            }
            // Top-anchored: if a column is ever taller than the window, the
            // overflow is cut at the bottom and every pane header stays on
            // screen instead of sliding under the title bar.
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .clipped()
        }
    }

    /// The window's buttons sit over the leftmost pane; `nil` is the center.
    private func space(for pane: Pane?, in columns: WorkbenchColumnLayout) -> CGFloat {
        let leftmost: Pane? = if fileTreeOnLeft, columns.width(of: .fileTree) != nil {
            .fileTree
        } else if !assistantOnRight, columns.width(of: .agent) != nil {
            .agent
        } else {
            nil
        }
        return pane == leftmost ? buttonSpace.leading : 0
    }

    private var fileTreeDivider: some View {
        DraggableDivider(
            size: $sizes.fileTree,
            direction: .vertical,
            minSize: Pane.fileTree.minimumWidth,
            maxSize: 720,
            inverted: !fileTreeOnLeft
        )
    }

    private var assistantDivider: some View {
        DraggableDivider(
            size: $sizes.assistant,
            direction: .vertical,
            minSize: Pane.agent.minimumWidth,
            maxSize: 800,
            inverted: assistantOnRight
        )
    }
}

/// The terminal, problems and output panel under the editor, with its divider.
struct WorkbenchBottomPanel<Content: View>: View {
    @ObservedObject var sizes: WorkbenchPaneSizes
    @Environment(\.workbenchHeight) private var workbenchHeight
    let content: Content

    var body: some View {
        DraggableDivider(
            size: $sizes.terminal,
            direction: .horizontal,
            minSize: 60,
            maxSize: 500,
            inverted: true
        )
        // A short window keeps room for the editor above.
        content.frame(height: min(sizes.terminal, workbenchHeight / 2))
    }
}

extension EnvironmentValues {
    /// Room a pane's top header leaves for the window's buttons.
    @Entry var windowButtonSpace: CGFloat = 0
    /// Height the workbench columns share.
    @Entry var workbenchHeight: CGFloat = .infinity
    /// False when the sessions pane is closed or the window has no room for it.
    @Entry var isSessionPaneVisible = false
}
