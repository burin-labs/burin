//
//  RunTimelineView.swift
//  burin
//
//  Agent Studio phase 1: a recorded run as a rail of numbered calls beside
//  the selected call's full request. Prompt text shows where each fragment
//  came from, and template text can be edited into a staged change set.
//

import AppKit
import BurinCore
import Foundation
import SwiftUI

struct RunTimelineView: View {
    @ObservedObject var store: TestbenchReplayStore
    let timeline: RunTimeline
    private let railItems: [RunRailItem]

    init(store: TestbenchReplayStore, timeline: RunTimeline) {
        self.store = store
        self.timeline = timeline
        railItems = RunRailItem.rows(timeline.entries)
    }

    @FocusState private var railFocused: Bool

    /// Wide enough for "Find files pkg/manifest" on one line; longer subjects wrap.
    private static let railWidth: CGFloat = 220

    var body: some View {
        VStack(spacing: 0) {
            header
            // A running replay stays on screen whichever run is open, so Stop is always reachable.
            if replayPanelShown, let replay = store.replay {
                StudioReplayPanel(store: store, replay: replay)
            }
            HStack(spacing: 0) {
                rail
                Divider()
                RunCallInspector(store: store, timeline: timeline)
            }
        }
        .accessibilityIdentifier("studio.timeline")
    }

    // MARK: Header

