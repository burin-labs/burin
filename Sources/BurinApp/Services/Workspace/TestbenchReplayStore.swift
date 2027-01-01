//
//  TestbenchReplayStore.swift
//  burin
//
//  Sidebar state for recorded Harn testbench tapes.
//

import AppKit
import BurinCore
import Foundation
import os

private let testbenchReplayLogger = Logger(
    subsystem: "com.burin.code",
    category: "TestbenchReplay"
)

enum TestbenchReplayPresentationMode: String, CaseIterable, Identifiable {
    case calls = "Calls"
    case inspect = "Events"
    case teach = "Teach"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .calls: return String(localized: "Calls")
        case .inspect: return String(localized: "Events")
        case .teach: return String(localized: "Teaching")
        }
    }
}

@MainActor
final class TestbenchReplayStore: ObservableObject {
    /// Where Copy writes; tests pass a private pasteboard.
    var pasteboard: NSPasteboard = .general
    @Published private(set) var projectRoot: String?
    @Published private(set) var tapes: [TestbenchTapeSummary] = []
    @Published private(set) var loadedTape: TestbenchTape?
    @Published private(set) var lastError: String?
    @Published var selectedTapePath: String? {
        didSet { loadSelectedTape() }
    }
    @Published var selectedSeq: UInt64 = 0 {
        didSet { if selectedSeq != oldValue { loadSelectedCall() } }
    }
    @Published var presentationMode: TestbenchReplayPresentationMode = .calls {
        didSet { loadFullTapeIfNeeded() }
    }
    @Published var isTeachingPlaybackActive = false
    @Published private(set) var branchStatus: String?
    /// The call index of the selected run; nil until it loads.
    @Published private(set) var timeline: RunTimeline?
    /// The selected model call's full request, decoded off the main thread.
    @Published private(set) var selectedCall: RunModelCall?
    /// The selected call's request text with provenance, built with it off the main thread.
    @Published private(set) var selectedFragments: RunCallFragments?
    /// Why the selected call's request can't be shown, when its record is damaged.
    @Published private(set) var callError: (id: RunModelCall.ID, message: String)?
    @Published private(set) var isLoading = false
    @Published var sourceStatus: String?
    /// Staged prompt edits for this run; written only by Keep.
    @Published var changeSet = PromptChangeSet()
    /// Bumped when staged edits are dropped, so edited text reloads as recorded.
    @Published var changeSetGeneration = 0
    /// The selected run's Studio run file, when it saved what a replay needs.
    @Published private(set) var studioRun: StudioRunFile?
    /// The selected run's result file: its grade, wall time and cost.
    @Published private(set) var studioResult: StudioRunResult?
    /// The latest run recorded from the IDE; it outlives opening the run.
    @Published var recording: StudioRecording?
    /// The project's check, as Burin resolves it, for a new recording's check
    /// command; nil until it loads or when it could not be read.
    @Published var projectCheck: ProjectCheckRow?
    var projectCheckTask: Task<Void, Never>?
    var recordingTask: Task<Void, Never>?
    /// The latest replay with edits; it outlives opening its result.
    @Published var replay: StudioReplay?
    var replayTask: Task<Void, Never>?

    private var indexTask: Task<Void, Never>?
    private var fullTapeTask: Task<Void, Never>?
    private var callTask: Task<Void, Never>?
    private var loadingCallID: RunModelCallSummary.ID?
    /// Template files read for this run; replaced when the run changes or Keep rewrites them.
    var templateFiles = RunTemplateFiles { _ in nil }

    func makeTemplateFiles() -> RunTemplateFiles {
        let root = projectRoot
        return RunTemplateFiles { Self.resolveTemplatePath($0, projectRoot: root) }
    }

    /// Resolves once the selected run's index, its selected call and (when
    /// shown) its event list have loaded.
    func waitUntilLoaded() async {
        await indexTask?.value
        await fullTapeTask?.value
        await callTask?.value
    }

    /// The selected timeline entry; a selection outside it (a raw event) means the first call.
    var selectedEntry: RunTimelineEntry? {
        timeline.flatMap { $0.entry(seq: selectedSeq) ?? $0.entries.first }
    }

    func configure(projectRoot: String?) {
        let normalized = projectRoot?.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = normalized?.isEmpty == false ? normalized : nil
        guard root != self.projectRoot else { return }
        self.projectRoot = root
        refresh()
        loadProjectCheck()
    }

    func refresh() {
        guard let projectRoot else {
            tapes = []
            loadedTape = nil
            timeline = nil
            selectedTapePath = nil
            return
        }
        tapes = TestbenchTapeDiscovery.discover(projectRoot: projectRoot)
        if selectedTapePath == nil || !tapes.contains(where: { $0.path == selectedTapePath }) {
            selectedTapePath = tapes.first?.path
        } else {
            loadSelectedTape()
        }
    }

    func setScrubberProgress(_ progress: Double) {
        guard let loadedTape else {
            selectedSeq = 0
            return
        }
        selectedSeq = loadedTape.selectedSeq(progress: progress)
    }

