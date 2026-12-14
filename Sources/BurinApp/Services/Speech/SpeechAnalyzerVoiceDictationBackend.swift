//
//  SpeechAnalyzerVoiceDictationBackend.swift
//  burin
//
//  macOS 26 on-device dictation backend.
//

#if canImport(Speech) && canImport(AVFAudio) && compiler(>=6.3)
@preconcurrency import AVFAudio
import BurinCompanionKit
import CoreMedia
import Foundation
import OSLog
@preconcurrency import Speech

private let voiceDictationLogger = Logger(subsystem: "com.burin.code", category: "VoiceDictation")

struct SpeechAnalyzerVoiceDictationBackend: VoiceDictationBackend {
    func availability() async -> VoiceDictationAvailability {
        guard #available(macOS 26.0, *) else {
            return .unavailable
        }
        return await SpeechAnalyzerVoiceDictationRuntime.availability()
    }

    func start(
        onEvent: @escaping @Sendable (VoiceDictationEvent) -> Void
    ) async throws -> VoiceDictationSession {
        guard #available(macOS 26.0, *) else {
            throw VoiceDictationBackendError.unsupported
        }
        return try await SpeechAnalyzerVoiceDictationRuntime.start(onEvent: onEvent)
    }
}

@available(macOS 26.0, *)
private enum SpeechAnalyzerVoiceDictationRuntime {
    static func availability() async -> VoiceDictationAvailability {
        guard SpeechTranscriber.isAvailable else {
            return .unavailable
        }
        guard let locale = await supportedLocale() else {
            return .unavailable
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed, .supported:
            return .available
        case .downloading:
            return .preparingAssets
        case .unsupported:
            return .unavailable
        @unknown default:
            return .unavailable
        }
    }

    static func start(
        onEvent: @escaping @Sendable (VoiceDictationEvent) -> Void
    ) async throws -> VoiceDictationSession {
        guard SpeechTranscriber.isAvailable else {
            throw VoiceDictationBackendError.unsupported
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            throw VoiceDictationBackendError.microphoneDenied
        }
        guard let locale = await supportedLocale() else {
            throw VoiceDictationBackendError.noSupportedLocale
        }

        let session = SpeechAnalyzerVoiceDictationSession(locale: locale, onEvent: onEvent)
        try await session.start()
        return session
    }

    private static func supportedLocale() async -> Locale? {
        let preferred = Locale.autoupdatingCurrent
        if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) {
            return locale
        }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US"))
    }
}

@available(macOS 26.0, *)
private final class SpeechAnalyzerVoiceDictationSession:
    VoiceDictationSession,
    @unchecked Sendable {
    private let locale: Locale
    private let onEvent: @Sendable (VoiceDictationEvent) -> Void
    private let audioEngine = AVAudioEngine()
    private let lock = NSLock()

    private var run: SpeechAnalyzerTranscriptionRun?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var stopped = false

    init(locale: Locale, onEvent: @escaping @Sendable (VoiceDictationEvent) -> Void) {
        self.locale = locale
        self.onEvent = onEvent
    }

    func start() async throws {
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        try await Self.ensureAssets(for: [transcriber])

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceDictationBackendError.noInputFormat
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

        let inputStream = AsyncStream.makeStream(of: AnalyzerInput.self)
        inputContinuation = inputStream.continuation
        run = try await SpeechAnalyzerTranscriptionRun(
            analyzer: analyzer,
            transcriber: transcriber,
            inputSequence: inputStream.stream,
            onEvent: onEvent
        )

        let converter = SpeechAnalyzerAudioConverter(
            sourceFormat: inputFormat,
            targetFormat: analysisFormat
        )
        inputNode.installTap(
            onBus: 0,
            bufferSize: 4_096,
            format: inputFormat
        ) { [weak self, converter] buffer, _ in
            guard let self else { return }
            guard let analyzerBuffer = converter.convert(buffer) else { return }
            self.inputContinuation?.yield(AnalyzerInput(buffer: analyzerBuffer))
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            // The thrown error is the outcome; a `.finished` event as well
            // would race the service's failure handling.
            if markStopped() {
                audioEngine.inputNode.removeTap(onBus: 0)
                inputContinuation?.finish()
                await run?.cancel()
            }
            throw VoiceDictationBackendError.startFailed("Microphone capture could not start.")
        }
    }

    func stop() async {
        guard markStopped() else { return }

        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        inputContinuation?.finish()
        inputContinuation = nil
        // Reports the last transcript, then `.finished`.
        await run?.finish()
        run = nil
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
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: modules
            ) {
                try await request.downloadAndInstall()
            }
            let finalStatus = await AssetInventory.status(forModules: modules)
            guard finalStatus == .installed || finalStatus == .supported else {
                throw VoiceDictationBackendError.speechAssetsUnavailable
            }
        case .unsupported:
            throw VoiceDictationBackendError.speechAssetsUnavailable
        @unknown default:
            throw VoiceDictationBackendError.speechAssetsUnavailable
        }
    }

}

