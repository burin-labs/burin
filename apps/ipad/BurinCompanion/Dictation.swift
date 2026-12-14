@preconcurrency import AVFAudio
import BurinCompanionKit
import CoreMedia
import Observation
import OSLog
@preconcurrency import Speech
import SwiftUI

private let dictationLogger = Logger(subsystem: "com.burinlabs.companion", category: "Dictation")

/// On-device dictation shared by every text field in the app. One field
/// listens at a time; that field's text is the text it held when dictation
/// started plus the live transcript. Mirrors the IDE's SpeechAnalyzer backend
/// (`Sources/BurinApp/Services/Speech`), which the iPad target cannot link.
@MainActor
@Observable
final class Dictation {
    enum Availability: Equatable {
        case checking, available, unavailable
    }

    struct Failure: Equatable {
        let field: String
        let message: String
    }

    private(set) var availability: Availability = .checking
    /// The field receiving dictated text, or nil when nothing is listening.
    private(set) var activeField: String?
    /// True until the microphone is live (permission prompt, model download).
    private(set) var isPreparing = false
    /// The active field's text with the transcript so far.
    private(set) var composedText: String?
    private(set) var failure: Failure?

    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var session: (any DictationSession)?
    @ObservationIgnored private var baseText = ""
    @ObservationIgnored private var transcript = DictationTranscript()

    func refreshAvailability() {
        Task {
            availability = await SpeechDictationSession.isAvailable() ? .available : .unavailable
        }
    }

    /// Starts dictating into `field`, or stops if that field is already listening.
    func toggle(field: String, text: String) {
        if activeField == field {
            stop()
        } else {
            start(field: field, text: text)
        }
    }

    /// Stops listening and keeps what the recognizer finalizes.
    func stop() {
        guard let session else {
            // Still preparing: nothing has been heard yet.
            if activeField != nil { end() }
            return
        }
        Task { await session.stop() }
    }

    /// Stops listening into `field` and drops anything still in flight, for
    /// when the field was just sent or cleared.
    func cancel(field: String) {
        guard activeField == field else { return }
        let session = session
        end()
        Task { await session?.stop() }
    }

    func dismissFailure() {
        failure = nil
    }

    private func start(field: String, text: String) {
        if let activeField { cancel(field: activeField) }
        guard availability == .available else { return }
        let id = UUID()
        sessionID = id
        activeField = field
        isPreparing = true
        baseText = text
        transcript = DictationTranscript()
        composedText = text
        failure = nil

        Task {
            let started: any DictationSession
            do {
                started = try await SpeechDictationSession.start()
            } catch {
                guard sessionID == id else { return }
                fail(field: field, message: (error as? DictationError)?.message ?? "Dictation could not start.")
                return
            }
            guard sessionID == id else {
                await started.stop()
                return
            }
            session = started
            isPreparing = false
            for await event in started.events {
                guard sessionID == id else { continue }
                switch event {
                case .transcript(let segment):
                    transcript.update(with: segment)
                    composedText = Self.join(baseText, transcript.text)
                case .failed(let message):
                    fail(field: field, message: message)
                }
            }
            if sessionID == id { end() }
        }
    }

    private func fail(field: String, message: String) {
        end()
        failure = Failure(field: field, message: message)
        refreshAvailability()
    }

    private func end() {
        sessionID = nil
        session = nil
        activeField = nil
        isPreparing = false
        composedText = nil
    }

    /// Appends spoken text to `head`, separated by one space.
    static func join(_ head: String, _ spoken: String) -> String {
        let tail = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tail.isEmpty else { return head }
        guard let last = head.last else { return tail }
        return last.isWhitespace ? head + tail : head + " " + tail
    }
}

/// A microphone button that dictates into `text`. Hidden when on-device
/// speech is unavailable or microphone access was denied.
struct DictationButton: View {
    @Environment(Dictation.self) private var dictation
    let field: String
    @Binding var text: String

    var body: some View {
        if dictation.availability == .available {
            let isActive = dictation.activeField == field
            HeaderIconButton(
                symbol: isActive ? (dictation.isPreparing ? "ellipsis" : "mic.fill") : "mic",
                label: isActive ? "Stop dictation" : "Dictate",
                isSelected: isActive
            ) {
                dictation.toggle(field: field, text: text)
            }
            .symbolEffect(.pulse, isActive: isActive && !dictation.isPreparing)
            .onChange(of: dictation.composedText) { _, composed in
                if dictation.activeField == field, let composed { text = composed }
            }
            .onDisappear { dictation.cancel(field: field) }
            .alert(
                "Dictation",
                isPresented: Binding(
                    get: { dictation.failure?.field == field },
                    set: { if !$0 { dictation.dismissFailure() } }
                ),
                presenting: dictation.failure
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { failure in
                Text(failure.message)
            }
        }
    }
}

private enum DictationEvent: Sendable {
    case transcript(DictationTranscript.Segment)
    case failed(String)
}

private enum DictationError: Error {
    case unsupported
    case microphoneDenied
    case speechAssetsUnavailable
    case noInput
    case startFailed

    var message: String {
        switch self {
        case .unsupported, .speechAssetsUnavailable:
            return "On-device dictation is not available for this language."
        case .microphoneDenied:
            return "Allow microphone access for Burin in Settings to dictate."
        case .noInput:
            return "No microphone is available."
        case .startFailed:
            return "The microphone could not start."
        }
    }
}

private protocol DictationSession: Sendable {
    /// Transcript events; the stream ends when the session has stopped.
    var events: AsyncStream<DictationEvent> { get }
    func stop() async
}

/// One microphone capture feeding SpeechAnalyzer until `stop()`.
private final class SpeechDictationSession: DictationSession, @unchecked Sendable {
    let events: AsyncStream<DictationEvent>
    private let eventContinuation: AsyncStream<DictationEvent>.Continuation
    private let audioEngine = AVAudioEngine()
    private let lock = NSLock()
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var stopped = false

