//
//  StudioRunList.swift
//  burin
//
//  What the debugger's sidebar shows while nothing is being debugged: the form
//  that records a run, and the project's recorded runs, grouped under the task
//  they ran, each by when it ran and whether it passed. The selected run opens
//  out to its check, cost and time, Open run, which shows it in the timeline
//  window, and Delete run.
//

import BurinCore
import SwiftUI

struct StudioRunList: View {
    @ObservedObject var store: TestbenchReplayStore
    @ObservedObject var fileSystem: FileSystemModel
    @StateObject private var modelRegistry = ModelRegistry.shared
    @State private var showRecord = false
    @State private var deleting: TestbenchTapeSummary?

    var body: some View {
        VStack(spacing: 0) {
            header
            if showRecord || store.tapes.isEmpty || store.recording?.isRunning == true
                || store.studioResult?.checkPassedBefore == true {
                StudioRecordPanel(store: store, fileSystem: fileSystem, modelRegistry: modelRegistry)
            }
            if let error = store.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.burin(BurinFontSize.body))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(BurinSpacing.md)
                    .background(BurinColors.warning.opacity(0.1))
                    .borderBottom()
            }
            if store.tapes.isEmpty {
                ContentUnavailableView(
                    "No recorded runs", systemImage: "play.rectangle.on.rectangle",
                    description: Text("Record a run above. Older runs in this project's .harn-runs folder are no longer listed.")
                )
            } else {
                runs
            }
        }
        .accessibilityIdentifier("studio.runs")
        .confirmationDialog(
            "Delete this run?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting
        ) { tape in
            Button("Delete run", role: .destructive) {
                Task { await store.deleteRun(tape) { RunTimelineWindow.window(for: store)?.close() } }
            }
        } message: { tape in
            Text(verbatim: [Self.title(tape), Self.subtitle(tape), String(localized: "This can't be undone.")].joined(separator: "\n"))
        }
    }

    private var header: some View {
        HStack(spacing: BurinSpacing.xs) {
            Text("Recorded runs")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            Spacer(minLength: BurinSpacing.xs)
            if !store.tapes.isEmpty {
                BurinIconButton(
                    title: showRecord ? String(localized: "Close the new run form") : String(localized: "Record a new run"),
                    systemImage: showRecord ? "xmark.circle" : "plus.circle",
                    help: showRecord ? String(localized: "Close the new run form") : String(localized: "Record a new run"),
                    action: { showRecord.toggle() }
                )
                .accessibilityIdentifier("studio.record.toggle")
            }
            BurinIconButton(title: String(localized: "Refresh"), systemImage: "arrow.clockwise",
                            help: String(localized: "Refresh"), action: { store.refresh() })
        }
        .padding(.horizontal, BurinSpacing.md)
        .workbenchHeader()
        .borderBottom()
    }

    /// Runs grouped under the task they ran, newest first. The selected run
    /// opens out to its check, cost and time, Open run and Delete run.
    private var runs: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: BurinSpacing.md) {
                ForEach(Self.groups(store.tapes), id: \.first?.path) { group in
                    VStack(alignment: .leading, spacing: BurinSpacing.xxs) {
                        Text(group.first.map(Self.title) ?? "")
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, BurinSpacing.md)
                            .padding(.bottom, BurinSpacing.xxs)
                            .help(group.first?.studioRun?.task ?? "")
                        ForEach(group) { tape in runRow(tape) }
                    }
                }
            }
            .padding(.vertical, BurinSpacing.md)
            .accessibilityIdentifier("testbench.replay.tapePicker")
        }
    }

    /// Consecutive runs of one task form a group; discovery lists newest first.
    private static func groups(_ tapes: [TestbenchTapeSummary]) -> [[TestbenchTapeSummary]] {
        var groups: [[TestbenchTapeSummary]] = []
        for tape in tapes {
            if let last = groups.last?.last, last.studioRun != nil, last.studioRun?.task == tape.studioRun?.task {
                groups[groups.count - 1].append(tape)
            } else {
                groups.append([tape])
            }
        }
        return groups
    }

    private func runRow(_ tape: TestbenchTapeSummary) -> some View {
        let selected = tape.path == store.selectedTapePath
        return VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            Button(action: { store.selectedTapePath = tape.path }, label: {
                HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.xsm) {
                    if let result = tape.studioResult {
                        StudioCheckMark(check: result.check)
                    } else {
                        Image(systemName: "circle.dotted").foregroundColor(.secondary).accessibilityHidden(true)
                    }
                    Text(Self.subtitle(tape))
                        .font(.burin(BurinFontSize.body, weight: selected ? .semibold : .regular))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            })
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            .accessibilityIdentifier("studio.sidebar.run.\(tape.runID)")
            if selected { selectedRun(tape) }
        }
        .padding(.horizontal, BurinSpacing.sm)
        .padding(.vertical, BurinSpacing.xsm)
        .background(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md)
                .fill(selected ? BurinColors.accent.opacity(0.12) : Color.clear)
        )
        .padding(.horizontal, BurinSpacing.xsm)
        .help(tape.runID)
    }

    private func selectedRun(_ tape: TestbenchTapeSummary) -> some View {
        HStack(alignment: .top, spacing: BurinSpacing.xs) {
            VStack(alignment: .leading, spacing: BurinSpacing.sm) { selectedRunDetail(tape) }
            Spacer(minLength: 0)
            if !tape.isRunning {
                BurinIconButton(title: String(localized: "Delete run"), systemImage: "trash",
                                help: String(localized: "Delete run"), action: { deleting = tape })
                    .disabled(store.recording?.isRunning == true || store.replay?.isRunning == true)
                    .accessibilityIdentifier("studio.sidebar.delete")
            }
        }
    }

    @ViewBuilder
    private func selectedRunDetail(_ tape: TestbenchTapeSummary) -> some View {
        if tape.isRunning {
            Text("This run is still going. Refresh the list once it has ended.")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("studio.sidebar.running")
        }
        if let result = tape.studioResult {
            Text([StudioCheckWords.words(result.check, unchecked: result.unchecked),
                  StudioCheckWords.cost(result.costUSD), StudioCheckWords.duration(result.wallMs)].metadataJoined())
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .help(result.check.map { "\($0.command)\n\n\($0.outputTail)" } ?? "")
                .accessibilityIdentifier("studio.sidebar.check")
            if result.checkPassedBefore {
                Label("Passed before the agent worked", systemImage: "exclamationmark.triangle.fill")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(StudioRunResult.checkPassedBeforeText)
                    .accessibilityIdentifier("studio.sidebar.checkBefore")
            }
        }
        if store.isLoading {
            ProgressView().controlSize(.small)
        } else if let timeline = store.timeline, !timeline.modelCalls.isEmpty {
            Button(action: { RunTimelineWindow.show(store: store) }, label: {
                Label("Open run", systemImage: "rectangle.and.text.magnifyingglass")
            })
            .buttonStyle(.burinPrimary)
            .controlSize(.small)
            .help(String(localized: "See every call, edit its prompt text, and replay with your edits."))
            .accessibilityIdentifier("studio.sidebar.open")
        } else {
            Text("This run has no model calls.")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A run by its task's first sentence; a run Burin didn't record keeps its folder name.
    static func title(_ tape: TestbenchTapeSummary) -> String {
        StudioCheckWords.title(task: tape.studioRun?.task)
            ?? (tape.displayName == "run.tape" ? tape.runID : "\(tape.runID) / \(tape.displayName)")
    }

    /// When the run started and whether it replayed edits.
    private static func subtitle(_ tape: TestbenchTapeSummary) -> String {
        let when = tape.modifiedAt.map { $0.formatted(.dateTime.month(.abbreviated).day().hour().minute()) } ?? tape.runID
        guard tape.studioRun != nil else { return when }
        let kind = tape.studioRun?.branchedFrom != nil ? String(localized: "Replay with edits") : String(localized: "Recording")
        return [kind, when].metadataJoined()
    }
}