/// One SpeechAnalyzer pass over a live input stream. It reports transcripts as
/// they arrive and `.finished` only once the analysis has ended, which is when
/// the transcriber's results end after `finish()`. `SpeechAnalyzer.start`
/// returns as soon as analysis is running, so its return is not an end.
@available(macOS 26.0, *)
final class SpeechAnalyzerTranscriptionRun: Sendable {
    private let analyzer: SpeechAnalyzer
    private let resultsTask: Task<Void, Never>

    init(
        analyzer: SpeechAnalyzer,
        transcriber: SpeechTranscriber,
        inputSequence: AsyncStream<AnalyzerInput>,
        onEvent: @escaping @Sendable (VoiceDictationEvent) -> Void
    ) async throws {
        self.analyzer = analyzer
        resultsTask = Task {
            do {
                for try await result in transcriber.results {
                    onEvent(.transcript(Self.transcript(from: result)))
                }
                if !Task.isCancelled { onEvent(.finished) }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                voiceDictationLogger.error(
                    "Speech result stream failed: \(error.localizedDescription, privacy: .public)"
                )
                onEvent(.failed(String(localized: "Dictation transcript failed.")))
            }
        }
        do {
            try await analyzer.start(inputSequence: inputSequence)
        } catch {
            resultsTask.cancel()
            throw error
        }
    }

    /// Finalizes through the end of input and returns after the last
    /// transcript and `.finished` are reported. Finish the input stream first.
    func finish() async {
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            await analyzer.cancelAndFinishNow()
        }
        await resultsTask.value
    }

    /// Ends the analysis without reporting anything further.
    func cancel() async {
        resultsTask.cancel()
        await analyzer.cancelAndFinishNow()
    }

    private static func transcript(
        from result: SpeechTranscriber.Result
    ) -> DictationTranscript.Segment {
        let range = result.range
        return DictationTranscript.Segment(
            text: String(result.text.characters),
            startSeconds: CMTimeGetSeconds(range.start),
            durationSeconds: CMTimeGetSeconds(range.duration),
            isFinal: result.isFinal
        )
    }
}

private final class SpeechAnalyzerAudioConverter: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let targetFormat: AVAudioFormat
    private let lock = NSLock()
    /// Whether the current `convert` call has already handed its single input
    /// buffer to the converter. Guarded by `lock` (the AVAudioConverter input
    /// block runs synchronously inside the locked region), hoisted off the
    /// stack so it isn't a mutable capture in the @Sendable input block.
    private var didProvideInput = false

    init(sourceFormat: AVAudioFormat, targetFormat: AVAudioFormat) {
        self.targetFormat = targetFormat
        if sourceFormat.isCompatible(with: targetFormat) {
            self.converter = nil
        } else {
            self.converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
        }
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else {
            return buffer
        }

        lock.lock()
        defer { lock.unlock() }

        let sampleRateRatio = targetFormat.sampleRate / buffer.format.sampleRate
        let scaledFrameLength = (Double(buffer.frameLength) * sampleRateRatio).rounded(.up)
        let frameCapacity = AVAudioFrameCount(scaledFrameLength) + 16
        guard let converted = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: max(frameCapacity, AVAudioFrameCount(1))
        ) else {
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
            voiceDictationLogger.error(
                "Audio conversion failed: \(conversionError.localizedDescription, privacy: .public)"
            )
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

private extension AVAudioFormat {
    func isCompatible(with other: AVAudioFormat) -> Bool {
        sampleRate == other.sampleRate
            && channelCount == other.channelCount
            && commonFormat == other.commonFormat
            && isInterleaved == other.isInterleaved
    }
}
#endif
