import AcceptanceSupport
import AppKit
import BurinCore
import Foundation
import SwiftUI
import XCTest
@testable import BurinApp

/// Hosts each Agent Studio state offscreen at the sidebar's default and
/// narrowest widths and the timeline window's default and a narrow width.
/// Before, the Replay tab asked for more width than the sidebar has (a
/// fixed 200pt mode picker beside the title), so its labels were squeezed
/// into ellipses, and the compare split answers into columns too narrow to
/// read. Each state must fit the width it is given.
///
/// Set `BURIN_STUDIO_SNAPSHOT_DIR` to keep a PNG of every state. With
/// `BURIN_STUDIO_SNAPSHOT_PROJECT`, `BURIN_STUDIO_SNAPSHOT_RUN` (a recorded run
/// directory of that project) and `BURIN_STUDIO_SNAPSHOT_REPLAY` (a replay of
/// it), the states show those runs instead of the fixture.
@MainActor
final class StudioLayoutTests: XCTestCase {
    private static let sidebarWidths: [CGFloat] = [240, 160]
    private static let windowWidths: [CGFloat] = [1_100, 640]
    private static let height: CGFloat = 820

    func testEveryStudioStateFitsTheWidthItIsGiven() async throws {
        let env = ProcessInfo.processInfo.environment
        let output = env["BURIN_STUDIO_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        let runs = try studioRuns(env)

        let empty = TestbenchReplayStore()
        empty.configure(projectRoot: try scratchRoot().path)
        await empty.waitUntilLoaded()
        let fileSystem = FileSystemModel()
        try check("sidebar-record", widths: Self.sidebarWidths, output: output) {
            TestbenchReplaySidebarView(store: empty, fileSystem: fileSystem)
        }

        let store = TestbenchReplayStore()
        store.configure(projectRoot: runs.project.path)
        store.selectedTapePath = runs.original.appendingPathComponent("run.tape").path
        await store.waitUntilLoaded()
        let timeline = try XCTUnwrap(store.timeline)
        try check("sidebar-runs", widths: Self.sidebarWidths, output: output) {
            TestbenchReplaySidebarView(store: store, fileSystem: fileSystem)
        }
        try check("window-run", widths: Self.windowWidths, output: output) {
            RunTimelineView(store: store, timeline: timeline)
        }

        // A check that already passed on the untouched project adds a warning line; it still fits.
        let warned = try runWithCheckPassedBefore(runs.original)
        let warnedStore = TestbenchReplayStore()
        // Its only run is selected on load, under the path the store lists it by.
        warnedStore.configure(projectRoot: warned.project.path)
        await warnedStore.waitUntilLoaded()
        XCTAssertEqual(warnedStore.studioResult?.checkPassedBefore, true)
        XCTAssertEqual(warnedStore.tapes.map(\.path), [warnedStore.selectedTapePath ?? ""], "the run is the one selected")
        let warnedTimeline = try XCTUnwrap(warnedStore.timeline)
        try check("sidebar-passed-before", widths: Self.sidebarWidths, output: output) {
            TestbenchReplaySidebarView(store: warnedStore, fileSystem: fileSystem)
        }
        try check("window-passed-before", widths: Self.windowWidths, output: output) {
            RunTimelineView(store: warnedStore, timeline: warnedTimeline)
        }

        try await stageFirstEdit(store, timeline: timeline)
        XCTAssertFalse(store.changeSet.isEmpty, "the run has editable prompt text")
        // The test bundle ships no runtime, which alone disables Replay with edits;
        // stand one in, as the app bundle has, so the shot shows the button a user sees.
        setenv(HarnVMBridge.burinRuntimeOverrideEnv, "/usr/bin/true", 1)
        defer { unsetenv(HarnVMBridge.burinRuntimeOverrideEnv) }
        if store.studioRun?.hasWorkspaceSeed == true {
            XCTAssertNil(store.replayUnavailableReason, "Replay with edits is enabled once an edit is staged")
        }
        try check("window-edited", widths: Self.windowWidths, output: output) {
            RunTimelineView(store: store, timeline: timeline)
        }

        let originalTape = runs.original.appendingPathComponent("run.tape").path
        let replayTape = runs.replay.appendingPathComponent("run.tape").path
        store.replay = StudioReplay(originalTapePath: originalTape, replayTapePath: replayTape, edits: store.changeSet,
                                    expectedFirstLiveCall: 2, phase: .running(callsSoFar: 3))
        try check("window-replaying", widths: Self.windowWidths, output: output) {
            RunTimelineView(store: store, timeline: timeline)
        }

        let replayTimeline = try RunTimeline.index(tapeAt: URL(fileURLWithPath: replayTape))
        let result = try StudioRunResult.load(tapePath: replayTape) ?? StudioRunResult.decode(Data("""
        {"schema":"burin.studio_result.v1","branch":{"live_after_calls":0,"served_calls":0,"served_tool_calls":0,
          "applied_file_effects":0,"served_reads":0,"live_calls":1,"external_state_writes":[],"divergence":null}}
        """.utf8))
        let outcome = StudioReplayOutcome.finished(liveAfterCalls: result.branch?.servedCalls ?? 0)
        store.replay?.result = result
        store.replay?.phase = .finished(outcome)
        store.replay?.comparison = .build(original: timeline, replay: replayTimeline,
                                          originalResult: StudioRunResult.load(tapePath: originalTape),
                                          result: result, outcome: outcome)
        try check("window-compare", widths: Self.windowWidths, output: output) {
            RunTimelineView(store: store, timeline: timeline)
        }

        // A failed replay has nothing to keep or open: its panel offers only Close.
        store.replay?.phase = .finished(.failed(String(localized: "This recording is from an older version; record it again to replay it.")))
        store.replay?.comparison = nil
        try check("window-failed", widths: Self.windowWidths, output: output) {
            RunTimelineView(store: store, timeline: timeline)
        }
    }

    // MARK: Hosting

    private func check<Content: View>(
        _ name: String, widths: [CGFloat], output: URL?, @ViewBuilder content: () -> Content
    ) throws {
        for width in widths {
            let root = content()
                .frame(width: width, height: Self.height)
                .background(Color(nsColor: .windowBackgroundColor))
            let controller = NSHostingController(rootView: content())
            // The content's own answer to "this wide": wider means it can't fit and gets squeezed or clipped.
            let needed = controller.sizeThatFits(in: CGSize(width: width, height: Self.height))
            XCTAssertLessThanOrEqual(needed.width, width + 0.5, "\(name) needs \(needed.width)pt of \(width)pt")
            guard let output else { continue }
            let hosting = NSHostingView(rootView: root)
            hosting.frame = CGRect(x: 0, y: 0, width: width, height: Self.height)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            TestWait.steady("the layout of \(name)", turns: 30) {
                hosting.layoutSubtreeIfNeeded()
                return hosting.fittingSize
            }
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: output.appendingPathComponent("\(name)-\(Int(width)).png"))
        }
    }

