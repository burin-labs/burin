//
//  RunTimelineTests.swift
//  BurinAppTests
//

import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class RunTimelineTests: XCTestCase {
    /// Agent Studio 6.6: a 2,000-call run with growing history paints its call
    /// list and first call within 300 ms, because opening it never decodes
    /// any call's stored messages.
    func testLargeRunPaintsFirstCallWithin300ms() async throws {
        let root = try makeScratchRoot()
        let run = try writeLargeRun(projectRoot: root, calls: 2_000)
        XCTAssertGreaterThanOrEqual(run.messageReferences, 1_000_000, "the run must carry about 1M stored messages")

        let store = TestbenchReplayStore()
        let started = ContinuousClock.now
        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()
        let elapsed = ContinuousClock.now - started

        let timeline = try XCTUnwrap(store.timeline)
        XCTAssertEqual(timeline.modelCalls.count, 2_000)
        XCTAssertEqual(timeline.toolCalls.count, 2_000)
        XCTAssertEqual(store.selectedCall?.summary.index, 1)
        XCTAssertEqual(store.selectedCall?.messages.count, 1)
        XCTAssertNil(store.loadedTape, "the call list must not decode the event list")
        XCTAssertLessThan(elapsed, .milliseconds(300), "first paint took \(elapsed)")

        // The last call's history is really there, and decodes when selected.
        let last = try XCTUnwrap(timeline.modelCall(index: 2_000))
        let selecting = ContinuousClock.now
        store.selectedSeq = last.seq
        XCTAssertNil(store.selectedCall, "the previous call must not stay on screen as call 2,000")
        await store.waitUntilLoaded()
        let selectElapsed = ContinuousClock.now - selecting
        XCTAssertEqual(store.selectedCall?.summary.index, 2_000)
        XCTAssertEqual(store.selectedFragments?.callID, last.id)
        XCTAssertEqual(store.selectedCall?.messages.count, run.lastCallMessages)
        XCTAssertNil(store.selectedCall?.messages.first { $0.value == nil })
        XCTAssertLessThan(selectElapsed, .milliseconds(300), "selecting call 2,000 took \(selectElapsed)")
    }

    /// A system prompt rendered from thousands of template spans: the inspector's
    /// fragments and their provenance build once, off the main thread, quickly.
    func testManySpanCallBuildsItsFragmentsOnceAndQuickly() async throws {
        let root = try makeScratchRoot()
        let spans = 4_000
        let tape = try writeAttributedRun(projectRoot: root, spans: spans)

        let store = TestbenchReplayStore()
        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()
        let call = try XCTUnwrap(store.selectedCall)
        let built = try XCTUnwrap(store.selectedFragments?.fields["system"])
        XCTAssertEqual(store.selectedFragments?.callID, call.id)
        XCTAssertEqual(built.fragments.count, spans)
        XCTAssertEqual(built.files.count, 1)
        XCTAssertEqual(built.files.first?.name.hasSuffix("/many.harn.prompt"), true)
        XCTAssertEqual(built.fragments.filter { $0.provenance.isEditable }.count, spans / 2)
        // The value's `{{ … }}` source comes from the template file on disk.
        let value = built.fragments[1].provenance.detail
        XCTAssertTrue(value.hasPrefix("Filled in from `v1`,") && value.contains("many.harn.prompt line 2"), value)

        let timeline = try RunTimeline.index(tapeAt: tape)
        let detail = try timeline.detail(of: try XCTUnwrap(timeline.modelCall(index: 1)))
        let templates = store.makeTemplateFiles()
        let started = ContinuousClock.now
        let rebuilt = RunCallFragments.build(detail, templates: templates)
        let elapsed = ContinuousClock.now - started
        XCTAssertEqual(rebuilt.fields["system"], built)
        XCTAssertLessThan(elapsed, .milliseconds(150), "building \(spans) fragments took \(elapsed)")
    }

    /// Opening the timeline straight onto a call lays out every prompt text box
    /// at the width it is given and tall enough to show all its text. A text view
    /// that resized itself while being measured once reset its container to a
    /// negative width, leaving a long system prompt blank.
    func testOpeningOntoACallShowsAllOfEveryPromptText() async throws {
        let root = try makeScratchRoot()
        _ = try writeAttributedRun(projectRoot: root, spans: 400)
        let store = TestbenchReplayStore()
        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()
        let timeline = try XCTUnwrap(store.timeline)
        XCTAssertNotNil(store.selectedFragments)

        // Built as `RunTimelineWindow.show` builds it, with the call already loaded.
        let window = NSWindow(contentViewController: NSHostingController(rootView: RunTimelineView(store: store, timeline: timeline)))
        window.setContentSize(NSSize(width: 1_100, height: 820))
        let hosting = try XCTUnwrap(window.contentView)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            hosting.layoutSubtreeIfNeeded()
        }

        let views = Self.textViews(in: hosting)
        XCTAssertFalse(views.isEmpty, "no prompt text view was laid out")
        for view in views {
            let text = view.textStorage?.string ?? ""
            let layout = try XCTUnwrap(view.layoutManager)
            let container = try XCTUnwrap(view.textContainer)
            XCTAssertGreaterThan(container.containerSize.width, 100, "\(text.prefix(12)) container \(container.containerSize)")
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            XCTAssertGreaterThan(used.height, 0, "\(text.prefix(12)) laid out nothing")
            XCTAssertGreaterThanOrEqual(view.frame.height, used.height, "\(text.prefix(12)) clipped: frame \(view.frame)")
            // The text must sit in the box SwiftUI gave it, not drawn above or below it.
            let host = try XCTUnwrap(view.superview)
            XCTAssertTrue(host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(view.frame),
                          "\(text.prefix(12)) frame \(view.frame) outside its box \(host.bounds)")
            let shown = layout.glyphRange(forBoundingRect: view.bounds, in: container)
            XCTAssertEqual(shown.length, layout.numberOfGlyphs, "\(text.prefix(12)) shows \(shown.length) of its glyphs")
        }
    }

    func testOverlappingPromptOriginsStayAmbiguousAndCannotBeStaged() async throws {
        for alternative in [0..<27, 0..<7] {
            let root = try makeScratchRoot()
            _ = try writeAttributedRun(projectRoot: root, spans: 6, alternative: alternative)
            let store = TestbenchReplayStore()
            store.configure(projectRoot: root.path)
            await store.waitUntilLoaded()
            let call = try XCTUnwrap(store.selectedCall)
            let field = try XCTUnwrap(store.selectedFragments?.fields["system"])
            XCTAssertEqual(Set(field.files.map(\.renderID)), ["r1", "r2"], "both candidate files remain available to inspect")
            XCTAssertEqual(field.fragments.map(\.run.text).joined(), call.system)
            let ambiguous = field.fragments.filter { $0.provenance.kind == .ambiguous }
            XCTAssertEqual(ambiguous.map(\.run.text).joined(), String(try XCTUnwrap(call.system).prefix(alternative.count)))
            for fragment in ambiguous {
                XCTAssertEqual(fragment.run.possibleRenderIDs, ["r1", "r2"])
                XCTAssertNil(fragment.run.renderID, "source navigation must not pick an arbitrary match")
                XCTAssertNil(fragment.run.span)
                XCTAssertFalse(fragment.provenance.isEditable)
                XCTAssertTrue(fragment.provenance.detail.contains("multiple recorded prompts"))
                store.stage(
                    RunTextFragment(run: fragment.run, provenance: fragment.provenance, staged: nil),
                    text: "An arbitrary edit", in: call
                )
            }
            XCTAssertTrue(store.changeSet.isEmpty)
            if alternative.count < 27 {
                XCTAssertTrue(field.fragments.contains { $0.provenance.isEditable }, "unique text stays editable")
            }
        }
    }

    private static func textViews(in view: NSView) -> [FragmentTextView] {
        view.subviews.flatMap { ($0 as? FragmentTextView).map { [$0] } ?? textViews(in: $0) }
    }

    /// Harn streams a run tape line by line, so a live or killed run can end
    /// mid-line. Everything before that line opens, and the run says it is incomplete.
    func testUnfinishedLastLineOpensTheRestAndMarksTheRunIncomplete() async throws {
        let root = try makeScratchRoot()
        let tape = try copyFixtureRun(to: root, as: "fixture")
        let whole = try XCTUnwrap(RunTimeline.index(tapeAt: tape))
        XCTAssertFalse(whole.isIncomplete)
        let handle = try FileHandle(forWritingTo: tape)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"record","seq":999,"phase":"user_script","kind":{"kind":"llm_c"#.utf8))
        try handle.close()

        let store = TestbenchReplayStore()
        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()
        let timeline = try XCTUnwrap(store.timeline, store.lastError ?? "no timeline")
        XCTAssertTrue(timeline.isIncomplete)
        XCTAssertEqual(timeline.entries, whole.entries)
        XCTAssertNotNil(store.selectedCall)
        // The event list skips the same unfinished line.
        let events = try TestbenchTape.load(from: tape)
        XCTAssertNil(events.records.first { $0.seq == 999 })

        // A damaged line before the end is not an unfinished write: the open fails and says where.
        var lines = try String(contentsOf: tape, encoding: .utf8).components(separatedBy: "\n")
        let callLine = try XCTUnwrap(lines.firstIndex { $0.contains(#""kind":"llm_call""#) })
        lines[callLine] = lines[callLine].replacingOccurrences(of: #""request_digest""#, with: #""request_digestX""#)
        try lines.joined(separator: "\n").write(to: tape, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try RunTimeline.index(tapeAt: tape)) { error in
            XCTAssertEqual(
                error as? RunTimelineError,
                .invalidRecord(line: callLine + 1, reason: "`kind.request_digest` is missing")
            )
        }
    }

    /// A header must say it is one and carry an integer format, or the run doesn't open.
    func testHeaderWithoutAnIntegerVersionIsRefused() async throws {
        let root = try makeScratchRoot()
        let runRoot = root.appendingPathComponent(".harn-runs/bad", isDirectory: true)
        try FileManager.default.createDirectory(at: runRoot, withIntermediateDirectories: true)
        let tape = runRoot.appendingPathComponent("run.tape")
        for header in [
            #"{"type":"header","harn_version":"0.10.181","argv":[]}"#,
            #"{"type":"header","version":"3","harn_version":"0.10.181","argv":[]}"#,
            #"{"type":"header","version":2.5,"harn_version":"0.10.181","argv":[]}"#,
            #"{"type":"record","version":3,"seq":0}"#
        ] {
            try (header + "\n").write(to: tape, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try RunTimeline.index(tapeAt: tape), header) { error in
                XCTAssertEqual(error as? TestbenchTapeError, .invalidHeader, header)
            }
            XCTAssertThrowsError(try TestbenchTape.load(from: tape), header) { error in
                XCTAssertEqual(error as? TestbenchTapeError, .invalidHeader, header)
            }
        }
    }

    /// A run Harn recorded (`Tests/Fixtures/run-tape-prompt-spans/record.harn`):
    /// one render with a bare value, an `if`, and a loop that renders twice.
    /// Only lines Harn recorded are claimed; text gets a neighbour's line or none.
    func testHarnRecordedRunMapsFragmentsOnlyToRecordedLines() async throws {
        let root = try makeScratchRoot()
        try copyFixtureRun(to: root, as: "fixture")
        let store = TestbenchReplayStore()
        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()

        let call = try XCTUnwrap(store.selectedCall)
        let system = try XCTUnwrap(call.system)
        XCTAssertTrue(system.hasPrefix("You are a fixture agent.\n"))
        XCTAssertEqual(call.summary.attribution?.system.percent, 100)
        let runs = call.sourcedRuns(field: "system", text: system)
        let render = try XCTUnwrap(call.renders.values.first { $0.templateURI.hasSuffix("system.harn.prompt") })
        XCTAssertEqual(render.spans.filter { $0.kind == "for_iteration" }.count, 2, "the loop renders twice")

        func line(of text: String) throws -> RunSourceLine {
            let run = try XCTUnwrap(runs.first { $0.text == text }, "no fragment \(text.debugDescription)")
            return render.sourceLine(of: try XCTUnwrap(run.span))
        }
        XCTAssertEqual(try line(of: "1"), .recorded(line: 7, column: 1))
        XCTAssertEqual(try line(of: "\nFollow every rule exactly.\n"), .anchored(line: 2, anchor: "the `if` around it"))
        XCTAssertEqual(try line(of: "cite files"), .anchored(line: 6, anchor: "the loop around it"))
        XCTAssertEqual(try line(of: ". "), .anchored(line: 7, anchor: "the filled-in value next to it"))
        // Harn records no line for a bare `{{ persona }}` or the text around it.
        XCTAssertEqual(try line(of: "a fixture agent"), .notRecorded)
        XCTAssertEqual(try line(of: "You are "), .notRecorded)
        XCTAssertTrue(try XCTUnwrap(runs.first { $0.text == "a fixture agent" }?.span).isInterpolated)
    }

    func testMissingStoredFileIsLabelledAsMissing() async throws {
        let root = try makeScratchRoot()
        let run = try copyFixtureRun(to: root, as: "fixture")
        let firstTimeline = try RunTimeline.index(tapeAt: run)
        let first = try XCTUnwrap(firstTimeline.modelCall(index: 1))
        let messageHash = try XCTUnwrap(storedMessageHashes(tape: run).first)
        try FileManager.default.removeItem(at: URL(fileURLWithPath: run.path + ".cas").appendingPathComponent(messageHash))

        let detail = try firstTimeline.detail(of: first)
        XCTAssertEqual(detail.messages.first, .fileMissing)
    }

    func testNewerFormatIsRefusedWithAPlainMessage() async throws {
        let root = try makeScratchRoot()
        let runRoot = root.appendingPathComponent(".harn-runs/future", isDirectory: true)
        try FileManager.default.createDirectory(at: runRoot, withIntermediateDirectories: true)
        try #"{"type":"header","version":99,"harn_version":"9.0.0","argv":[]}"#
            .write(to: runRoot.appendingPathComponent("run.tape"), atomically: true, encoding: .utf8)

        let store = TestbenchReplayStore()
        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()

        XCTAssertNil(store.timeline)
        XCTAssertEqual(store.lastError, RunTimelineError.newerFormat(99).errorDescription)
        XCTAssertTrue(store.lastError?.contains("recorded by a newer Harn") == true)
    }

    /// An attribution offset outside its text, or inside a character, is a
    /// damaged record named by its line; it never reaches a slice.
    func testAttributionOffsetsOutsideTheirTextAreRefusedNamingTheLine() async throws {
        let root = try makeScratchRoot()
        let negative = try writeInlineRun(projectRoot: root, name: "negative", system: "hello world", start: -3, end: 5)
        XCTAssertThrowsError(try RunTimeline.index(tapeAt: negative)) { error in
            guard case .invalidRecord(let line, let reason)? = error as? RunTimelineError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(line, 2)
            XCTAssertTrue(reason.contains("byte -3 to 5"), reason)
        }

        func expectDamaged(_ name: String, system: String, end: Int, words: String) throws {
            let tape = try writeInlineRun(projectRoot: root, name: name, system: system, start: 0, end: end)
            let timeline = try RunTimeline.index(tapeAt: tape)
            let call = try XCTUnwrap(timeline.modelCall(index: 1))
            XCTAssertThrowsError(try timeline.detail(of: call), name) { error in
                guard case .invalidRecord(let line, let reason)? = error as? RunTimelineError else {
                    return XCTFail("\(name): \(error)")
                }
                XCTAssertEqual(line, 2, name)
                XCTAssertTrue(reason.contains(words), "\(name): \(reason)")
            }
        }
        try expectDamaged("past-end", system: "hello", end: 99, words: "ends at byte 99 of 5")
        try expectDamaged("mid-character", system: "h\u{e9}llo", end: 2, words: "splits a character")

        // Through the store, the inspector says why instead of loading forever.
        let store = TestbenchReplayStore()
        let only = try makeScratchRoot()
        _ = try writeInlineRun(projectRoot: only, name: "past-end", system: "hello", start: 0, end: 99)
        store.configure(projectRoot: only.path)
        await store.waitUntilLoaded()
        XCTAssertNil(store.selectedCall)
        XCTAssertTrue(store.callError?.message.contains("Line 2 of this recording is damaged") == true, "\(String(describing: store.callError))")
    }

    /// The timeline shows, copies and exports a recorded call through the event
    /// inspector's redactor: a recorded key and hidden reasoning never appear.
    func testRecordedSecretsAndHiddenReasoningAreRedactedEverywhere() async throws {
        let root = try makeScratchRoot()
        // Joined at runtime so the source holds no key-shaped literal for the secret scanner.
        let secret = ["sk", "test", "0123456789", "abcdefghij"].joined(separator: "-")
        let tape = try writeInlineRun(
            projectRoot: root, name: "secret", system: "hello world", start: 0, end: 5,
            request: ["api_key": secret, "thinking": ["mode": "enabled", "budget_tokens": 1_024]],
            response: ["text": "ok", "reasoning": "the private plan", "input_tokens": 10, "output_tokens": 2]
        )
        let timeline = try RunTimeline.index(tapeAt: tape)
        let summary = try XCTUnwrap(timeline.modelCall(index: 1))
        XCTAssertEqual(summary.response.value?["reasoning"], .string("[hidden]"))
        XCTAssertEqual(summary.inputTokens, 10, "a token count is not a secret")

        let call = try timeline.detail(of: summary)
        XCTAssertEqual(call.request.value?["api_key"], .string("[redacted]"))
        XCTAssertEqual(call.effort, "thinking enabled, 1024 token budget")
        XCTAssertEqual(call.segmentsByField["system"]?.count, 1, "redaction left the system prompt, so its attribution stays")
        let shown = [
            RunTimelineExport.requestJSON(call),
            RunTimelineExport.markdown(runName: "secret", timeline: timeline),
            RunTimeline.redactedJSONL(try Data(contentsOf: tape))
        ]
        for text in shown {
            XCTAssertFalse(text.contains(secret), text)
            XCTAssertFalse(text.contains("the private plan"), text)
        }
        XCTAssertTrue(shown[2].contains("[redacted]"), shown[2])
        XCTAssertTrue(shown[2].contains("hello world"), "the copy keeps what isn't secret")
    }

    /// Each project's store opens its own timeline window.
    func testEachProjectsTimelineOpensInItsOwnWindow() async throws {
        let first = TestbenchReplayStore()
        let second = TestbenchReplayStore()
        RunTimelineWindow.show(store: first)
        RunTimelineWindow.show(store: second)
        let firstWindow = try XCTUnwrap(RunTimelineWindow.window(for: first))
        let secondWindow = try XCTUnwrap(RunTimelineWindow.window(for: second))
        XCTAssertFalse(firstWindow === secondWindow, "the second project fronted the first project's window")
        RunTimelineWindow.show(store: first)
        XCTAssertTrue(RunTimelineWindow.window(for: first) === firstWindow, "reopening must front the same window")
        firstWindow.close()
        secondWindow.close()
        XCTAssertNil(RunTimelineWindow.window(for: first))
        XCTAssertNil(RunTimelineWindow.window(for: second))
    }

    // MARK: - Fixtures

    /// One model call with an inline request and response and one system attribution.
    private func writeInlineRun(
        projectRoot: URL, name: String, system: String, start: Int, end: Int,
        request: [String: Any] = [:], response: [String: Any] = ["text": "ok"]
    ) throws -> URL {
        let runRoot = projectRoot.appendingPathComponent(".harn-runs/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: runRoot, withIntermediateDirectories: true)
        func inline(_ object: Any) throws -> [String: Any] {
            ["content_hash": "inline", "text": try XCTUnwrap(String(bytes: try JSONSerialization.data(withJSONObject: object), encoding: .utf8))]
        }
        let bytes = system.utf8.count
        let record: [String: Any] = [
            "type": "record", "seq": 0, "phase": "user_script", "virtual_time_ms": 0, "monotonic_ms": 0,
            "kind": [
                "kind": "llm_call", "request_digest": "d", "call_index": 1,
                "request": try inline(request.merging(["model": "mock", "provider": "mock", "system": system]) { $1 }),
                "response": try inline(response),
                "attribution": [
                    "segments": [["field": "system", "start": start, "end": end, "render_id": "r1"]],
                    "system_bytes": bytes, "system_attributed": bytes, "prompt_bytes": bytes, "prompt_attributed": bytes
                ]
            ]
        ]
        let lines = [
            #"{"type":"header","version":3,"harn_version":"0.10.181","argv":[]}"#,
            try XCTUnwrap(String(bytes: try JSONSerialization.data(withJSONObject: record), encoding: .utf8))
        ]
        let tape = runRoot.appendingPathComponent("run.tape")
        try (lines.joined(separator: "\n") + "\n").write(to: tape, atomically: true, encoding: .utf8)
        return tape
    }

    @discardableResult
    private func copyFixtureRun(to root: URL, as name: String) throws -> URL {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/run-tape-prompt-spans", isDirectory: true)
        let runRoot = root.appendingPathComponent(".harn-runs/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: runRoot, withIntermediateDirectories: true)
        for item in ["run.tape", "run.tape.cas"] {
            try FileManager.default.copyItem(
                at: fixture.appendingPathComponent(item), to: runRoot.appendingPathComponent(item)
            )
        }
        return runRoot.appendingPathComponent("run.tape")
    }

    /// Stored-file hashes of the first model call's messages, read from the raw record.
    private func storedMessageHashes(tape: URL) throws -> [String] {
        let text = try String(contentsOf: tape, encoding: .utf8)
        for line in text.split(separator: "\n") where line.contains(#""kind":"llm_call""#) {
            let record = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            let kind = record?["kind"] as? [String: Any]
            let messages = kind?["messages"] as? [[String: Any]] ?? []
            return messages.compactMap { $0["text"] == nil ? $0["content_hash"] as? String : nil }
        }
        return []
    }

    private struct LargeRun {
        let messageReferences: Int
        let lastCallMessages: Int
    }

    /// Call `k` sends `k / 2 + 1` stored messages, as an agent loop's history grows.
    private func writeLargeRun(projectRoot: URL, calls: Int) throws -> LargeRun {
        let runRoot = projectRoot.appendingPathComponent(".harn-runs/large", isDirectory: true)
        let cas = runRoot.appendingPathComponent("run.tape.cas", isDirectory: true)
        try FileManager.default.createDirectory(at: cas, withIntermediateDirectories: true)
        let tapeURL = runRoot.appendingPathComponent("run.tape")
        FileManager.default.createFile(atPath: tapeURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tapeURL)
        defer { try? handle.close() }

        func hash(_ n: Int) -> String { String(repeating: String(format: "%016x", n), count: 4) }
        let maxMessages = calls / 2 + 1
        for n in 0..<maxMessages {
            let role = n % 2 == 0 ? "user" : "assistant"
            try Data(#"{"role":"\#(role)","content":"message \#(n)"}"#.utf8)
                .write(to: cas.appendingPathComponent(hash(n)))
        }
        let request = #"{"content_hash":"r","text":"{\"model\":\"mock\",\"provider\":\"mock\",\"system\":\"You fix bugs.\"}"}"#
        let response = #"{"content_hash":"s","text":"{\"text\":\"ok\",\"input_tokens\":10,\"output_tokens\":2,\"model\":\"mock\"}"}"#
        let outcome = #"{"content_hash":"o","text":"{\"kind\":\"ok\",\"value\":\"done\"}"}"#

        var buffer = Data(#"{"type":"header","version":2,"harn_version":"0.10.181","argv":[]}"#.utf8 + [0x0A])
        var history = ""
        var historyCount = 0
        var references = 0
        var seq = 0
        for k in 1...calls {
            let wanted = k / 2 + 1
            while historyCount < wanted {
                history += (history.isEmpty ? "" : ",") + #"{"content_hash":"\#(hash(historyCount))","len_bytes":40}"#
                historyCount += 1
            }
            references += wanted
            buffer.append(Data((#"{"type":"record","seq":\#(seq),"phase":"user_script","virtual_time_ms":\#(seq),"monotonic_ms":\#(seq),"kind":{"kind":"llm_call","request_digest":"d","response":\#(response),"call_index":\#(k),"request":\#(request),"messages":[\#(history)]}}"#
                + "\n").utf8))
            seq += 1
            buffer.append(Data((#"{"type":"record","seq":\#(seq),"phase":"user_script","virtual_time_ms":\#(seq),"monotonic_ms":\#(seq),"kind":{"kind":"tool_call","call_id":"t\#(k)","tool":"run_tests","args_digest":"a","after_calls":\#(k),"outcome":\#(outcome),"effects":[]}}"#
                + "\n").utf8))
            seq += 1
            if buffer.count > 8 << 20 {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        try handle.write(contentsOf: buffer)
        return LargeRun(messageReferences: references, lastCallMessages: calls / 2 + 1)
    }

}

extension RunTimelineTests {
    /// Call 1 of a Burin run is the task classifier. An edit there doesn't change
    /// the agent's work, so the run opens on the agent's first call instead.
    func testRunOpensOnTheAgentsFirstCallNotBurinsRoutingStep() async throws {
        let root = try makeScratchRoot()
        let runRoot = root.appendingPathComponent(".harn-runs/routing", isDirectory: true)
        let cas = runRoot.appendingPathComponent("run.tape.cas", isDirectory: true)
        try FileManager.default.createDirectory(at: cas, withIntermediateDirectories: true)
        try Data(#"{"model":"mock","system":"Classify the task.","mock_scope":"burin.classify.task_intent"}"#.utf8)
            .write(to: cas.appendingPathComponent("classifier"))
        let agentRequest = #"{"content_hash":"inline","text":"{\"model\":\"mock\",\"mock_scope\":\"agent.main\"}"}"#
        let response = #"{"content_hash":"inline","text":"{\"text\":\"ok\"}"}"#
        func call(_ seq: Int, _ request: String) -> String {
            #"{"type":"record","seq":\#(seq),"phase":"user_script","virtual_time_ms":0,"monotonic_ms":0,"kind":{"kind":"llm_call","request_digest":"d","call_index":\#(seq),"request":\#(request),"response":\#(response)}}"#
        }
        let lines = [
            #"{"type":"header","version":8,"harn_version":"0.10.192","argv":[]}"#,
            call(1, #"{"content_hash":"classifier","len_bytes":1}"#),
            call(2, agentRequest)
        ]
        try (lines.joined(separator: "\n") + "\n").write(
            to: runRoot.appendingPathComponent("run.tape"), atomically: true, encoding: .utf8
        )

        let store = TestbenchReplayStore()
        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()
        let timeline = try XCTUnwrap(store.timeline, store.lastError ?? "no timeline")
        XCTAssertEqual(timeline.modelCalls.map(\.role), ["burin.classify.task_intent", "agent.main"])
        XCTAssertEqual(timeline.modelCalls.map(\.isAgentTurn), [false, true])
        XCTAssertEqual(store.selectedCall?.summary.index, 2)
    }

    func testFormatNineCommandEvidencePreservesTheTimelineAndEventList() throws {
        let root = try makeScratchRoot()
        let tape = root.appendingPathComponent("format-nine.tape")
        let response = #"{"content_hash":"r","text":"{\"text\":\"done\"}"}"#
        let outcome = #"{"content_hash":"o","text":"{\"kind\":\"ok\",\"value\":\"done\"}"}"#
        let lines = [
            #"{"type":"header","version":9,"harn_version":"0.10.192","argv":[]}"#,
            #"{"type":"record","seq":0,"phase":"user_script","virtual_time_ms":0,"monotonic_ms":0,"kind":{"kind":"llm_call","call_index":1,"request_digest":"d","response":\#(response)}}"#,
            #"{"type":"record","seq":1,"phase":"user_script","virtual_time_ms":0,"monotonic_ms":0,"kind":{"kind":"tool_call","call_id":"file","tool":"mark","args_digest":"a","after_calls":1,"outcome":\#(outcome),"effects":[{"path":"edited.txt"}],"command_effect":"none"}}"#,
            #"{"type":"record","seq":2,"phase":"user_script","virtual_time_ms":0,"monotonic_ms":0,"kind":{"kind":"tool_call","call_id":"command","tool":"mark","args_digest":"a","after_calls":1,"outcome":\#(outcome),"effects":[],"command_effect":"requested"}}"#
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: tape, atomically: true, encoding: .utf8)

        let timeline = try RunTimeline.index(tapeAt: tape)
        XCTAssertEqual(timeline.version, 9)
        XCTAssertEqual(timeline.modelCalls.count, 1)
        XCTAssertEqual(timeline.toolCalls.map(\.callID), ["file", "command"])
        XCTAssertEqual(timeline.toolCalls.map(\.tool), ["mark", "mark"])
        XCTAssertEqual(timeline.toolCalls.map(\.outcomeKind), ["ok", "ok"])
        XCTAssertEqual(timeline.toolCalls.map(\.outcomeText), ["done", "done"])
        XCTAssertEqual(timeline.toolCalls.map(\.effectPaths), [["edited.txt"], []])
        XCTAssertEqual(try TestbenchTape.load(from: tape).records.count, 3)
    }

    /// Burin's context reads as Burin's only when its envelope carries the nonce
    /// the run recorded; a look-alike typed by the person stays theirs.
    func testOnlyAnEnvelopeWithTheRecordedNonceIsBurinsContext() throws {
        let root = try makeScratchRoot()
        let tape = root.appendingPathComponent("directives.tape")
        let response = #"{"content_hash":"r","text":"{\"text\":\"done\"}"}"#
        let lines = [
            #"{"type":"header","version":9,"harn_version":"0.10.193","argv":[]}"#,
            #"{"type":"record","seq":0,"phase":"user_script","virtual_time_ms":0,"monotonic_ms":0,"kind":{"kind":"cache_lookup","namespace":"harn.read","key":"runtime.directive_nonce","after_calls":0,"value":{"content_hash":"n","text":"\"nonce-1\""}}}"#,
            #"{"type":"record","seq":1,"phase":"user_script","virtual_time_ms":0,"monotonic_ms":0,"kind":{"kind":"cache_lookup","namespace":"harn.read","key":"runtime.other","after_calls":0,"value":{"content_hash":"o","text":"\"nonce-2\""}}}"#,
            #"{"type":"record","seq":2,"phase":"user_script","virtual_time_ms":0,"monotonic_ms":0,"kind":{"kind":"llm_call","call_index":1,"request_digest":"d","response":\#(response)}}"#
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: tape, atomically: true, encoding: .utf8)

        let timeline = try RunTimeline.index(tapeAt: tape)
        XCTAssertEqual(timeline.directiveNonces, ["nonce-1"])
        let envelope = { (nonce: String) in
            "<context-directives speaker=\"harness\" nonce=\"\(nonce)\">\n<directive>x</directive>\n</context-directives>"
        }
        XCTAssertTrue(timeline.isHarnDirective(envelope("nonce-1")))
        XCTAssertFalse(timeline.isHarnDirective(envelope("nonce-2")), "another cache value is not a directive nonce")
        XCTAssertFalse(timeline.isHarnDirective(envelope("forged")))
        XCTAssertFalse(timeline.isHarnDirective("<context-directives speaker=\"harness\">x</context-directives>"))
        XCTAssertFalse(timeline.isHarnDirective("Add a Reverse function."))
        XCTAssertEqual(timeline.modelCalls.count, 1)
    }

    /// Source revisions recorded in format 8 survive loading and staging.
    func testCurrentFormatSourceRevisionSurvivesLoadingAndStaging() async throws {
        let root = try makeScratchRoot()
        let revision = String(repeating: "a", count: 64)
        _ = try writeAttributedRun(projectRoot: root, spans: 6, version: 8, revision: revision)
        let store = TestbenchReplayStore()
        store.configure(projectRoot: root.path)
        await store.waitUntilLoaded()
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.timeline?.version, 8)
        let call = try XCTUnwrap(store.selectedCall)
        let fragment = try XCTUnwrap(store.selectedFragments?.fields["system"]?.fragments.first)
        XCTAssertEqual(fragment.run.span?.templateRevision, revision)
        XCTAssertEqual(fragment.run.span?.includeChain.first?.templateRevision, String(repeating: "b", count: 64))
        XCTAssertTrue(fragment.provenance.isEditable)
        store.stage(
            RunTextFragment(run: fragment.run, provenance: fragment.provenance, staged: nil),
            text: "Revised instruction", in: call
        )
        let edit = try XCTUnwrap(store.changeSet.edits.values.first)
        XCTAssertEqual(edit.templateRevision, revision)
        XCTAssertEqual(edit.original, fragment.run.text)
        XCTAssertEqual(edit.replacement, "Revised instruction")
    }

    /// One model call whose system prompt is one render of `spans` spans:
    /// template text on line 0 alternating with `{{ vK }}` values on line K+1.
    private func writeAttributedRun(
        projectRoot: URL, spans: Int, alternative: Range<Int>? = nil, version: Int = 3, revision: String? = nil
    ) throws -> URL {
        let runRoot = projectRoot.appendingPathComponent(".harn-runs/many", isDirectory: true)
        let cas = runRoot.appendingPathComponent("run.tape.cas", isDirectory: true)
        try FileManager.default.createDirectory(at: cas, withIntermediateDirectories: true)
        let template = projectRoot.appendingPathComponent("many.harn.prompt")

        var system = ""
        var spanList: [[String: Any]] = []
        var templateLines = ["intro"]
        for k in 0..<spans {
            let isValue = k % 2 == 1
            let piece = isValue ? "v\(k)" : "word \(k) "
            let start = system.utf8.count
            system += piece
            spanList.append([
                "output_start": start, "output_end": system.utf8.count, "template_uri": template.path,
                "template_line": isValue ? templateLines.count + 1 : 0, "template_col": isValue ? 1 : 0,
                "kind": isValue ? "expr" : "text"
            ])
            if let revision {
                spanList[k]["template_revision"] = revision
                spanList[k]["parent_span"] = [
                    "template_uri": projectRoot.appendingPathComponent("parent.harn.prompt").path,
                    "template_line": 3, "template_revision": String(repeating: "b", count: 64)
                ]
            }
            if isValue { templateLines.append("{{ v\(k) }} tail") }
        }
        try templateLines.joined(separator: "\n").write(to: template, atomically: true, encoding: .utf8)
        func store(_ name: String, _ object: Any) throws {
            try JSONSerialization.data(withJSONObject: object).write(to: cas.appendingPathComponent(name))
        }
        try store("spans", spanList)
        try store("request", ["model": "mock", "provider": "mock", "system": system])
        let bytes = system.utf8.count

        var lines = [
            #"{"type":"header","version":\#(version),"harn_version":"0.10.182","argv":[]}"#,
            #"{"type":"record","seq":0,"phase":"user_script","virtual_time_ms":0,"monotonic_ms":0,"kind":{"kind":"prompt_render","render_id":"r1","template_uri":"\#(template.path)","rendered":{"text":"\"\""},"spans":{"content_hash":"spans","len_bytes":1}}}"#,
            #"{"type":"record","seq":1,"phase":"user_script","virtual_time_ms":1,"monotonic_ms":1,"kind":{"kind":"llm_call","request_digest":"d","response":{"text":"{\"text\":\"ok\"}"},"call_index":1,"request":{"content_hash":"request","len_bytes":1},"attribution":{"segments":[{"field":"system","start":0,"end":\#(bytes),"render_id":"r1"}],"system_bytes":\#(bytes),"system_attributed":\#(bytes),"prompt_bytes":\#(bytes),"prompt_attributed":\#(bytes)}}}"#
        ]
        if let alternative {
            var render = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
            var renderKind = try XCTUnwrap(render["kind"] as? [String: Any])
            renderKind["render_id"] = "r2"
            renderKind["template_uri"] = projectRoot.appendingPathComponent("other.harn.prompt").path
            renderKind["spans"] = ["text": "[]"]
            render["kind"] = renderKind
            render["seq"] = 2
            lines.insert(try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: render), encoding: .utf8)), at: 2)
            var call = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[3].utf8)) as? [String: Any])
            var kind = try XCTUnwrap(call["kind"] as? [String: Any])
            var attribution = try XCTUnwrap(kind["attribution"] as? [String: Any])
            var segments = try XCTUnwrap(attribution["segments"] as? [[String: Any]])
            segments.append(["field": "system", "start": alternative.lowerBound, "end": alternative.upperBound, "render_id": "r2"])
            attribution["segments"] = segments
            kind["attribution"] = attribution
            call["kind"] = kind
            call["seq"] = 3
            lines[3] = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: call), encoding: .utf8))
        }
        let tape = runRoot.appendingPathComponent("run.tape")
        try (lines.joined(separator: "\n") + "\n").write(to: tape, atomically: true, encoding: .utf8)
        return tape
    }

    private func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-run-timeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
