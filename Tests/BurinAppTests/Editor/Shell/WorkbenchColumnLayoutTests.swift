import AcceptanceSupport
import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import BurinApp
@testable import BurinCore

/// Pins the workbench's horizontal layout: with every side pane open the
/// editor and terminal column keeps its minimum width, and the columns
/// never extend past the window. Before `WorkbenchColumnLayout`, the side
/// panes kept their fixed widths and the editor and terminal were squeezed
/// to a one-character strip while the rightmost pane ran off the window.
@MainActor
final class WorkbenchColumnLayoutTests: XCTestCase {
    private typealias Layout = WorkbenchColumnLayout
    private typealias Pane = WorkbenchColumnLayout.Pane

    /// The widths a fresh `LayoutPreference` asks for, debug sidebar included.
    private static let defaultRequests: [Pane: CGFloat] = [
        .fileTree: LayoutPreference().fileTreeWidth,
        .agent: LayoutPreference().llmPanelWidth,
        .debugSidebar: 280,
        .sessions: LayoutPreference().sessionPaneWidth
    ]

    /// The window's own minimum width.
    private static let minimumWindowWidth = MainWindowFramePolicy.minimumContentSize.width

    func testMinimumWindowWithEveryPaneOpenKeepsEditorAndFitsWindow() {
        let layout = Layout.resolve(containerWidth: Self.minimumWindowWidth, requested: Self.defaultRequests)

        XCTAssertGreaterThanOrEqual(layout.centerWidth, Layout.centerMinimumWidth)
        assertFits(layout, in: Self.minimumWindowWidth)
        XCTAssertNotNil(layout.width(of: .agent))
    }

    func testDefaultWindowShrinksSidePanesBeforeCollapsingSessions() {
        let requests = Self.defaultRequests.filter { $0.key != .debugSidebar }
        let layout = Layout.resolve(containerWidth: 1280, requested: requests)

        XCTAssertEqual(layout.collapsedPanes, [])
        XCTAssertEqual(layout.width(of: .sessions), Pane.sessions.minimumWidth)
        XCTAssertGreaterThanOrEqual(layout.centerWidth, Layout.centerMinimumWidth)
        assertFits(layout, in: 1280)
    }

    func testWideWindowGivesEveryPaneItsRequestedWidth() {
        let layout = Layout.resolve(containerWidth: 2560, requested: Self.defaultRequests)

        XCTAssertEqual(layout.collapsedPanes, [])
        XCTAssertEqual(layout.width(of: .sessions), 360)
        XCTAssertEqual(layout.width(of: .fileTree), 240)
        // A request under the pane's minimum is raised to it.
        XCTAssertEqual(layout.width(of: .agent), Pane.agent.minimumWidth)
        assertFits(layout, in: 2560)
    }

    func testThePaneAskedForGivesWayLast() {
        let both: [Pane: CGFloat] = [.fileTree: 420, .agent: 760]
        let sidebar = Layout.resolve(containerWidth: 1280, requested: both, askedFor: .fileTree)
        XCTAssertEqual(sidebar.width(of: .fileTree), 420)
        XCTAssertEqual(sidebar.width(of: .agent), 418)
        let assistant = Layout.resolve(containerWidth: 1280, requested: both, askedFor: .agent)
        XCTAssertEqual(assistant.width(of: .agent), 678)

        // Too narrow for both at their minimums.
        XCTAssertEqual(Layout.resolve(containerWidth: 900, requested: both, askedFor: .fileTree).collapsedPanes, [.agent])
        for pane in Pane.allCases {
            let layout = Layout.resolve(containerWidth: Self.minimumWindowWidth, requested: Self.defaultRequests, askedFor: pane)
            XCTAssertNotNil(layout.width(of: pane), "\(pane) was asked for and is not on screen")
            assertFits(layout, in: Self.minimumWindowWidth)
        }
    }

