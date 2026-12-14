//
//  StudioRunList.swift
//  burin
//
//  The Replay tab's runs: grouped under the task they ran, each by when it
//  ran and whether it passed. The selected run opens out to its check, cost
//  and time and one action, Open run, which shows it in the timeline window.
//

import SwiftUI

struct StudioRunList: View {
    @ObservedObject var store: TestbenchReplayStore

    /// Runs grouped under the task they ran, newest first. The selected run
    /// opens out to its check, cost and time and its one action, Open run.
    var body: some View {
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

    @ViewBuilder
    private func selectedRun(_ tape: TestbenchTapeSummary) -> some View {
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
            Button("Show its events") { store.presentationMode = .inspect }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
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