    func select(record: TestbenchTapeRecord) {
        selectedSeq = record.seq
    }

    var selectedRecord: TestbenchTapeRecord? {
        loadedTape?.record(seq: selectedSeq)
    }

    var selectedAnnotations: [TestbenchTapeAnnotation] {
        loadedTape?.annotations(for: selectedSeq) ?? []
    }

    var selectedOverlay: TestbenchOverlaySnapshot {
        loadedTape?.overlaySnapshot(upTo: selectedSeq) ?? TestbenchOverlaySnapshot(changes: [])
    }

    var scrubberProgress: Double {
        loadedTape?.progress(for: selectedSeq) ?? 0
    }

    func advanceTeachingFrame() {
        guard let tape = loadedTape, !tape.records.isEmpty else { return }
        let seqs = tape.records.map(\.seq)
        guard let index = seqs.firstIndex(of: selectedSeq) else {
            selectedSeq = seqs[0]
            return
        }
        selectedSeq = seqs[seqs.index(after: index) % seqs.count]
    }

    func nextTeachingDelaySeconds() -> Double {
        guard let tape = loadedTape,
              let current = selectedRecord,
              let next = tape.records.first(where: { $0.seq > current.seq }) else {
            return 0.45
        }
        let deltaMs = max(0, next.virtualTimeMs - current.virtualTimeMs)
        return min(2.0, max(0.12, Double(deltaMs) / 1_000.0))
    }

    func copyBranchCommand() {
        let command = branchCommand()
        pasteboard.clearContents()
        pasteboard.setString(command, forType: .string)
        branchStatus = "Copied branch command for event \(selectedSeq)."
    }

    func branchCommand() -> String {
        guard let tape = loadedTape else { return "" }
        let script = shellQuoted(tape.header.scriptPath ?? "<script.harn>")
        let fixture = projectRoot.flatMap { root in
            try? TestbenchReplayFixtureWriter.writeLLMFixture(
                fromTapeAt: tape.sourceURL,
                toDirectory: URL(fileURLWithPath: root)
                    .appendingPathComponent(".burin/testbench/replay-llm-fixtures", isDirectory: true)
            )
        }
        var parts = [
            "BURIN_TESTBENCH_BRANCH_FROM_SEQ=\(selectedSeq)",
            "BURIN_TESTBENCH_SOURCE_TAPE=\(shellQuoted(tape.sourceURL.path))",
            "harn",
            "test-bench",
            "run"
        ]
        if let startedAt = tape.header.startedAtUnixMs {
            parts += ["--start-at", "\(startedAt)"]
        }
        parts += [
            "--emit-tape",
            shellQuoted(branchTapePath(for: tape, seq: selectedSeq))
        ]
        if let fixture {
            parts += ["--llm-fixture", shellQuoted(fixture.path)]
        }
        parts.append(script)
        if !tape.header.argv.isEmpty {
            parts.append("--")
            parts.append(contentsOf: tape.header.argv.map(shellQuoted))
        }
        return parts.joined(separator: " ")
    }