    /// The window has no room for the sessions pane, so its command must show
    /// it, not close what nobody can see.
    func testTogglingAPaneThatHasNoRoomBringsItUp() throws {
        let sizes = WorkbenchPaneSizes(LayoutPreference())
        let hosting = NSHostingView(rootView: columns(sizes, open: Set(Pane.allCases)))
        hosting.frame = CGRect(x: 0, y: 0, width: Self.minimumWindowWidth, height: 400)
        func settle() {
            TestWait.steady("the panes", turns: 20) {
                hosting.layoutSubtreeIfNeeded()
                return sizes.collapsed
            }
        }
        settle()
        XCTAssertTrue(sizes.collapsed.contains(.sessions))
        var isOpen = true
        sizes.toggle(.sessions, &isOpen)
        settle()
        XCTAssertTrue(isOpen)
        XCTAssertFalse(sizes.collapsed.contains(.sessions))
        sizes.toggle(.sessions, &isOpen)
        XCTAssertFalse(isOpen)

        // Opening a pane is asking for it.
        hosting.rootView = columns(sizes, open: [.fileTree, .agent, .sessions])
        settle()
        hosting.rootView = columns(sizes, open: Set(Pane.allCases))
        settle()
        XCTAssertEqual(sizes.askedFor, .debugSidebar)
        XCTAssertFalse(sizes.collapsed.contains(.debugSidebar))
    }

    private func columns(
        _ sizes: WorkbenchPaneSizes, open: Set<Pane>
    ) -> WorkbenchColumns<Color, Color, Color, Color, Color> {
        WorkbenchColumns(
            sizes: sizes, buttonSpace: WindowButtonSpace(), openPanes: open, sessionsWidth: 360,
            fileTreeOnLeft: true, assistantOnRight: true,
            fileTree: .red, assistant: .green, center: .white, debugSidebar: .blue, sessions: .gray
        )
    }

    /// Every combination of open panes at every width from the window
    /// minimum up keeps the center column and each visible pane at or above
    /// its minimum and sums exactly to the window.
    func testEveryPaneCombinationFitsAtEveryWindowWidth() {
        let panes = Pane.allCases
        for mask in 0..<(1 << panes.count) {
            let requests = Dictionary(uniqueKeysWithValues: panes.enumerated().compactMap { index, pane in
                mask & (1 << index) == 0 ? nil : (pane, Self.defaultRequests[pane] ?? 0)
            })
            for width in stride(from: Self.minimumWindowWidth, through: 2200, by: 7) {
                let layout = Layout.resolve(containerWidth: width, requested: requests)
                XCTAssertGreaterThanOrEqual(layout.centerWidth, Layout.centerMinimumWidth, "mask \(mask) width \(width)")
                assertFits(layout, in: width, "mask \(mask) width \(width)")
                for (pane, paneWidth) in layout.paneWidths {
                    XCTAssertGreaterThanOrEqual(paneWidth, pane.minimumWidth, "\(pane) mask \(mask) width \(width)")
                }
                XCTAssertTrue(layout.collapsedPanes.isSubset(of: Set(requests.keys)))
            }
        }
    }

    /// A window narrower than the editor's minimum hands it everything
    /// rather than laying anything out past the edge.
    func testWindowNarrowerThanEditorCollapsesEveryPane() {
        let layout = Layout.resolve(containerWidth: 300, requested: Self.defaultRequests)

        XCTAssertEqual(layout.paneWidths, [:])
        XCTAssertEqual(layout.centerWidth, 300)
    }

    func testCenterMinimumHoldsTheTerminalMinimumColumns() {
        let font = FontManager.shared.terminalFont(size: 13)
        let cellWidth = ("M" as NSString).size(withAttributes: [.font: font]).width
        let usable = Layout.centerMinimumWidth - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        XCTAssertGreaterThanOrEqual(Int(usable / cellWidth), Layout.terminalMinimumColumns)
    }

    /// The sessions pane's header lays every control out untruncated and
    /// unwrapped within the pane's minimum width: before, the title and the
    /// Debug toggle wrapped and the format picker ran past the window.
    func testSessionsHeaderFitsUnwrappedAtPaneMinimumWidth() {
        let header = AgentSessionsHeader(
            filterText: .constant(""),
            debugMode: .constant(false)
        )
        let ideal = NSHostingController(rootView: header.fixedSize()).view.fittingSize
        XCTAssertGreaterThan(ideal.width, 0)
        XCTAssertLessThanOrEqual(ideal.width, Pane.sessions.minimumWidth)
    }

