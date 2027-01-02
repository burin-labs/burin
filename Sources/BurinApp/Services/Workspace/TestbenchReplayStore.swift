//
//  TestbenchReplayStore.swift
//  burin
//
//  State for the recorded runs of a project and the selected run.
//

import AppKit
import BurinCore
import Foundation
import os

private let testbenchReplayLogger = Logger(
    subsystem: "com.burin.code",
    category: "TestbenchReplay"
)

@MainActor
final class TestbenchReplayStore: ObservableObject {
    /// Where Copy writes; tests pass a private pasteboard.
    var pasteboard: NSPasteboard = .general
    @Published private(set) var projectRoot: String?
    @Published private(set) var tapes: [TestbenchTapeSummary] = []
    @Published private(set) var lastError: String?
    @Published var selectedTapePath: String? {
        didSet { loadSelectedTape() }
    }
    @Published var selectedSeq: UInt64 = 0 {
        didSet { if selectedSeq != oldValue { loadSelectedCall() } }
    }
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
    /// The latest replay with edits; it outlives opening its result.
    @Published var replay: StudioReplay?
    /// The recording or replay under way; only one runs at a time.
    var runTask: Task<Void, Never>?

    private var indexTask: Task<Void, Never>?
    private var callTask: Task<Void, Never>?
    private var loadingCallID: RunModelCallSummary.ID?
    /// Template files read for this run; replaced when the run changes or Keep rewrites them.
    var templateFiles = RunTemplateFiles { _ in nil }

    func makeTemplateFiles() -> RunTemplateFiles {
        let root = projectRoot
        return RunTemplateFiles { Self.resolveTemplatePath($0, projectRoot: root) }
    }

    /// Resolves once the selected run's index and its selected call have loaded.
    func waitUntilLoaded() async {
        await indexTask?.value
        await callTask?.value
    }

    /// The selected timeline entry; a selection outside it means the first call.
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

    /// Delete one recorded run for good, then the copy of the project it kept
    /// unless another run uses it. The runtime decides that, and a later
    /// recording does the same should it not run now. `onDeleted` runs as soon
    /// as the run is gone, and not when it stays.
    func deleteRun(_ tape: TestbenchTapeSummary, onDeleted: () -> Void = {}) async {
        guard let projectRoot, recording?.isRunning != true, replay?.isRunning != true else { return }
        guard let run = TestbenchTapeDiscovery.deletableRun(tapePath: tape.path, projectRoot: projectRoot) else {
            lastError = String(localized: "This run isn't in Burin's folder for this project, so Burin didn't delete it.")
            return
        }
        // Asked again here: the list may be older than the run.
        guard StudioRunFile.load(tapePath: tape.path)?.isRunning != true else {
            refresh()
            lastError = String(localized: "This run is still going. Refresh the list once it has ended.")
            return
        }
        do {
            try FileManager.default.removeItem(at: run)
        } catch {
            lastError = error.localizedDescription
            return
        }
        onDeleted()
        if [replay?.originalTapePath, replay?.replayTapePath].contains(tape.path) { replay = nil }
        lastError = nil
        refresh()
        guard let binary = HarnVMBridge.findBurinRuntimeBinary() else { return }
        _ = await BoundedCLIProcessRunner.run(
            binaryPath: binary, arguments: ["headless", "agent", "--remove-unused-copies"],
            projectRoot: projectRoot, environment: ProcessInfo.processInfo.environment, timeoutSeconds: 300)
    }

    /// Index the selected run off the main thread.
    private func loadSelectedTape() {
        indexTask?.cancel()
        callTask?.cancel()
        loadingCallID = nil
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
            case .failure(let error):
                self.lastError = error.localizedDescription
                testbenchReplayLogger.error("Failed to index run: \(error.localizedDescription, privacy: .public)")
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
}
