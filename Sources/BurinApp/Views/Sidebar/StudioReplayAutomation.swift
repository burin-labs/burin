//
//  StudioReplayAutomation.swift
//  burin
//
//  UI automation for Record and Replay with edits, for hosts that can't click:
//  record a run, stage an edit, start the replay, then Keep, through the same
//  store actions as the buttons, saving a snapshot of the timeline window at
//  each step. Runs only when `BURIN_UI_AUTOMATION` is on.
//
//  BURIN_UI_TEST_STUDIO_RECORD    task to record on the selected model, once the Replay tab opens
//  BURIN_UI_TEST_STUDIO_CHECK     the recording's check command; defaults to the project's resolved check
//  BURIN_UI_TEST_STUDIO_MODEL     model id to record on instead of the selected model
//  BURIN_UI_TEST_STUDIO_EDIT      "find=>replace" in the first editable prompt text containing `find`
//  BURIN_UI_TEST_STUDIO_REPLAY    "1": replay once the edit is staged
//  BURIN_UI_TEST_STUDIO_KEEP      "1": keep the replay's edits after the compare
//  BURIN_UI_TEST_STUDIO_SNAPSHOTS directory for the window snapshots
//

import AppKit
import Foundation

@MainActor
enum StudioReplayAutomation {
    private static var started = false
    private static var recorded = false

    /// Whether this automation records a run, which needs a trusted project
    /// so the agent can change files in its copy.
    nonisolated static var recordsRun: Bool {
        ProcessInfo.processInfo.environment["BURIN_UI_TEST_STUDIO_RECORD"] != nil
    }

    static func record(store: TestbenchReplayStore, model: String) async {
        let env = ProcessInfo.processInfo.environment
        guard EditorAutomationSettings.isEnabled, !recorded, let task = env["BURIN_UI_TEST_STUDIO_RECORD"] else { return }
        recorded = true
        let model = env["BURIN_UI_TEST_STUDIO_MODEL"] ?? model
        // Without an explicit check, record with the one the project resolves, as the panel would.
        await store.projectCheckTask?.value
        store.recordRun(task: task, model: model,
                        check: env["BURIN_UI_TEST_STUDIO_CHECK"] ?? store.projectCheck?.studioCheckCommand ?? "")
        if let reason = store.recordUnavailableReason(task: task, model: model), store.recording == nil {
            store.sourceStatus = "Automation: \(reason)"
        }
    }

    static func run(store: TestbenchReplayStore, timeline: RunTimeline) {
        let env = ProcessInfo.processInfo.environment
        // A recording automation edits the run it recorded, not an older one.
        guard EditorAutomationSettings.isEnabled, !started,
              !recordsRun || (store.recording?.phase == .finished && store.selectedTapePath == store.recording?.tapePath),
              let edit = env["BURIN_UI_TEST_STUDIO_EDIT"]?.components(separatedBy: "=>"), edit.count == 2 else { return }
        started = true
        let snapshots = env["BURIN_UI_TEST_STUDIO_SNAPSHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        Task { @MainActor in
            let templates = store.templateFiles
            let found = await Task.detached { () -> (UInt64, RunCallFragments.Fragment)? in
                for summary in timeline.modelCalls {
                    guard let call = try? timeline.detail(of: summary) else { continue }
                    let fragments = RunCallFragments.build(call, templates: templates)
                    for field in fragments.fields.values {
                        if let fragment = field.fragments.first(where: {
                            $0.provenance.isEditable && $0.run.text.contains(edit[0])
                        }) { return (summary.seq, fragment) }
                    }
                }
                return nil
            }.value
            guard let (seq, fragment) = found else {
                store.sourceStatus = "Automation: no editable prompt text contains \(edit[0])."
                return
            }
            store.selectedSeq = seq
            RunTimelineWindow.show(store: store)
            await store.waitUntilLoaded()
            guard let call = store.selectedCall else { return }
            store.stage(RunTextFragment(run: fragment.run, provenance: fragment.provenance, staged: nil),
                        text: fragment.run.text.replacingOccurrences(of: edit[0], with: edit[1]), in: call)
            store.changeSetGeneration += 1
            await snapshot(store, "a-staged-edit", to: snapshots)
            guard env["BURIN_UI_TEST_STUDIO_REPLAY"] == "1" else { return }
            store.replayWithEdits()
            await snapshot(store, "b-replay-running", to: snapshots, settle: 150_000_000)
            while store.replay?.isRunning == true { try? await Task.sleep(nanoseconds: 500_000_000) }
            await store.waitUntilLoaded()
            await snapshot(store, "c-compare", to: snapshots)
            guard env["BURIN_UI_TEST_STUDIO_KEEP"] == "1" else { return }
            await store.keepReplayEdits()?.value
            await snapshot(store, "d-keep", to: snapshots)
        }
    }

    private static func snapshot(
        _ store: TestbenchReplayStore, _ name: String, to directory: URL?, settle: UInt64 = 700_000_000
    ) async {
        guard let directory, let window = RunTimelineWindow.window(for: store) else { return }
        try? await Task.sleep(nanoseconds: settle)
        guard let png = WindowSnapshot.png(of: window, maxBytes: 8_000_000) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? png.write(to: directory.appendingPathComponent("\(name).png"))
    }
}