    private init() {
        (events, eventContinuation) = AsyncStream.makeStream(of: DictationEvent.self)
    }

    static func isAvailable() async -> Bool {
        guard SpeechTranscriber.isAvailable,
              AVAudioApplication.shared.recordPermission != .denied,
              let locale = await supportedLocale() else {
            return false
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        return await AssetInventory.status(forModules: [transcriber]) != .unsupported
    }

    static func start() async throws -> SpeechDictationSession {
        guard SpeechTranscriber.isAvailable else { throw DictationError.unsupported }
        guard await AVAudioApplication.requestRecordPermission() else { throw DictationError.microphoneDenied }
        guard let locale = await supportedLocale() else { throw DictationError.unsupported }
        let session = SpeechDictationSession()
        do {
            try await session.begin(locale: locale)
        } catch {
            await session.stop()
            throw error
        }
        return session
    }

    private static func supportedLocale() async -> Locale? {
        if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.autoupdatingCurrent) {
            return locale
        }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US"))
    }

    private func begin(locale: Locale) async throws {
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        try await Self.ensureAssets(for: [transcriber])

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            dictationLogger.error("Audio session failed: \(error.localizedDescription, privacy: .public)")
            throw DictationError.startFailed
        }

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw DictationError.noInput
        }
        let modules: [any SpeechModule] = [transcriber]
        let analysisFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: modules,
            considering: inputFormat
        ) ?? inputFormat
        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
        )
        try await analyzer.prepareToAnalyze(in: analysisFormat)

        let input = AsyncStream.makeStream(of: AnalyzerInput.self)
        inputContinuation = input.continuation
        self.analyzer = analyzer

        resultsTask = Task { [transcriber, eventContinuation, weak self] in
            do {
                for try await result in transcriber.results {
                    eventContinuation.yield(.transcript(.init(
                        text: String(result.text.characters),
                        startSeconds: CMTimeGetSeconds(result.range.start),
                        durationSeconds: CMTimeGetSeconds(result.range.duration),
                        isFinal: result.isFinal
                    )))
                }
            } catch is CancellationError {
            } catch {
                dictationLogger.error("Speech results failed: \(error.localizedDescription, privacy: .public)")
                eventContinuation.yield(.failed("Dictation stopped unexpectedly."))
                Task { await self?.stop() }
            }
        }
        // Returns once analysis is running; it does not wait for input to end.
        try await analyzer.start(inputSequence: input.stream)

        let converter = DictationAudioConverter(sourceFormat: inputFormat, targetFormat: analysisFormat)
        inputNode.installTap(onBus: 0, bufferSize: 4_096, format: inputFormat) { [weak self, converter] buffer, _ in
            guard let self, let converted = converter.convert(buffer) else { return }
            self.inputContinuation?.yield(AnalyzerInput(buffer: converted))
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            dictationLogger.error("Audio engine failed: \(error.localizedDescription, privacy: .public)")
            throw DictationError.startFailed
        }
    }

    func stop() async {
        guard markStopped() else { return }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        inputContinuation?.finish()
        if let analyzer {
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                await analyzer.cancelAndFinishNow()
            }
        }
        // The results sequence ends once the analyzer finishes, after
        // delivering the final transcript for the last words.
        await resultsTask?.value
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        eventContinuation.finish()
    }

    private func markStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return false }
        stopped = true
        return true
    }

    private static func ensureAssets(for modules: [any SpeechModule]) async throws {
        switch await AssetInventory.status(forModules: modules) {
        case .installed:
            return
        case .supported, .downloading:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                try await request.downloadAndInstall()
            }
            // Matches the IDE backend: `.supported` after the request means
            // the system serves the model without a local install.
            let status = await AssetInventory.status(forModules: modules)
            guard status == .installed || status == .supported else {
                throw DictationError.speechAssetsUnavailable
            }
        case .unsupported:
            throw DictationError.speechAssetsUnavailable
        @unknown default:
            throw DictationError.speechAssetsUnavailable
        }
    }
}

/// Converts microphone buffers to the analyzer's format, one buffer per call.
private final class DictationAudioConverter: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let targetFormat: AVAudioFormat
    private let lock = NSLock()
    /// Whether the current `convert` call already handed over its buffer.
    /// Guarded by `lock`; the converter's input block runs inside it.
    private var didProvideInput = false

    init(sourceFormat: AVAudioFormat, targetFormat: AVAudioFormat) {
        self.targetFormat = targetFormat
        let compatible = sourceFormat.sampleRate == targetFormat.sampleRate
            && sourceFormat.channelCount == targetFormat.channelCount
            && sourceFormat.commonFormat == targetFormat.commonFormat
            && sourceFormat.isInterleaved == targetFormat.isInterleaved
        converter = compatible ? nil : AVAudioConverter(from: sourceFormat, to: targetFormat)
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        lock.lock()
        defer { lock.unlock() }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(capacity, 1)) else {
            return nil
        }
        didProvideInput = false
        var conversionError: NSError?
        let status = converter.convert(to: converted, error: &conversionError) { [self] _, outStatus in
            if didProvideInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return buffer
        }
        if let conversionError {
            dictationLogger.error("Audio conversion failed: \(conversionError.localizedDescription, privacy: .public)")
            return nil
        }
        switch status {
        case .haveData, .inputRanDry, .endOfStream:
            return converted.frameLength > 0 ? converted : nil
        case .error:
            return nil
        @unknown default:
            return nil
        }
    }
}
