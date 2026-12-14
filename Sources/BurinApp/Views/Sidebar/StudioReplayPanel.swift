//
//  StudioReplayPanel.swift
//  burin
//
//  Replay with edits on the run timeline: its progress and Stop while it
//  runs, then the original and the replay side by side, call by call, with
//  Keep for the edits it ran with. Selecting a call row shows that call in
//  the timeline's own inspector.
//

import BurinCore
import Foundation
import SwiftUI

/// A run's check as a colored mark. No check result is never a pass.
struct StudioCheckMark: View {
    let check: StudioRunResult.Check?

    var body: some View {
        let passed = check?.status == .passed
        Image(systemName: check == nil ? "minus.circle" : passed ? "checkmark.circle.fill" : "xmark.circle.fill")
            .foregroundColor(check == nil ? .secondary : passed ? .green : .red)
            .accessibilityHidden(true)
    }
}

/// A run's check: its mark and its words.
struct StudioCheckLabel: View {
    let check: StudioRunResult.Check?
    let unchecked: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.xs) {
            StudioCheckMark(check: check)
            Text(StudioCheckWords.words(check, unchecked: unchecked))
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The header button that starts a replay with the staged edits.
struct StudioReplayButton: View {
    @ObservedObject var store: TestbenchReplayStore
    @State private var confirming = false

    var body: some View {
        let reason = store.replayUnavailableReason
        Button(action: { confirming = true }, label: {
            Label("Replay with edits", systemImage: "play.fill")
        })
        .buttonStyle(.burinPrimary)
        .controlSize(.small)
        .disabled(reason != nil)
        .help(reason ?? String(localized: "Run this task again with your edits. Calls before the first edited one come from the recording; the rest run live."))
        .accessibilityIdentifier("studio.replay.start")
        .confirmationDialog(String(localized: "Replay with edits?"), isPresented: $confirming) {
            Button("Replay") { store.replayWithEdits() }
        } message: {
            Text(verbatim: [
                String(localized: "Calls after the first edit run live on the recording's model, \(store.studioRun?.model.map(ModelRegistry.shared.modelName(id:)) ?? String(localized: "its default model")), and are billed like any run, up to your run spending limit. A replay can run for up to 4 hours; you can stop it at any time. When it ends, Burin runs the recording's check command on it."),
                String(localized: "The replay is saved as a recording that keeps your prompts, the model's replies and every file the agent reads, including any passwords or keys in them. It isn't redacted, so check it before you share it.")
            ].joined(separator: "\n\n"))
        }
    }
}

struct StudioReplayPanel: View {
    @ObservedObject var store: TestbenchReplayStore
    let replay: StudioReplay

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.md) {
            switch replay.phase {
            case .running(let calls):
                running(calls)
            case .finished(let outcome):
                finished(outcome)
            }
        }
        .padding(.horizontal, BurinSpacing.lg)
        .padding(.vertical, BurinSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle)
        .borderBottom()
        .accessibilityIdentifier("studio.replay.panel")
    }

    // MARK: Running

    private func running(_ calls: Int) -> some View {
        HStack(spacing: BurinSpacing.sm) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(progressText(calls))
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .accessibilityIdentifier("studio.replay.progress")
                // When call 1 is live, no call comes from the recording.
                if let first = replay.expectedFirstLiveCall, first > 1 {
                    Text("Calls before \(first) come from the recording; call \(first) onward runs live.")
                        .font(.burin(BurinFontSize.label))
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Button("Stop") { store.stopReplay() }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
                .accessibilityIdentifier("studio.replay.stop")
        }
    }

    private func progressText(_ calls: Int) -> String {
        guard calls > 0 else { return String(localized: "Restoring the starting files and replaying…") }
        if let first = replay.expectedFirstLiveCall, calls >= first {
            return String(localized: "Running live: model call \(calls)")
        }
        return String(localized: "Replaying from the recording: model call \(calls)")
    }

    // MARK: Finished

    @ViewBuilder
    private func finished(_ outcome: StudioReplayOutcome) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
            Image(systemName: icon(outcome))
                .foregroundColor(color(outcome))
            Text(headline(outcome))
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("studio.replay.outcome")
            Spacer(minLength: BurinSpacing.sm)
            Button(action: { store.dismissReplay() }, label: { Image(systemName: "xmark") })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(String(localized: "Close the comparison"))
                .accessibilityLabel("Close the comparison")
        }
        if let explanation = explanation(outcome) {
            Text(explanation)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let comparison = replay.comparison {
            runSummary(comparison)
            StudioAnswerCompare(store: store, comparison: comparison)
        }
        // A failed replay ran nothing worth keeping or opening.
        if case .failed = outcome {} else {
            if store.editsBuiltInPrompts(replay.edits) {
                Text(String(localized: "Built-in prompts can't be kept yet. Copy the edited text to use it elsewhere."))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        details(outcome)
    }

    private var actions: some View {
        HStack(spacing: BurinSpacing.sm) {
            if store.editsBuiltInPrompts(replay.edits) {
                Button("Copy edited text") { store.copyEditedText(replay.edits) }
                    .buttonStyle(.burinPrimary)
                    .help(String(localized: "Built-in prompts can't be kept yet. Copy the edited text to use it elsewhere."))
                    .accessibilityIdentifier("studio.replay.copyEdits")
            } else {
                Button("Keep these edits") { store.keepReplayEdits() }
                    .buttonStyle(.burinPrimary)
                    .help(String(localized: "Write the edits this replay ran with to: \(replay.edits.files.map(RunFragmentProvenance.displayName).joined(separator: ", "))"))
                    .accessibilityIdentifier("studio.replay.keep")
            }
            let onReplay = store.selectedTapePath == replay.replayTapePath
            Button(onReplay ? String(localized: "Show original") : String(localized: "Show replay")) {
                store.openReplayRun(original: onReplay)
            }
            .buttonStyle(.burinStandard)
            .disabled(replay.comparison?.replay.calls ?? 0 == 0)
        }
        .controlSize(.small)
    }

    private func headline(_ outcome: StudioReplayOutcome) -> String {
        switch outcome {
        case .finished(let liveAfter):
            switch liveAfter {
            case 0: return String(localized: "Replay finished. Every call ran live with your edits.")
            case 1: return String(localized: "Replay finished. Call 1 came from the recording; the rest ran live.")
            default:
                return String(localized: "Replay finished. Calls 1 to \(liveAfter) came from the recording; the rest ran live.")
            }
        case .diverged(let divergence):
            return String(localized: "Replay stopped at model call \(divergence.call): it no longer matched the recording.")
        case .failed:
            return String(localized: "The replay failed.")
        case .stopped:
            return String(localized: "You stopped the replay.")
        }
    }

    private func explanation(_ outcome: StudioReplayOutcome) -> String? {
        switch outcome {
        case .finished: return nil
        case .diverged:
            return String(localized: "The run stopped matching its recording, so Burin refused to continue rather than show a result it can't vouch for. The details below say what differed.")
        case .failed(let message): return message
        case .stopped: return nil
        }
    }

    private func icon(_ outcome: StudioReplayOutcome) -> String {
        if case .finished = outcome { return "checkmark.circle.fill" }
        if case .stopped = outcome { return "stop.circle" }
        return "exclamationmark.triangle.fill"
    }

    private func color(_ outcome: StudioReplayOutcome) -> Color {
        if case .finished = outcome { return .green }
        if case .stopped = outcome { return .secondary }
        return .orange
    }

    // MARK: Compare

    /// Each run in one line: check, cost, time and tool calls.
    private func runSummary(_ comparison: StudioRunComparison) -> some View {
        Grid(alignment: .leading, horizontalSpacing: BurinSpacing.md, verticalSpacing: BurinSpacing.xs) {
            summaryRow(String(localized: "Original"), comparison.original)
                .accessibilityIdentifier("studio.replay.check.original")
            summaryRow(String(localized: "With edits"), comparison.replay)
                .accessibilityIdentifier("studio.replay.check.replay")
        }
        .accessibilityIdentifier("studio.replay.runTable")
    }

    private func summaryRow(_ title: String, _ run: StudioRunComparison.Run) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title)
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.xs) {
                StudioCheckMark(check: run.check)
                Text(StudioCheckWords.summary(run))
                    .font(.burin(BurinFontSize.body))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .help(run.check.map { "\($0.command)\n\n\($0.outputTail)" } ?? "")
        }
        .accessibilityElement(children: .combine)
    }

    private func tokens(_ run: StudioRunComparison.Run) -> String {
        guard run.inputTokens != nil || run.outputTokens != nil else { return "–" }
        return String(localized: "\(run.inputTokens ?? 0) in, \(run.outputTokens ?? 0) out")
    }

    private func files(_ run: StudioRunComparison.Run) -> String {
        run.files.isEmpty ? String(localized: "None") : run.files.joined(separator: ", ")
    }

    /// Protocol detail for anyone checking Harn's report.
    private func details(_ outcome: StudioReplayOutcome) -> some View {
        DisclosureGroup("Details") {
            VStack(alignment: .leading, spacing: 3) {
                if let comparison = replay.comparison {
                    ForEach(Array([("original", comparison.original), ("replay", comparison.replay)].enumerated()),
                            id: \.offset) { _, named in
                        detail(named.0, "model_calls=\(named.1.calls) tokens=\(tokens(named.1)) ended=\(named.1.ending)")
                        detail("\(named.0)_files", files(named.1))
                    }
                }
                if case .diverged(let divergence) = outcome {
                    detail("divergence", "call \(divergence.call): \(divergence.what)")
                    detail("detail", divergence.detail)
                }
                if let check = replay.result?.check, check.status != .passed {
                    detail("check", check.command)
                    detail("check_output", check.outputTail)
                }
                if let planned = replay.result?.planned {
                    detail("planned", "live_after_calls=\(planned.liveAfterCalls) first_live_call=\(planned.firstLiveCall) from_edits=\(planned.plannedFromEdits)")
                }
                if let branch = replay.result?.branch {
                    detail("served", "calls=\(branch.servedCalls) tool_calls=\(branch.servedToolCalls) reads=\(branch.servedReads) file_effects=\(branch.appliedFileEffects)")
                    detail("live_calls", "\(branch.liveCalls)")
                    if !branch.externalStateWrites.isEmpty {
                        detail("external_state_writes", branch.externalStateWrites.joined(separator: ", "))
                    }
                }
                detail("replay", replay.replayTapePath)
            }
            .font(.burin(BurinFontSize.label, design: .monospaced))
            .textSelection(.enabled)
        }
        .font(.burin(BurinFontSize.label))
        .accessibilityIdentifier("studio.replay.details")
    }

    private func detail(_ key: String, _ value: String) -> some View {
        Text(verbatim: "\(key): \(value)")
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The answers of one live call, original against replay, as a single
/// unified diff. A menu picks the call; the first changed one shows first.
private struct StudioAnswerCompare: View {
    @ObservedObject var store: TestbenchReplayStore
    let comparison: StudioRunComparison
    @State private var chosen: Int?

    private var live: [StudioRunComparison.Call] { comparison.calls.filter { $0.source == .live } }

    private var shown: StudioRunComparison.Call? {
        live.first { $0.index == chosen } ?? live.first(where: \.changed) ?? live.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            if let call = shown {
                HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
                    Picker("Answer", selection: Binding(get: { call.index }, set: { index in
                        chosen = index
                        live.first { $0.index == index }.map(store.selectCompareCall)
                    })) {
                        ForEach(live) { item in
                            Text(String(localized: "Model call \(item.index)")).tag(item.index)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("studio.replay.diffCall")
                    Text(call.changed ? String(localized: "Different answer") : String(localized: "Same answer"))
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(call.changed ? .orange : .secondary)
                    Spacer(minLength: 0)
                    Text("Removed lines are the original's; added lines are the replay's.")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                diff(call)
            } else if !comparison.sourcesKnown {
                note(String(localized: "The replay's report isn't available, so which calls came from the recording is unknown."))
            } else {
                note(String(localized: "No call ran live, so there are no new answers to compare."))
            }
        }
        .accessibilityIdentifier("studio.replay.compare")
    }

    private func diff(_ call: StudioRunComparison.Call) -> some View {
        let lines = StudioAnswerDiff.lines(original: Self.answer(call.original), replay: Self.answer(call.replay))
        // As tall as the answers, up to a limit; longer answers scroll.
        return ViewThatFits(in: .vertical) {
            diffLines(lines)
            ScrollView { diffLines(lines) }
        }
        .frame(maxHeight: 240)
        .fixedSize(horizontal: false, vertical: true)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
            .stroke(Color.secondary.opacity(0.2)))
        .onTapGesture { store.selectCompareCall(call) }
        .accessibilityIdentifier("studio.replay.diff")
    }

    private func diffLines(_ lines: [StudioAnswerDiff.Line]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { line in
                Text(verbatim: Self.marker(line.kind) + line.text)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                    .foregroundColor(line.kind == .same ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, BurinSpacing.sm)
                    .padding(.vertical, 1)
                    .background(Self.tint(line.kind))
            }
        }
        .padding(.vertical, BurinSpacing.xsm)
        .textSelection(.enabled)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func answer(_ text: String?) -> String {
        text.map { $0.isEmpty ? String(localized: "(no text)") : $0 } ?? String(localized: "(no call)")
    }

    private static func marker(_ kind: StudioAnswerDiff.Kind) -> String {
        switch kind {
        case .same: return "  "
        case .removed: return "- "
        case .added: return "+ "
        }
    }

    private static func tint(_ kind: StudioAnswerDiff.Kind) -> Color {
        switch kind {
        case .same: return .clear
        case .removed: return Color.red.opacity(0.12)
        case .added: return Color.green.opacity(0.14)
        }
    }
}