    /// The replay panel owns the next step while it shows.
    private var replayPanelShown: Bool {
        guard let replay = store.replay else { return false }
        return replay.isRunning || [replay.originalTapePath, replay.replayTapePath].contains(store.selectedTapePath)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: BurinSpacing.md) {
            VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                Text(StudioCheckWords.title(task: store.studioRun?.task) ?? store.runName)
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .help("\(store.studioRun?.task ?? store.runName)\n\n"
                        + String(localized: "\(timeline.modelCalls.count) model calls, \(timeline.toolCalls.count) tool calls"))
                    .accessibilityIdentifier("studio.timeline.title")
                HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
                    if let result = store.studioResult {
                        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.xsm) {
                            StudioCheckLabel(check: result.check, unchecked: result.unchecked)
                            Text("\(StudioCheckWords.cost(result.costUSD)) · \(StudioCheckWords.duration(result.wallMs))")
                                .font(.burin(BurinFontSize.body))
                                .foregroundColor(.secondary)
                                .fixedSize()
                        }
                        .help(result.check.map { "\($0.command)\n\n\($0.outputTail)" } ?? "")
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("studio.timeline.check")
                    }
                    if timeline.isIncomplete {
                        Text("Incomplete")
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                            .foregroundColor(.orange)
                            .help("The recording ends partway through an event: the run was still going, or stopped "
                                + "while writing. Everything before that event is shown.")
                            .accessibilityIdentifier("studio.timeline.incomplete")
                    }
                }
                // Its own line, so it wraps at narrow widths instead of crowding the check.
                if store.studioResult?.checkPassedBefore == true {
                    Label("Passed before the agent worked", systemImage: "exclamationmark.triangle.fill")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(StudioRunResult.checkPassedBeforeText)
                        .accessibilityIdentifier("studio.timeline.checkBefore")
                }
            }
            Spacer(minLength: BurinSpacing.sm)
            nextStep
            overflowMenu
        }
        .padding(.horizontal, BurinSpacing.lg)
        .padding(.vertical, BurinSpacing.md)
        .background(BurinColors.surfaceSubtle)
        .borderBottom()
    }

    /// The one next step for this run: edit prompt text, then replay with it.
    @ViewBuilder
    private var nextStep: some View {
        if !replayPanelShown, store.studioRun != nil {
            if store.changeSet.isEmpty {
                Text("Click prompt text below to edit it.")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 220, alignment: .trailing)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("studio.timeline.hint")
            } else {
                HStack(spacing: BurinSpacing.sm) {
                    RunEditedBadge(store: store)
                    StudioReplayButton(store: store)
                }
            }
        }
    }

    private var overflowMenu: some View {
        Menu {
            Button("Reveal the recording in Finder") { store.revealRecording() }
            Button("Copy run as JSON Lines") { store.copyRunJSONL() }
            Button("Copy request JSON for this call") { store.copySelectedRequestJSON() }
                .disabled(store.selectedCall == nil)
            Divider()
            Button("Export as Markdown…") { store.exportMarkdown() }
            Button("Print or Save as PDF…") { store.printRun() }
            Divider()
            if store.editsBuiltInPrompts() {
                Button("Copy edited text (built-in prompts can't be kept yet)") { store.copyEditedText() }
            } else {
                Button("Keep staged edits") { store.keepEdits() }
                    .disabled(store.changeSet.isEmpty)
            }
            Button("Discard staged edits") { store.discardEdits() }
                .disabled(store.changeSet.isEmpty)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions for this run")
        .accessibilityLabel("More actions for this run")
        .accessibilityIdentifier("studio.timeline.menu")
    }

    // MARK: Rail

    /// A lazy stack, not a `List`: selecting a call far down a 4,000-row
    /// `List` held the main thread for about 25 seconds.
    private var rail: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(railItems) { item in
                        railRow(item)
                    }
                }
                .padding(.vertical, BurinSpacing.xs)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($railFocused)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                step(press.key == .upArrow ? -1 : 1)
                return .handled
            }
            .onKeyPress(.return) {
                railFocused = false
                return .handled
            }
            .onAppear { reveal(store.selectedEntry?.id, in: proxy, anchor: .center) }
            .onChange(of: store.selectedSeq) { _, seq in reveal(seq, in: proxy, anchor: nil) }
        }
        .frame(width: Self.railWidth)
        .background(BurinColors.surfaceSubtle)
        .accessibilityLabel("Calls in this run")
        .accessibilityIdentifier("studio.timeline.rail")
    }

    private static let railRowHeight: CGFloat = 28

    private func railRow(_ item: RunRailItem) -> some View {
        let entry = item.entries[0]
        let selected = item.contains(store.selectedEntry?.id)
        let failed = item.entries.contains { entry in
            // A result the tape didn't keep isn't a failure; the row says it wasn't recorded.
            if case .tool(let call) = entry { return call.outcome.value != nil && call.outcomeKind != "ok" }
            return false
        }
        return RunRailRow(entry: entry, count: item.entries.count, failed: failed, edited: isEdited(entry))
            .padding(.horizontal, BurinSpacing.md)
            .padding(.vertical, BurinSpacing.xs)
            .frame(maxWidth: .infinity, minHeight: Self.railRowHeight, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? BurinColors.accent.opacity(0.18) : Color.clear)
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
            .onTapGesture { store.selectedSeq = entry.id }
            .id(entry.id)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { store.selectedSeq = entry.id }
            .accessibilityIdentifier("studio.timeline.entry.\(entry.id)")
    }

    /// Arrow keys move the selection one row up or down the rail.
    private func step(_ delta: Int) {
        guard !railItems.isEmpty else { return }
        let current = railItems.firstIndex { $0.contains(store.selectedEntry?.id) } ?? 0
        let next = min(max(current + delta, 0), railItems.count - 1)
        store.selectedSeq = railItems[next].id
    }

    private func reveal(_ seq: UInt64?, in proxy: ScrollViewProxy, anchor: UnitPoint?) {
        guard let row = railItems.first(where: { $0.contains(seq) }) else { return }
        proxy.scrollTo(row.id, anchor: anchor)
    }

    private func isEdited(_ entry: RunTimelineEntry) -> Bool {
        guard case .model(let call) = entry, let detail = store.selectedCall, detail.id == call.id else { return false }
        return store.isEdited(detail)
    }
}

// MARK: - Rail row

/// One line of words per call: "1 Model call", or a tool's title and its main
/// argument ("Find files pkg/manifest"). Tool rows sit under the call number.
private struct RunRailRow: View {
    let entry: RunTimelineEntry
    /// Back-to-back host commands with no recorded command line share one row.
    let count: Int
    let failed: Bool
    let edited: Bool