    /// Index the selected run off the main thread; the event list loads only
    /// when it is shown, since it decodes every record.
    private func loadSelectedTape() {
        indexTask?.cancel()
        fullTapeTask?.cancel()
        callTask?.cancel()
        loadingCallID = nil
        loadedTape = nil
        timeline = nil
        selectedCall = nil
        selectedFragments = nil
        callError = nil
        templateFiles = makeTemplateFiles()
        sourceStatus = nil
        changeSet = PromptChangeSet()
        changeSetGeneration += 1
        studioRun = selectedTapePath.flatMap(StudioRunFile.load(tapePath:))
        studioResult = selectedTapePath.flatMap(StudioRunResult.load(tapePath:))
        guard let path = selectedTapePath else {
            isLoading = false
            selectedSeq = 0
            return
        }
        isLoading = true
        let url = URL(fileURLWithPath: path)
        indexTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try RunTimeline.index(tapeAt: url) }
            }.value
            guard let self, !Task.isCancelled, self.selectedTapePath == path else { return }
            self.isLoading = false
            switch result {
            case .success(let timeline):
                self.timeline = timeline
                self.lastError = nil
                // Open on the agent's first call: an edit to Burin's routing step doesn't change the work.
                self.selectedSeq = timeline.firstAgentCall?.seq ?? timeline.firstSeq
                self.loadSelectedCall()
                self.loadFullTapeIfNeeded()
            case .failure(let error):
                self.lastError = error.localizedDescription
                testbenchReplayLogger.error("Failed to index run: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func loadFullTapeIfNeeded() {
        guard let timeline, loadedTape == nil, fullTapeTask == nil || fullTapeTask?.isCancelled == true,
              presentationMode != .calls || timeline.modelCalls.isEmpty,
              let path = selectedTapePath else { return }
        let url = URL(fileURLWithPath: path)
        fullTapeTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try TestbenchTape.load(from: url) }
            }.value
            guard let self, !Task.isCancelled, self.selectedTapePath == path else { return }
            self.fullTapeTask = nil
            switch result {
            case .success(let tape):
                self.loadedTape = tape
                if timeline.entry(seq: self.selectedSeq) == nil, tape.record(seq: self.selectedSeq) == nil {
                    self.selectedSeq = tape.records.first?.seq ?? 0
                }
            case .failure(let error):
                self.lastError = error.localizedDescription
            }
        }
    }

    private func loadSelectedCall() {
        guard case .model(let call)? = selectedEntry, let timeline else { return }
        // Already shown, or already loading: restarting would starve a slow call.
        guard selectedCall?.id != call.id, loadingCallID != call.id else { return }
        callTask?.cancel()
        selectedCall = nil
        selectedFragments = nil
        loadingCallID = call.id
        let templates = templateFiles
        callError = nil
        callTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                Result { () throws -> (RunModelCall, RunCallFragments) in
                    let detail = try timeline.detail(of: call)
                    return (detail, RunCallFragments.build(detail, templates: templates))
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.loadingCallID = nil
            guard case .model(let current)? = self.selectedEntry, current.id == call.id else { return }
            switch loaded {
            case .success(let (detail, fragments)):
                self.selectedFragments = fragments
                self.selectedCall = detail
            case .failure(let error):
                self.callError = (call.id, error.localizedDescription)
            }
        }
    }

    // MARK: - Source navigation

    /// Open the template that produced a prompt fragment, at the line Harn
    /// recorded for it. Never claims a line Harn did not record.
    func openSource(renderID: String, span: RunPromptSpan?) {
        guard let render = selectedCall?.renders[renderID] else {
            sourceStatus = "This fragment's prompt render isn't in the recording."
            return
        }
        let uri = span?.templateURI.isEmpty == false ? span!.templateURI : render.templateURI
        let name = Self.displayName(uri)
        guard let path = resolveTemplatePath(uri) else {
            sourceStatus = uri.hasPrefix("std://")
                ? "\(name) is one of Harn's built-in prompts, and its source isn't on this machine."
                : "\(name) isn't on disk any more."
            return
        }
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": path, Notification.isFromPerson: true])
        let chain = (span?.includeChain ?? []).map { "\(Self.displayName($0.templateURI)) line \($0.templateLine)" }
        let via = chain.isEmpty ? "" : ", included from " + chain.joined(separator: " → ")
        switch span.map(render.sourceLine(of:)) ?? .notRecorded {
        case .recorded(let line, let column):
            goTo(path: path, line: line, column: column)
            sourceStatus = "Opened \(name) line \(line)\(via)"
        case .anchored(let line, let anchor):
            goTo(path: path, line: line, column: 1)
            sourceStatus = "Opened \(name) at line \(line), \(anchor). Harn didn't record this text's own line\(via)."
        case .notRecorded:
            sourceStatus = "Opened \(name); line not recorded\(via)."
        }
    }

    private func goTo(path: String, line: Int, column: Int) {
        let location: [AnyHashable: Any] = ["filePath": path, "line": line, "column": column]
        // Let the document load before addressing its editor.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NotificationCenter.default.post(name: .editorScrollToLine, object: nil, userInfo: location)
            NotificationCenter.default.post(name: .editorFlashLine, object: nil, userInfo: location)
        }
    }

    /// Template URIs are absolute paths, `file://` URLs, `@/`-rooted project
    /// paths, or project-relative paths.
    func resolveTemplatePath(_ uri: String) -> String? {
        Self.resolveTemplatePath(uri, projectRoot: projectRoot)
    }

    nonisolated static func resolveTemplatePath(_ uri: String, projectRoot: String?) -> String? {
        var path = uri
        if path.hasPrefix("file://") { path = URL(string: path)?.path ?? String(path.dropFirst(7)) }
        var candidates: [String] = []
        if path.hasPrefix("std://") {
            // Harn embeds its built-in prompts; their source opens only from a named Harn checkout.
            guard let source = ProcessInfo.processInfo.environment["BURIN_STUDIO_HARN_SRC"] else { return nil }
            candidates.append((source as NSString)
                .appendingPathComponent("crates/harn-stdlib/src/stdlib/" + path.dropFirst("std://".count)))
        } else if path.hasPrefix("/") {
            candidates.append(path)
        } else if let root = projectRoot {
            let relative = path.hasPrefix("@/") ? String(path.dropFirst(2)) : path
            candidates.append((root as NSString).appendingPathComponent(relative))
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    private static func displayName(_ uri: String) -> String {
        let trimmed = uri.hasPrefix("@/") ? String(uri.dropFirst(2)) : uri
        let parts = trimmed.split(separator: "/")
        return parts.suffix(2).joined(separator: "/")
    }

    private func branchTapePath(for tape: TestbenchTape, seq: UInt64) -> String {
        let stem = tape.sourceURL.deletingPathExtension().lastPathComponent
        return tape.sourceURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(stem).branch-\(seq).tape", isDirectory: false)
            .path
    }

    private func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
