//
//  TestbenchReplaySidebarView.swift
//  burin
//
//  Native IDE surface for Harn testbench tapes: timeline inspection,
//  virtual-time scrubbing, annotation playback, and overlay diff preview.
//

import Foundation
import BurinCore
import SwiftUI

struct TestbenchReplaySidebarView: View {
    @ObservedObject var store: TestbenchReplayStore
    @ObservedObject var fileSystem: FileSystemModel
    @StateObject private var modelRegistry = ModelRegistry.shared
    @State private var showRecord = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if showRecord || store.tapes.isEmpty || store.recording?.isRunning == true
                || store.studioResult?.checkPassedBefore == true {
                StudioRecordPanel(store: store, fileSystem: fileSystem, modelRegistry: modelRegistry)
            }
            if let error = store.lastError {
                errorBanner(error)
            }
            if store.tapes.isEmpty {
                emptyState
            } else {
                content
            }
        }
        .accessibilityIdentifier("testbench.replay.sidebar")
        // After every load, including one that finished before this view appeared.
        .onChange(of: store.isLoading, initial: true) { _, loading in
            if !loading, let timeline = store.timeline { applyAutomation(timeline) }
        }
        .task(id: store.projectRoot) {
            // Let the project's open-time writers settle; the seed capture
            // refuses a project that changes while it is copied.
            if store.projectRoot != nil, StudioReplayAutomation.recordsRun,
               (try? await Task.sleep(nanoseconds: 20_000_000_000)) != nil {
                await StudioReplayAutomation.record(store: store, model: modelRegistry.selectedModel.id)
            }
        }
        .task(id: store.isTeachingPlaybackActive) {
            await runTeachingPlayback()
        }
    }

    private var header: some View {
        HStack(spacing: BurinSpacing.sm) {
            Text("Replay")
                .font(.burin(BurinFontSize.headline, weight: .semibold))
            Spacer(minLength: BurinSpacing.xs)
            if !store.tapes.isEmpty {
                Button(action: { showRecord.toggle() }, label: {
                    Image(systemName: showRecord ? "xmark.circle" : "plus.circle")
                        .font(.burin(BurinFontSize.bodyLarge))
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(showRecord ? String(localized: "Close the new run form") : String(localized: "Record a new run"))
                .accessibilityLabel("Record a new run")
                .accessibilityIdentifier("studio.record.toggle")
            }
            Menu {
                Picker("Show runs as", selection: $store.presentationMode) {
                    ForEach(TestbenchReplayPresentationMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .accessibilityIdentifier("testbench.replay.modePicker")
                Divider()
                Button("Refresh") { store.refresh() }
                    .accessibilityLabel("Refresh replay tapes")
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.burin(BurinFontSize.bodyLarge))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More for these runs")
            .accessibilityLabel("More for these runs")
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .borderBottom()
    }

    private var content: some View {
        VStack(spacing: 0) {
            if store.presentationMode == .calls {
                StudioRunList(store: store)
            } else if let tape = store.loadedTape {
                tapePicker
                timeline(tape)
            } else if store.isLoading {
                loading
            } else {
                emptyState
            }
        }
    }

    private var loading: some View {
        VStack {
            Spacer()
            ProgressView("Opening the run…").controlSize(.small)
            Spacer()
        }
        .accessibilityIdentifier("testbench.replay.loading")
    }

    private var tapePicker: some View {
        Picker("Recording", selection: Binding(
            get: { store.selectedTapePath ?? "" },
            set: { store.selectedTapePath = $0.isEmpty ? nil : $0 }
        )) {
            ForEach(store.tapes) { tape in
                Text(StudioRunList.title(tape)).tag(tape.path)
            }
        }
        .labelsHidden()
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .borderBottom()
    }

    private func timeline(_ tape: TestbenchTape) -> some View {
        VStack(spacing: 0) {
            tapeSummary(tape)
            scrubber(tape)
            Divider()
            // Stacked, not side by side: the sidebar is too narrow for two readable columns.
            VSplitView {
                eventList(tape)
                    .frame(minHeight: 160, idealHeight: 260)
                inspector(tape)
                    .frame(minHeight: 200)
            }
        }
    }

    private func tapeSummary(_ tape: TestbenchTape) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(tape.header.scriptPath ?? tape.sourceURL.lastPathComponent, systemImage: "terminal")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Text("\(tape.records.count) events")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                metric(String(localized: "vtime"), formatDuration(tape.durationMs))
                metric(String(localized: "harn"), tape.header.harnVersion ?? "-")
                metric(String(localized: "argv"), tape.header.argv.isEmpty ? "-" : tape.header.argv.joined(separator: " "))
            }
        }
        .padding(BurinSpacing.md)
        .background(BurinColors.surfaceSubtle)
        .borderBottom()
    }

    private func scrubber(_ tape: TestbenchTape) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(action: { store.isTeachingPlaybackActive.toggle() }, label: {
                    Image(systemName: store.isTeachingPlaybackActive ? "pause.fill" : "play.fill")
                        .frame(width: 18)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(tape.records.isEmpty)
                .accessibilityLabel(store.isTeachingPlaybackActive ? "Pause teaching replay" : "Play teaching replay")

                Slider(
                    value: Binding(
                        get: { store.scrubberProgress },
                        set: { store.setScrubberProgress($0) }
                    ),
                    in: 0...1
                )
                .accessibilityIdentifier("testbench.replay.scrubber")

                Text("#\(store.selectedSeq)")
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }
            eventKindLegend
        }
        .padding(BurinSpacing.md)
        .borderBottom()
    }

    private var eventKindLegend: some View {
        HStack(spacing: 8) {
            ForEach(["clock", "llm", "fs", "process", "network"], id: \.self) { kind in
                HStack(spacing: 4) {
                    Circle()
                        .fill(color(for: kind))
                        .frame(width: 7, height: 7)
                    Text(kind)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func eventList(_ tape: TestbenchTape) -> some View {
        List(tape.records) { record in
            Button(action: { store.select(record: record) }, label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(color(for: record.kind))
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.displayTitle)
                            .font(
                                .burin(
                                    BurinFontSize.body,
                                    weight: store.selectedSeq == record.seq ? .semibold : .regular
                                )
                            )
                            .fixedSize(horizontal: false, vertical: true)
                        Text("#\(record.seq) • \(formatVirtualTime(record, tape: tape))")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    let count = tape.annotations(for: record.seq).count
                    if count > 0 {
                        Text("\(count)")
                            .font(.burin(BurinFontSize.label, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(BurinColors.accent)
                            .continuousCornerRadius(BurinCornerRadius.sm)
                    }
                }
                .contentShape(Rectangle())
            })
            .buttonStyle(.plain)
            .tag(record.seq)
        }
        .listStyle(.sidebar)
    }

    private func inspector(_ tape: TestbenchTape) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let record = store.selectedRecord {
                    HStack(alignment: .firstTextBaseline) {
                        Label(record.kind, systemImage: icon(for: record.kind))
                            .font(.burin(BurinFontSize.headline, weight: .semibold))
                        Spacer()
                        Button(action: { store.copyBranchCommand() }, label: {
                            Label("Branch", systemImage: "arrow.triangle.branch")
                        })
                        .buttonStyle(.burinStandard)
                        .controlSize(.small)
                        .accessibilityIdentifier("testbench.replay.branchFromEvent")
                    }
                    Text("seq \(record.seq) • virtual \(record.virtualTimeMs) • monotonic \(record.monotonicMs)")
                        .font(.burin(BurinFontSize.label, design: .monospaced))
                        .foregroundColor(.secondary)
                    if let status = store.branchStatus {
                        Text(status)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(BurinColors.accent)
                    }
                    sectionTitle(String(localized: "Payload"))
                    codeBlock(tape.prettyPayload(for: record))
                }

                sectionTitle(String(localized: "Annotations"))
                if store.selectedAnnotations.isEmpty {
                    emptyInline(String(localized: "No annotations on this event."))
                } else {
                    ForEach(store.selectedAnnotations) { annotation in
                        annotationRow(annotation)
                    }
                }

                sectionTitle(String(localized: "Overlay Diff"))
                if store.selectedOverlay.changes.isEmpty {
                    emptyInline(String(localized: "No pending overlay writes at this point."))
                } else {
                    codeBlock(store.selectedOverlay.unifiedDiffPreview)
                }

                if store.presentationMode == .teach {
                    sectionTitle(String(localized: "Teaching Frame"))
                    teachingFrame(tape)
                }
            }
            .padding(BurinSpacing.md)
        }
    }

    private func annotationRow(_ annotation: TestbenchTapeAnnotation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(annotation.kind)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Text(annotation.id)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if let evidence = annotation.evidence, !evidence.isEmpty {
                Text(evidence)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }
        }
        .padding(10)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func teachingFrame(_ tape: TestbenchTape) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let record = store.selectedRecord {
                Text(record.displayTitle)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                Text("Frame \(record.seq + 1) of \(tape.records.count)")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            ForEach(store.selectedAnnotations) { annotation in
                if annotation.kind == "marker" || annotation.kind == "alternative" || annotation.kind == "note" {
                    Text(annotation.evidence ?? annotation.kind)
                        .font(.burin(BurinFontSize.body))
                }
            }
        }
        .padding(10)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 26))
                .foregroundColor(.secondary)
            Text("No recorded runs")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            Text("Record a run above. Runs saved in this project's .harn-runs folder also appear here.")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(text)
                .font(.burin(BurinFontSize.body))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(BurinSpacing.md)
        .background(Color.orange.opacity(0.1))
        .borderBottom()
    }

    private func metric(_ label: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(.secondary)
            Text(value)
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label, weight: .semibold))
            .foregroundColor(.secondary)
            .textCase(.uppercase)
    }

    private func codeBlock(_ text: String) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Text(text.isEmpty ? "{}" : text)
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func emptyInline(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.body))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func color(for kind: String) -> Color {
        if kind.hasPrefix("clock") || kind == "clock" { return BurinColors.info }
        if kind.hasPrefix("llm") || kind == "llm" { return BurinColors.reasoning }
        if kind.hasPrefix("file") || kind == "fs" { return .green }
        if kind.hasPrefix("process") || kind == "process" { return .orange }
        if kind.hasPrefix("network") || kind == "network" { return .red }
        return .secondary
    }

    private func icon(for kind: String) -> String {
        if kind.hasPrefix("clock") { return "clock" }
        if kind.hasPrefix("llm") { return "brain" }
        if kind.hasPrefix("file") { return "doc.text" }
        if kind.hasPrefix("process") { return "terminal" }
        if kind.hasPrefix("network") { return "network" }
        return "circle"
    }

    private func formatVirtualTime(_ record: TestbenchTapeRecord, tape: TestbenchTape) -> String {
        guard let first = tape.records.first else { return "0ms" }
        return formatDuration(record.virtualTimeMs - first.virtualTimeMs)
    }

    private func formatDuration(_ ms: Int64) -> String {
        if ms < 1_000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1_000
        return String(format: "%.2fs", seconds)
    }

    /// UI automation: select model call `BURIN_UI_TEST_STUDIO_CALL` and open the
    /// timeline window when `BURIN_UI_TEST_STUDIO_WINDOW=1`.
    private func applyAutomation(_ timeline: RunTimeline) {
        guard EditorAutomationSettings.isEnabled else { return }
        let env = ProcessInfo.processInfo.environment
        if let index = env["BURIN_UI_TEST_STUDIO_CALL"].flatMap(Int.init),
           let call = timeline.modelCall(index: index) {
            store.selectedSeq = call.seq
        }
        if env["BURIN_UI_TEST_STUDIO_WINDOW"] == "1" {
            RunTimelineWindow.show(store: store)
        }
        StudioReplayAutomation.run(store: store, timeline: timeline)
    }

    private func runTeachingPlayback() async {
        while store.isTeachingPlaybackActive && !Task.isCancelled {
            let delay = store.nextTeachingDelaySeconds()
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            store.advanceTeachingFrame()
        }
    }
}
