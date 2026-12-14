//
//  VoiceDictationService.swift
//  burin
//
//  Composer dictation facade. The default backend uses SpeechAnalyzer on
//  macOS 26 when the framework is present; other platforms/SDKs get a silent
//  unavailable backend.
//

import BurinCompanionKit
import Foundation

enum VoiceDictationAvailability: Equatable, Sendable {
    case checking
    case available
    case preparingAssets
    case unavailable

    var isVisible: Bool {
        switch self {
        case .available, .preparingAssets:
            return true
        case .checking, .unavailable:
            return false
        }
    }
}

enum VoiceDictationState: Equatable, Sendable {
    case idle
    case preparing
    case listening
    case stopping
    case failed(String)

    var isActive: Bool {
        switch self {
        case .preparing, .listening, .stopping:
            return true
        case .idle, .failed:
            return false
        }
    }

    var isListening: Bool {
        if case .listening = self { return true }
        return false
    }

    var statusText: String? {
        switch self {
        case .idle:
            return nil
        case .preparing:
            return String(localized: "Preparing dictation")
        case .listening:
            return String(localized: "Listening on device")
        case .stopping:
            return String(localized: "Finishing dictation")
        case .failed(let message):
            return message
        }
    }
}

enum VoiceDictationEvent: Sendable {
    case transcript(DictationTranscript.Segment)
    case failed(String)
    case finished
}

protocol VoiceDictationSession: Sendable {
    func stop() async
}

protocol VoiceDictationBackend: Sendable {
    func availability() async -> VoiceDictationAvailability
    func start(
        onEvent: @escaping @Sendable (VoiceDictationEvent) -> Void
    ) async throws -> VoiceDictationSession
}

enum VoiceDictationBackendError: LocalizedError, Equatable {
    case unsupported
    case microphoneDenied
    case speechAssetsUnavailable
    case noSupportedLocale
    case noInputFormat
    case startFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return String(localized: "Dictation is not available on this Mac.")
        case .microphoneDenied:
            return String(localized: "Microphone permission is required for dictation.")
        case .speechAssetsUnavailable:
            return String(localized: "Speech assets are not available for dictation.")
        case .noSupportedLocale:
            return String(localized: "Dictation is not available for the current language.")
        case .noInputFormat:
            return String(localized: "No microphone input format is available.")
        case .startFailed(let message):
            return message
        }
    }
}

enum VoiceDictationDraftComposer {
    static func compose(baseDraft: String, transcript: String) -> String {
        let cleanTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTranscript.isEmpty else { return baseDraft }

        let cleanBase = baseDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBase.isEmpty else { return cleanTranscript }

        if baseDraft.hasSuffix("\n") {
            return baseDraft + cleanTranscript
        }
        return baseDraft + "\n" + cleanTranscript
    }
}

@MainActor
final class VoiceDictationService: ObservableObject {
    @Published private(set) var availability: VoiceDictationAvailability = .checking
    @Published private(set) var state: VoiceDictationState = .idle
    @Published private(set) var composedDraft: String?

    private let backend: VoiceDictationBackend
    private var session: VoiceDictationSession?
    private var baseDraft = ""
    private var accumulator = DictationTranscript()
    private var refreshTask: Task<Void, Never>?
    private var currentSessionID: UUID?
    private var discardsCurrentSessionTranscript = false

    init(backend: VoiceDictationBackend = makeDefaultVoiceDictationBackend()) {
        self.backend = backend
    }

    var isVisible: Bool {
        availability.isVisible
    }

    var canStart: Bool {
        availability == .available && !state.isActive
    }

    var buttonHelp: String {
        if state.isActive {
            return "Stop on-device dictation"
        }
        switch availability {
        case .available:
            return "Start on-device dictation. Audio stays on this Mac."
        case .preparingAssets:
            return "Speech assets are preparing."
        case .checking, .unavailable:
            return "Dictation is unavailable."
        }
    }

    func refreshAvailability() {
        refreshTask?.cancel()
        refreshTask = Task { [backend] in
            let latest = await backend.availability()
            guard !Task.isCancelled else { return }
            await MainActor.run {
                availability = latest
            }
        }
    }

    func toggle(existingDraft: String) {
        if state.isActive {
            stop()
        } else {
            start(existingDraft: existingDraft)
        }
    }

    func start(existingDraft: String) {
        guard canStart else { return }
        let sessionID = UUID()
        currentSessionID = sessionID
        discardsCurrentSessionTranscript = false
        baseDraft = existingDraft
        accumulator.reset()
        composedDraft = existingDraft
        state = .preparing

        Task { [backend, sessionID, self] in
            do {
                let activeSession = try await backend.start { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handle(event, sessionID: sessionID)
                    }
                }
                let shouldStopStaleSession = await MainActor.run {
                    guard currentSessionID == sessionID, state == .preparing else {
                        return true
                    }
                    session = activeSession
                    state = .listening
                    return false
                }
                if shouldStopStaleSession {
                    await activeSession.stop()
                }
            } catch {
                await MainActor.run {
                    guard currentSessionID == sessionID else { return }
                    state = .failed(Self.message(for: error))
                    session = nil
                    currentSessionID = nil
                    discardsCurrentSessionTranscript = false
                    refreshAvailability()
                }
            }
        }
    }

    func stop(discardTranscript: Bool = false) {
        guard state.isActive else { return }
        if discardTranscript {
            discardsCurrentSessionTranscript = true
            composedDraft = nil
        }
        state = .stopping
        let activeSession = session
        session = nil
        if activeSession == nil {
            currentSessionID = nil
            discardsCurrentSessionTranscript = false
        }
        Task {
            await activeSession?.stop()
            await MainActor.run {
                if state == .stopping {
                    state = .idle
                }
                currentSessionID = nil
                discardsCurrentSessionTranscript = false
            }
        }
    }

    private func handle(_ event: VoiceDictationEvent, sessionID: UUID) {
        guard currentSessionID == sessionID else { return }
        switch event {
        case .transcript(let transcript):
            guard !discardsCurrentSessionTranscript else { return }
            accumulator.update(with: transcript)
            composedDraft = VoiceDictationDraftComposer.compose(
                baseDraft: baseDraft,
                transcript: accumulator.text
            )
        case .failed(let message):
            state = .failed(message)
            endSession()
        case .finished:
            if state == .listening || state == .stopping {
                state = .idle
            }
            endSession()
        }
    }

    /// A failure or an analysis that ended on its own leaves the backend's
    /// microphone capture running, so every terminal event stops the session.
    /// `stop()` is idempotent, so the usual stop-then-finished path is safe.
    private func endSession() {
        let endedSession = session
        session = nil
        currentSessionID = nil
        discardsCurrentSessionTranscript = false
        if let endedSession {
            Task { await endedSession.stop() }
        }
    }

    private static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription,
           !description.isEmpty {
            return description
        }
        return "Dictation could not start."
    }
}

private func makeDefaultVoiceDictationBackend() -> VoiceDictationBackend {
    #if canImport(Speech) && canImport(AVFAudio) && compiler(>=6.3)
    return SpeechAnalyzerVoiceDictationBackend()
    #else
    return UnavailableVoiceDictationBackend()
    #endif
}

struct UnavailableVoiceDictationBackend: VoiceDictationBackend {
    func availability() async -> VoiceDictationAvailability {
        .unavailable
    }

    func start(
        onEvent: @escaping @Sendable (VoiceDictationEvent) -> Void
    ) async throws -> VoiceDictationSession {
        throw VoiceDictationBackendError.unsupported
    }
}
