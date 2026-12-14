@testable import BurinApp
import BurinCompanionKit
import XCTest

final class VoiceDictationDraftComposerTests: XCTestCase {
    func testComposeUsesTranscriptWhenBaseDraftIsEmpty() {
        let draft = VoiceDictationDraftComposer.compose(
            baseDraft: "  ",
            transcript: "  Run the tests  "
        )

        XCTAssertEqual(draft, "Run the tests")
    }

    func testComposeAppendsTranscriptToExistingDraft() {
        let draft = VoiceDictationDraftComposer.compose(
            baseDraft: "Review this diff",
            transcript: "and look for flaky tests"
        )

        XCTAssertEqual(draft, "Review this diff\nand look for flaky tests")
    }

    func testComposeDoesNotInsertExtraNewlineWhenBaseAlreadyEndsWithNewline() {
        let draft = VoiceDictationDraftComposer.compose(
            baseDraft: "Review this diff\n",
            transcript: "and look for flaky tests"
        )

        XCTAssertEqual(draft, "Review this diff\nand look for flaky tests")
    }
}

final class DictationTranscriptTests: XCTestCase {
    func testVolatileTranscriptReplacesEarlierVolatileForSameRange() {
        var accumulator = DictationTranscript()

        accumulator.update(with: transcript("run", start: 0, duration: 1, final: false))
        accumulator.update(with: transcript("run tests", start: 0.02, duration: 1.4, final: false))

        XCTAssertEqual(accumulator.text, "run tests")
    }

    func testFinalTranscriptReplacesOverlappingVolatileText() {
        var accumulator = DictationTranscript()

        accumulator.update(with: transcript("run the", start: 0, duration: 1, final: false))
        accumulator.update(with: transcript("run the tests", start: 0, duration: 1.6, final: true))

        XCTAssertEqual(accumulator.text, "run the tests")
    }

    func testRevisedFinalTranscriptReplacesEarlierFinalForSameRange() {
        var accumulator = DictationTranscript()

        accumulator.update(with: transcript("run the", start: 0, duration: 1, final: true))
        accumulator.update(with: transcript("run the tests", start: 0, duration: 1.6, final: true))

        XCTAssertEqual(accumulator.text, "run the tests")
    }

    func testFinalTranscriptSegmentsRemainInSpokenOrder() {
        var accumulator = DictationTranscript()

        accumulator.update(with: transcript("then summarize", start: 2, duration: 1, final: true))
        accumulator.update(with: transcript("run tests", start: 0, duration: 1, final: true))

        XCTAssertEqual(accumulator.text, "run tests then summarize")
    }

    func testEmptyTranscriptIsIgnored() {
        var accumulator = DictationTranscript()

        accumulator.update(with: transcript("run tests", start: 0, duration: 1, final: true))
        accumulator.update(with: transcript("  ", start: 1, duration: 1, final: true))

        XCTAssertEqual(accumulator.text, "run tests")
    }
}

private func transcript(
    _ text: String,
    start: Double,
    duration: Double,
    final: Bool
) -> DictationTranscript.Segment {
    DictationTranscript.Segment(
        text: text,
        startSeconds: start,
        durationSeconds: duration,
        isFinal: final
    )
}

final class VoiceDictationServiceLifecycleTests: XCTestCase {
    @MainActor
    func testDiscardStopIgnoresLateTranscriptEvents() async {
        let backendState = ManualVoiceDictationBackendState()
        let service = VoiceDictationService(
            backend: ManualVoiceDictationBackend(state: backendState)
        )

        service.refreshAvailability()
        await waitForCondition { service.availability == .available }

        service.start(existingDraft: "Review this diff")
        await backendState.waitForStart()
        await waitForCondition { service.state == .listening }

        await backendState.emit(
            .transcript(transcript("run the tests", start: 0, duration: 1, final: false))
        )
        await waitForCondition { service.composedDraft == "Review this diff\nrun the tests" }

        service.stop(discardTranscript: true)
        await backendState.emit(
            .transcript(transcript("late words", start: 1, duration: 1, final: true))
        )
        await waitForCondition { service.composedDraft == nil }
    }

    @MainActor
    func testTerminalEventsReleaseTheMicrophone() async {
        for terminal in [VoiceDictationEvent.failed("Dictation transcript failed."), .finished] {
            let backendState = ManualVoiceDictationBackendState()
            let service = VoiceDictationService(
                backend: ManualVoiceDictationBackend(state: backendState)
            )
            service.refreshAvailability()
            await waitForCondition { service.availability == .available }
            service.start(existingDraft: "")
            await backendState.waitForStart()
            await waitForCondition { service.state == .listening }

            await backendState.emit(terminal)

            var stopCount = 0
            for _ in 0..<100 where stopCount == 0 {
                stopCount = await backendState.stopCount
                await Task.yield()
            }
            XCTAssertEqual(stopCount, 1, "\(terminal) left the microphone session running.")
        }
    }

    @MainActor
    private func waitForCondition(
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<100 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for voice dictation condition.", file: file, line: line)
    }
}

private struct ManualVoiceDictationBackend: VoiceDictationBackend {
    let state: ManualVoiceDictationBackendState

    func availability() async -> VoiceDictationAvailability {
        .available
    }

    func start(
        onEvent: @escaping @Sendable (VoiceDictationEvent) -> Void
    ) async throws -> VoiceDictationSession {
        await state.start(onEvent: onEvent)
    }
}

private struct ManualVoiceDictationSession: VoiceDictationSession {
    let state: ManualVoiceDictationBackendState

    func stop() async {
        await state.stop()
    }
}

private actor ManualVoiceDictationBackendState {
    private var onEvent: (@Sendable (VoiceDictationEvent) -> Void)?
    private(set) var stopCount = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func start(
        onEvent: @escaping @Sendable (VoiceDictationEvent) -> Void
    ) -> VoiceDictationSession {
        self.onEvent = onEvent
        for waiter in startWaiters {
            waiter.resume()
        }
        startWaiters.removeAll()
        return ManualVoiceDictationSession(state: self)
    }

    func waitForStart() async {
        if onEvent != nil { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func emit(_ event: VoiceDictationEvent) {
        onEvent?(event)
    }

    func stop() {
        stopCount += 1
        onEvent?(.finished)
    }
}

#if canImport(Speech) && canImport(AVFAudio) && compiler(>=6.3)
@preconcurrency import Speech

final class SpeechAnalyzerTranscriptionRunTests: XCTestCase {
    /// `SpeechAnalyzer.start` returns while analysis is still running. The
    /// service treats `.finished` as the end of the session, so reporting it
    /// on that return stopped every dictation as soon as it began.
    func testFinishedArrivesOnlyAfterTheAnalysisEnds() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("SpeechAnalyzer needs macOS 26.")
        }
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(
                  equivalentTo: Locale(identifier: "en_US")
              ) else {
            throw XCTSkip("On-device speech transcription is unavailable here.")
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.prepareToAnalyze(
            in: await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        )
        let input = AsyncStream.makeStream(of: AnalyzerInput.self)
        let finishedCount = FinishedEventCounter()

        let run = try await SpeechAnalyzerTranscriptionRun(
            analyzer: analyzer,
            transcriber: transcriber,
            inputSequence: input.stream,
            onEvent: { event in
                if case .finished = event { finishedCount.increment() }
            }
        )
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(finishedCount.value, 0, "Reported finished while the microphone input was still open.")

        input.continuation.finish()
        await run.finish()
        XCTAssertEqual(finishedCount.value, 1)
    }
}

private final class FinishedEventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }
}
#endif
