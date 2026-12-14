//
//  TestbenchReplayStore+Replay.swift
//  burin
//
//  Replay with edits: run the selected recording again through the headless
//  binary's branch mode with the staged prompt edits, follow its progress,
//  open the new run, and compare it with the original.
//

import BurinCore
import Foundation

/// One replay with edits, from start to compare.
struct StudioReplay: Equatable {
    enum Phase: Equatable {
        case running(callsSoFar: Int)
        case finished(StudioReplayOutcome)
    }

    let originalTapePath: String
    let replayTapePath: String
    /// The edits the replay ran with: what Keep writes after a compare.
    let edits: PromptChangeSet
    /// The first call whose prompts carry an edit, which Harn should run live.
    var expectedFirstLiveCall: Int?
    var phase: Phase
    var result: StudioRunResult?
    var comparison: StudioRunComparison?

    var isRunning: Bool { if case .running = phase { return true } else { return false } }
}

extension TestbenchReplayStore {
    /// Why Replay with edits is unavailable, or nil when it can start.
    var replayUnavailableReason: String? {
        if replay?.isRunning == true { return String(localized: "A replay is already running.") }
        if recording?.isRunning == true { return String(localized: "Wait for the recording to finish.") }
        // Harn branches only the format it writes; the engine refuses the same way.
        if let version = timeline?.version, version < RunTapeFormat.branchable {
            return String(localized: "This recording is from an older version; record it again to replay it.")
        }
        guard studioRun?.hasWorkspaceSeed == true else {
            return String(localized: "This recording didn't save its starting files, so it can't be replayed.")
        }
        if changeSet.isEmpty { return String(localized: "Edit the prompt text of a call to replay with it.") }
        if HarnVMBridge.findBurinRuntimeBinary() == nil {
            return String(localized: "Burin's command-line runtime isn't installed with this app, so it can't replay runs.")
        }
        return nil
    }