    /// Room for a four-digit call number.
    static let numberWidth: CGFloat = 28

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
            switch entry {
            case .model(let call):
                Text(verbatim: String(call.index))
                    .font(.burin(BurinFontSize.body, weight: .semibold, design: .monospaced))
                    .frame(width: Self.numberWidth, alignment: .trailing)
                Text(call.isAgentTurn ? "Model call"
                     : call.role?.hasPrefix("burin.classify.") == true ? "Burin's routing step" : "Burin's internal step")
                    .font(.burin(BurinFontSize.body, weight: call.isAgentTurn ? .semibold : .regular))
                    .foregroundColor(call.isAgentTurn ? .primary : .secondary)
                if edited {
                    Text("Edited")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(.orange)
                }
            case .tool(let call):
                Color.clear.frame(width: Self.numberWidth, height: 1)
                VStack(alignment: .leading, spacing: BurinSpacing.xxs) {
                    (Text(title(call)) + Text(" " + subject(call)).foregroundColor(.secondary))
                        .font(.burin(BurinFontSize.body))
                        .fixedSize(horizontal: false, vertical: true)
                    if failed {
                        Text("Error")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                            .foregroundColor(.orange)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .help(label)
    }

    private func title(_ call: RunToolCall) -> String {
        count > 1 ? String(localized: "Run \(count) commands") : RunToolTitle.title(for: call.tool)
    }

    /// The main argument, or that the tape didn't keep it.
    private func subject(_ call: RunToolCall) -> String {
        if let subject = call.subject { return subject }
        if count > 1 { return String(localized: "(commands not recorded)") }
        if call.isHostCommand { return String(localized: "(command not recorded)") }
        return call.outcome.value == nil ? String(localized: "(not recorded)") : ""
    }

    private var label: String {
        switch entry {
        case .model(let call):
            return String(localized: "Model call \(call.index), \(call.model ?? "model")\(edited ? ", edited since recording" : "")")
        case .tool(let call):
            let subject = subject(call).isEmpty ? "" : " " + subject(call)
            return String(localized: "\(title(call))\(subject) (\(call.tool)), \(call.outcomeKind)")
        }
    }
}

/// "Edited" with Keep and Discard, shown while edits are staged.
struct RunEditedBadge: View {
    @ObservedObject var store: TestbenchReplayStore

    var body: some View {
        Menu {
            if store.editsBuiltInPrompts() {
                Button("Copy edited text (built-in prompts can't be kept yet)") { store.copyEditedText() }
            } else {
                Button("Keep: write to \(store.changeSet.files.map(RunFragmentProvenance.displayName).joined(separator: ", "))") {
                    store.keepEdits()
                }
            }
            Button("Discard") { store.discardEdits() }
        } label: {
            Label("Edited", systemImage: "pencil")
                .font(.burin(BurinFontSize.body, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .foregroundColor(.orange)
        .help("Staged edits to the prompt files. The recorded run is unchanged until you keep them.")
        .accessibilityIdentifier("studio.timeline.edited")
    }
}

/// The same timeline in a resizable window, sharing the sidebar's store. Each
/// project's store gets its own window, so one never shows another's run.
@MainActor
enum RunTimelineWindow {
    private static var windows: [ObjectIdentifier: NSWindow] = [:]
    private static var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    static func show(store: TestbenchReplayStore) {
        let key = ObjectIdentifier(store)
        if let window = windows[key] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let root = RunTimelineWindowContent(store: store)
        let host = NSHostingController(rootView: root)
        // The window does not follow the content's size: a long run's minimum height is
        // its full length, which put the window and its sheets past the bottom of the
        // screen. Both columns scroll, so a fixed window shows every call.
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.contentMinSize = NSSize(width: 760, height: 480)
        let project = store.projectRoot.map { URL(fileURLWithPath: $0).lastPathComponent }
        window.title = project.map { String(localized: "Run timeline, \($0)") } ?? String(localized: "Run timeline")
        window.setContentSize(NSSize(width: 1_100, height: 820))
        window.isReleasedWhenClosed = false
        window.center()
        windows[key] = window
        // The window holds the store, so its key can't be reused while it is open; closing lets both go.
        closeObservers[key] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                windows[key] = nil
                closeObservers.removeValue(forKey: key).map(NotificationCenter.default.removeObserver)
            }
        }
        window.makeKeyAndOrderFront(nil)
    }

    /// The window showing `store`'s timeline, if one is open.
    static func window(for store: TestbenchReplayStore) -> NSWindow? {
        windows[ObjectIdentifier(store)]
    }
}

private struct RunTimelineWindowContent: View {
    @ObservedObject var store: TestbenchReplayStore
    /// The IDE's own light or dark choice, as its other windows apply it.
    @ObservedObject private var theme = ThemeManager.shared

    var body: some View {
        Group {
            if let timeline = store.timeline, !timeline.modelCalls.isEmpty {
                RunTimelineView(store: store, timeline: timeline)
            } else {
                Text(store.isLoading ? "Opening the run…" : "No recorded model calls in this run.")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .preferredColorScheme(theme.activeScheme.swiftUIColorScheme)
    }
}