    /// Renders the workbench columns with the real sessions pane and
    /// dividers at several window widths. Set `BURIN_LAYOUT_SNAPSHOT_DIR` to
    /// keep the PNGs for inspection.
    func testRenderWorkbenchColumnsAtSeveralWidths() throws {
        let registry = Self.populatedRegistry()
        let outputDir = ProcessInfo.processInfo.environment["BURIN_LAYOUT_SNAPSHOT_DIR"]
        for width: CGFloat in [1024, Self.minimumWindowWidth, 1280, 1440] {
            let layout = Layout.resolve(containerWidth: width, requested: Self.defaultRequests.filter { $0.key != .debugSidebar })
            let view = WorkbenchColumnsSnapshot(layout: layout, registry: registry)
                .frame(width: width, height: 520)
            let hosting = NSHostingView(rootView: view)
            hosting.frame = CGRect(x: 0, y: 0, width: width, height: 520)
            hosting.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 0)
            if let outputDir {
                let url = URL(fileURLWithPath: outputDir).appendingPathComponent("workbench-\(Int(width)).png")
                try png.write(to: url)
            }
        }
    }

    private func assertFits(
        _ layout: Layout,
        in width: CGFloat,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let used = layout.centerWidth
            + layout.paneWidths.values.reduce(0, +)
            + CGFloat(layout.paneWidths.count) * Layout.dividerWidth
        XCTAssertEqual(used, width, accuracy: 0.001, message, file: file, line: line)
    }

    private static func populatedRegistry() -> HarnSessionRegistry {
        let registry = HarnSessionRegistry()
        let task = "Use your shell command tool to run exactly these two commands, one at a time, and report each exit code"
        let failures = [
            "Burin could not start the agent: the sandbox refused the workspace.",
            "The model provider rejected the request (401)."
        ]
        let states: [HarnSessionState] = [.failed, .failed, .finished, .running]
        for (index, state) in states.enumerated() {
            let reason = state == .failed ? failures[index] : nil
            let acknowledged = index == 0
            let entry = HarnSessionEntry(
                kind: .agentLoop,
                label: HarnSessionEntry.title(forTask: task, fallback: "Chat"),
                projectRoot: "/tmp/proj",
                task: task,
                model: "gpt-6-sol",
                state: .running
            )
            registry.register(entry)
            registry.updateState(id: entry.id, state: state, failureReason: reason)
            if acknowledged { registry.acknowledgeFailure(id: entry.id) }
        }
        return registry
    }
}

/// The workbench row with stand-ins for the editor, terminal, file tree,
/// and agent panes, and the real sessions pane and dividers.
private struct WorkbenchColumnsSnapshot: View {
    let layout: WorkbenchColumnLayout
    let registry: HarnSessionRegistry

    var body: some View {
        HStack(spacing: 0) {
            if let width = layout.width(of: .fileTree) {
                stand("Files", width: width)
                DraggableDivider(size: .constant(width), direction: .vertical)
            }
            VStack(spacing: 0) {
                stand("Editor", width: layout.centerWidth)
                DraggableDivider(size: .constant(180), direction: .horizontal)
                stand("Terminal \(WorkbenchColumnLayout.terminalMinimumColumns)+ columns", width: layout.centerWidth)
                    .frame(height: 180)
            }
            .frame(width: layout.centerWidth)
            if let width = layout.width(of: .agent) {
                DraggableDivider(size: .constant(width), direction: .vertical)
                stand("AI Assistant", width: width)
            }
            if let width = layout.width(of: .sessions) {
                PanelBoundaryDivider()
                AgentSessionsPane(registry: registry)
                    .frame(width: width)
                    .background(BurinColors.surfaceChrome)
            }
        }
        .background(BurinColors.surfaceChrome)
        .clipped()
    }

    private func stand(_ title: String, width: CGFloat) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: width)
            .frame(maxHeight: .infinity)
    }
}