    /// Replay the selected run with the staged edits, then open the new run.
    func replayWithEdits() {
        guard replayUnavailableReason == nil, let originalTape = selectedTapePath, let projectRoot,
              let binary = HarnVMBridge.findBurinRuntimeBinary(), let timeline else { return }
        let edits = changeSet
        let editsJSON: Data
        do {
            editsJSON = try edits.branchEditsJSON()
        } catch let refusal as StudioReplayRefusal {
            sourceStatus = refusal.message
            return
        } catch {
            sourceStatus = error.localizedDescription
            return
        }
        let originalDir = URL(fileURLWithPath: originalTape).deletingLastPathComponent()
        let replayDir = Self.replayDirectory(for: originalDir)
        let replayTape = replayDir.appendingPathComponent("run.tape").path
        let editsFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-studio-edits-\(UUID().uuidString).json")
        do {
            try editsJSON.write(to: editsFile, options: .atomic)
        } catch {
            sourceStatus = String(localized: "Couldn't prepare the replay: \(error.localizedDescription)")
            return
        }
        var arguments = ["headless", "--project", projectRoot, "--print-json"]
        if WorkspaceTrustStore.effectiveTrustLevel(projectRoot: projectRoot) == .trusted {
            arguments.append("--trust-workspace")
        }
        arguments += ["agent", "--branch-from", originalDir.path, "--prompt-edits", editsFile.path,
                      "--record-tape", replayDir.path]
        if let mode = studioRun?.mode, !mode.isEmpty { arguments += ["--mode", mode] }
        let invocation = BoundedCLIProcessInvocation(
            binaryPath: binary, arguments: arguments, projectRoot: projectRoot,
            environment: ProcessInfo.processInfo.environment, timeoutSeconds: 4 * 60 * 60,
            maximumLineBytes: 16 << 20
        )
        replay = StudioReplay(originalTapePath: originalTape, replayTapePath: replayTape, edits: edits,
                              expectedFirstLiveCall: nil, phase: .running(callsSoFar: 0))
        sourceStatus = nil
        replayTask = Task { [weak self] in
            let expected = await Task.detached(priority: .utility) {
                Self.firstEditedCall(in: timeline, edits: edits)
            }.value
            self?.updateReplay(originalTape) { $0.expectedFirstLiveCall = expected }
            let output = StudioOutputBuffer()
            let progress = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let calls = await Task.detached(priority: .utility) {
                        (try? RunTimeline.index(tapeAt: URL(fileURLWithPath: replayTape)))?.modelCalls.count
                    }.value
                    guard let calls, !Task.isCancelled else { continue }
                    self?.updateReplay(originalTape) { replay in
                        if replay.isRunning { replay.phase = .running(callsSoFar: calls) }
                    }
                }
            }
            let result = await BoundedCLIProcessRunner.runStreamingStandardOutput(invocation) { output.append($0) }
            progress.cancel()
            try? FileManager.default.removeItem(at: editsFile)
            await self?.finishReplay(originalTape: originalTape, replayDir: replayDir,
                                     exitCode: result.exitCode, stopped: Task.isCancelled, output: output.text)
        }
    }

    /// Stop the replay: the child is terminated and the replay reads as stopped.
    func stopReplay() {
        replayTask?.cancel()
    }

    func dismissReplay() {
        guard replay?.isRunning != true else { return }
        replay = nil
    }

    /// Open the original run or its replay on the timeline.
    func openReplayRun(original: Bool) {
        guard let replay else { return }
        let path = original ? replay.originalTapePath : replay.replayTapePath
        refresh()
        if tapes.contains(where: { $0.path == path }) { selectedTapePath = path }
    }

    /// Select call `index` of the open run, from a compare row.
    func selectCompareCall(_ call: StudioRunComparison.Call) {
        guard let replay else { return }
        let seq = selectedTapePath == replay.replayTapePath
            ? call.branchSeq
            : timeline?.modelCall(index: call.index)?.seq
        if let seq { selectedSeq = seq }
    }

    /// Keep the edits the replay ran with.
    @discardableResult
    func keepReplayEdits() -> Task<Void, Never>? {
        guard let replay, !replay.isRunning else { return nil }
        return keepEdits(replay.edits)
    }

    private func finishReplay(originalTape: String, replayDir: URL, exitCode: Int32, stopped: Bool, output: String) async {
        let resultURL = replayDir.appendingPathComponent(StudioRunFile.resultFileName)
        let replayTape = replayDir.appendingPathComponent("run.tape")
        let loaded = await Task.detached(priority: .userInitiated) {
            let result = (try? Data(contentsOf: resultURL)).flatMap { try? StudioRunResult.decode($0) }
            let originalResult = StudioRunResult.load(tapePath: originalTape)
            let original = try? RunTimeline.index(tapeAt: URL(fileURLWithPath: originalTape))
            let replay = try? RunTimeline.index(tapeAt: replayTape)
            return (result, originalResult, original, replay)
        }.value
        let (result, originalResult, original, replayTimeline) = loaded
        let outcome = StudioReplayOutcome.classify(result: result, exitCode: exitCode, stopped: stopped, output: output)
        updateReplay(originalTape) { replay in
            replay.result = result
            replay.phase = .finished(outcome)
            if let original, let replayTimeline {
                replay.comparison = .build(original: original, replay: replayTimeline, originalResult: originalResult,
                                           result: result, outcome: outcome)
            }
        }
        // A replay that stopped before its first model call has nothing to show;
        // the comparison stays on the original run.
        if replayTimeline?.modelCalls.isEmpty == false { openReplayRun(original: false) }
    }

    private func updateReplay(_ originalTape: String, _ change: (inout StudioReplay) -> Void) {
        guard var current = replay, current.originalTapePath == originalTape else { return }
        change(&current)
        replay = current
    }

    /// A new directory beside the original, named for it and the time.
    nonisolated static func replayDirectory(for original: URL) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = original.lastPathComponent.components(separatedBy: "-replay-").first ?? original.lastPathComponent
        return original.deletingLastPathComponent()
            .appendingPathComponent("\(base)-replay-\(formatter.string(from: Date()))", isDirectory: true)
    }

    /// The first model call whose prompts carry a staged edit.
    nonisolated static func firstEditedCall(in timeline: RunTimeline, edits: PromptChangeSet) -> Int? {
        for summary in timeline.modelCalls {
            if let call = try? timeline.detail(of: summary), edits.touches(renderIDs: call.renders.keys) {
                return summary.index
            }
        }
        return nil
    }
}
