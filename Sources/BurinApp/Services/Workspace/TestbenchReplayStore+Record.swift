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
        let runDir = Self.recordingDirectory(projectRoot: projectRoot)
        let tape = runDir.appendingPathComponent("run.tape").path
        var arguments = ["headless", "--project", projectRoot, "--print-json"]
        if WorkspaceTrustStore.effectiveTrustLevel(projectRoot: projectRoot) == .trusted {
            arguments.append("--trust-workspace")
        }
        arguments += ["agent", "--record-tape", runDir.path, "--model", model]
        let check = check.trimmingCharacters(in: .whitespacesAndNewlines)
        if !check.isEmpty { arguments += ["--verify-command", check] }
        arguments += ["--task", task.trimmingCharacters(in: .whitespacesAndNewlines)]
        let invocation = BoundedCLIProcessInvocation(
            binaryPath: binary, arguments: arguments, projectRoot: projectRoot,
            environment: ProcessInfo.processInfo.environment, timeoutSeconds: 4 * 60 * 60,
            maximumLineBytes: 16 << 20
        )
        recording = StudioRecording(tapePath: tape, model: model, phase: .running(callsSoFar: 0))
        sourceStatus = nil
        recordingTask = Task { [weak self] in
            let output = StudioOutputBuffer()
            let progress = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let calls = await Task.detached(priority: .utility) {
                        (try? RunTimeline.index(tapeAt: URL(fileURLWithPath: tape)))?.modelCalls.count
                    }.value
                    guard let calls, !Task.isCancelled else { continue }
                    self?.updateRecording(tape) { if $0.isRunning { $0.phase = .running(callsSoFar: calls) } }
                }
            }
            let result = await BoundedCLIProcessRunner.runStreamingStandardOutput(invocation) { output.append($0) }
            progress.cancel()
            self?.finishRecording(tape: tape, exitCode: result.exitCode, stopped: Task.isCancelled, output: output.text)
        }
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

    func stopRecording() {
        recordingTask?.cancel()
    }

    func dismissRecording() {
        guard recording?.isRunning != true else { return }
        recording = nil
    }

    private func finishRecording(tape: String, exitCode: Int32, stopped: Bool, output: String) {
        let saved = StudioRunResult.load(tapePath: tape) != nil
        updateRecording(tape) { recording in
            if stopped {
                recording.phase = .stopped
            } else if saved && exitCode == 0 {
                recording.phase = .finished
            } else {
                // A saved recording still opens below; the error says why the run ended early.
                recording.phase = .failed(StudioReplayOutcome.failureText(output)
                    ?? String(localized: "The run ended with exit status \(Int(exitCode))."))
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

    /// A new directory in the project's `.harn-runs/studio/`, named for the time.
    nonisolated static func recordingDirectory(projectRoot: String) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".harn-runs/studio", isDirectory: true)
            .appendingPathComponent("run-\(formatter.string(from: Date()))", isDirectory: true)
    }
}

/// Lines a child printed, gathered from the reader thread.
final class StudioOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: "\n")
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