    // MARK: Runs

    private struct Runs {
        let project: URL
        let original: URL
        let replay: URL
    }

    /// The runs named by the environment, or the fixture run as both.
    private func studioRuns(_ env: [String: String]) throws -> Runs {
        if let project = env["BURIN_STUDIO_SNAPSHOT_PROJECT"], let run = env["BURIN_STUDIO_SNAPSHOT_RUN"],
           let replay = env["BURIN_STUDIO_SNAPSHOT_REPLAY"] {
            return Runs(project: URL(fileURLWithPath: project, isDirectory: true),
                        original: URL(fileURLWithPath: run, isDirectory: true),
                        replay: URL(fileURLWithPath: replay, isDirectory: true))
        }
        let root = try scratchRoot()
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/run-tape-prompt-spans", isDirectory: true)
        let run = TestbenchTapeDiscovery.folder(projectRoot: root.path).appendingPathComponent("fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        for item in ["run.tape", "run.tape.cas"] {
            try FileManager.default.copyItem(at: fixture.appendingPathComponent(item), to: run.appendingPathComponent(item))
        }
        return Runs(project: root, original: run, replay: run)
    }

    /// A copy of `original` whose result says its check passed before the agent worked.
    private func runWithCheckPassedBefore(_ original: URL) throws -> (project: URL, run: URL) {
        let root = try scratchRoot()
        let run = TestbenchTapeDiscovery.folder(projectRoot: root.path).appendingPathComponent("passed-before", isDirectory: true)
        try FileManager.default.createDirectory(at: run.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: original, to: run)
        let resultURL = run.appendingPathComponent("studio-result.json")
        let recorded = (try? Data(contentsOf: resultURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        var result = recorded ?? [
            "schema": "burin.studio_result.v1", "branch": NSNull(), "unchecked": NSNull(), "wall_ms": 1, "cost_usd": NSNull()
        ]
        let check: [String: Any] = ["command": "go test ./...", "status": "passed", "exit_code": 0, "check_ms": 9, "output_tail": "ok"]
        result["check_before"] = check
        if result["check"] == nil || result["check"] is NSNull { result["check"] = check }
        try JSONSerialization.data(withJSONObject: result).write(to: resultURL)
        return (root, run)
    }

    private func scratchRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("studio-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// Stage an edit to the first editable prompt text, as a click in the inspector would.
    private func stageFirstEdit(_ store: TestbenchReplayStore, timeline: RunTimeline) async throws {
        for summary in timeline.modelCalls {
            store.selectedSeq = summary.seq
            await store.waitUntilLoaded()
            guard let call = store.selectedCall, let fragments = store.selectedFragments else { continue }
            for field in fragments.fields.values {
                if let fragment = field.fragments.first(where: { $0.provenance.isEditable && !$0.run.text.isEmpty }) {
                    store.stage(RunTextFragment(run: fragment.run, provenance: fragment.provenance, staged: nil),
                                text: fragment.run.text + " Keep answers short.", in: call)
                    store.changeSetGeneration += 1
                    return
                }
            }
        }
    }
}
