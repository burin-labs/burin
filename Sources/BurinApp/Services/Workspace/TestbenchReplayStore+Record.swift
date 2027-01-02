//
//  TestbenchReplayStore+Record.swift
//  burin
//
//  Record a run: the headless binary's Studio mode (`burin headless agent
//  --record-tape`) runs one task in a copy of the project, grades it with the
//  check command, and saves a recording that Replay with edits can branch.
//  The IDE starts it, follows its progress, and opens the new run.
//

import BurinCore
import Foundation

/// One run recorded from the IDE, from start to the opened recording.
struct StudioRecording: Equatable {
    enum Phase: Equatable {
        case running(callsSoFar: Int)
        case finished
        case failed(String)
        case stopped
    }

    let tapePath: String
    let model: String
    var phase: Phase

    var isRunning: Bool { if case .running = phase { return true } else { return false } }
}

extension TestbenchReplayStore {
    /// Why a new run can't be recorded, or nil when it can start.
    func recordUnavailableReason(task: String, model: String) -> String? {
        if recording?.isRunning == true { return String(localized: "A run is already being recorded.") }
        if replay?.isRunning == true { return String(localized: "Wait for the replay to finish.") }
        if projectRoot == nil { return String(localized: "Open a project to record a run in it.") }
        if task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Describe the task for the agent.")
        }
        if model.isEmpty { return String(localized: "Pick a model.") }
        if HarnVMBridge.findBurinRuntimeBinary() == nil {
            return String(localized: "Burin's command-line runtime isn't installed with this app, so it can't record runs.")
        }
        return nil
    }

    /// Record `task` on `model` in a copy of the project, graded by `check`.
    func recordRun(task: String, model: String, check: String) {
        guard recordUnavailableReason(task: task, model: model) == nil, let projectRoot,
              let binary = HarnVMBridge.findBurinRuntimeBinary() else { return }
        let check = check.trimmingCharacters(in: .whitespacesAndNewlines)
        let run = StudioRunProcess(
            binary: binary, projectRoot: projectRoot,
            directory: StudioRunProcess.directory(
                in: URL(fileURLWithPath: projectRoot).appendingPathComponent(".harn-runs/studio", isDirectory: true), prefix: "run"),
            arguments: ["--model", model] + (check.isEmpty ? [] : ["--verify-command", check])
                + ["--task", task.trimmingCharacters(in: .whitespacesAndNewlines)]
        )
        let tape = run.tape.path
        recording = StudioRecording(tapePath: tape, model: model, phase: .running(callsSoFar: 0))
        sourceStatus = nil
        runTask = Task { [weak self] in
            let ending = await run.run { [weak self] calls in
                self?.updateRecording(tape) { if $0.isRunning { $0.phase = .running(callsSoFar: calls) } }
            }
            self?.finishRecording(tape: tape, ending: ending)
        }
    }

    /// Stop the recording or replay that is running: its child is terminated.
    func stopRun() {
        runTask?.cancel()
    }

    /// Read the project's check from Burin's one resolver (`knowledge/memory`,
    /// the same answer as Settings and the TUI's `/checks`): the verify check,
    /// which falls back to the test check. Unknown stays unknown.
    func loadProjectCheck() {
        projectCheckTask?.cancel()
        projectCheck = nil
        guard let projectRoot else { return }
        projectCheckTask = Task { [weak self] in
            let rows = try? await ProjectMemoryClient(projectRoot: projectRoot).checks()
            guard let self, !Task.isCancelled, self.projectRoot == projectRoot else { return }
            self.projectCheck = rows?.first { $0.intent == .verify }
        }
    }

    private func finishRecording(tape: String, ending: StudioRunProcess.Ending) {
        let saved = StudioRunResult.load(tapePath: tape) != nil
        updateRecording(tape) { recording in
            if ending.stopped {
                recording.phase = .stopped
            } else if saved && ending.exitCode == 0 {
                recording.phase = .finished
            } else {
                // A saved recording still opens below; the error says why the run ended early.
                recording.phase = .failed(StudioReplayOutcome.failureText(ending.output)
                    ?? String(localized: "The run ended with exit status \(Int(ending.exitCode))."))
            }
        }
        refresh()
        if tapes.contains(where: { $0.path == tape }) { selectedTapePath = tape }
    }

    private func updateRecording(_ tape: String, _ change: (inout StudioRecording) -> Void) {
        guard var current = recording, current.tapePath == tape else { return }
        change(&current)
        recording = current
    }
}

extension ProjectCheckRow {
    /// The resolved check as one shell command run from the project root, or
    /// nil when Burin doesn't know one.
    var studioCheckCommand: String? {
        guard state == .resolved, !command.isEmpty else { return nil }
        guard !cwd.isEmpty else { return command }
        return "cd '\(cwd.replacingOccurrences(of: "'", with: "'\\''"))' && \(command)"
    }
}
