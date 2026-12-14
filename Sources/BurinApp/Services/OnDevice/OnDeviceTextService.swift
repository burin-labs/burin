//
//  OnDeviceTextService.swift
//  burin
//
//  On-device text-intelligence service backed by Apple's FoundationModels
//  framework (issue #1465). It is the preferred path for short structured-text
//  tasks — conversation titles today, summaries/commit drafts/label extraction
//  next — because on-device inference is free, private (zero data egress), and
//  has no network latency. It is deliberately NOT used for code generation:
//  Apple steers developers away and the ~4K-token window is too small.
//
//  The service is protocol-backed so the FoundationModels backend, the
//  "unavailable" backend, and a future cross-platform backend (e.g. Windows
//  Phi Silica) all slot in behind one façade. The availability vocabulary is
//  intentionally FoundationModels-free so the protocol stays portable.
//

import Foundation

// MARK: - Availability

/// Why on-device text intelligence cannot serve a request right now. Mirrors
/// `SystemLanguageModel.Availability.UnavailableReason` plus a portable case
/// for "the framework isn't present at all" (OS too old / non-Apple platform).
enum OnDeviceTextUnavailableReason: Equatable, Sendable {
    /// The framework is absent — the OS predates FoundationModels or this is a
    /// non-Apple build. Treated as a permanent, silent "no".
    case frameworkUnavailable
    /// The hardware cannot run Apple Intelligence. Permanent; hide silently.
    case deviceNotEligible
    /// Eligible hardware, but the user has Apple Intelligence turned off.
    /// Recoverable — worth a non-modal nudge to System Settings.
    case intelligenceNotEnabled
    /// Model assets are still downloading or warming up. Transient; poll.
    case modelNotReady
}

enum OnDeviceTextAvailability: Equatable, Sendable {
    case available
    case unavailable(OnDeviceTextUnavailableReason)

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

// MARK: - Tasks

/// A short structured-text task. Each case maps to a typed (`@Generable`)
/// schema in the FoundationModels backend, so output is parse-free and
/// schema-valid. Add cases here (summary, commit draft, labels) as callers adopt
/// the on-device path.
enum OnDeviceTextTask: Sendable {
    /// Produce a concise conversation title from the first user message.
    case conversationTitle(seed: String)
}

// MARK: - Backend protocol

/// A pluggable on-device text backend. Implementations must be cheap to query
/// for `availability` (it is read on the main actor) and must not block.
protocol OnDeviceTextBackend: Sendable {
    /// Current availability. Recomputed live where it can change (e.g. the user
    /// enabling Apple Intelligence or model assets finishing download).
    var availability: OnDeviceTextAvailability { get }

    /// Hint the backend to load model assets ahead of first use. No-op when
    /// unavailable. Safe to call repeatedly.
    func prewarm()

    /// Generate the short text for `task`. Throws when unavailable or when the
    /// model declines/fails; callers fall back to the cloud path.
    func generate(_ task: OnDeviceTextTask) async throws -> String
}

enum OnDeviceTextError: Error, Equatable {
    case unavailable(OnDeviceTextUnavailableReason)
    case emptyResult
}

// MARK: - Service

/// Main-actor façade over the active backend. Caches availability into a
/// `@Published` property so SwiftUI surfaces (settings nudge, privacy badge)
/// react, and refreshes it at natural touch points (chat open, settings appear)
/// rather than holding a live observer.
@MainActor
final class OnDeviceTextService: ObservableObject {
    static let shared = OnDeviceTextService()

    @Published private(set) var availability: OnDeviceTextAvailability

    private let backend: OnDeviceTextBackend

    init(backend: OnDeviceTextBackend = OnDeviceTextService.makeDefaultBackend()) {
        self.backend = backend
        self.availability = backend.availability
    }

    var isAvailable: Bool { availability.isAvailable }

    /// Re-read availability from the backend. Cheap; call when a surface that
    /// depends on it appears, or while polling a `.modelNotReady` state.
    func refreshAvailability() {
        let latest = backend.availability
        if latest != availability {
            availability = latest
        }
    }

    /// Warm the model and refresh availability. Call on chat open.
    func prewarm() {
        backend.prewarm()
        refreshAvailability()
    }

    /// Generate a conversation title on-device, or `nil` to signal the caller to
    /// fall back to the cloud path. Never throws — unavailability and model
    /// failure both collapse to `nil`.
    func generateTitle(seed: String) async -> String? {
        guard isAvailable else { return nil }
        do {
            let raw = try await backend.generate(.conversationTitle(seed: seed))
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            // A failure mid-flight (e.g. guardrail rejection, model unloaded)
            // refreshes availability so the UI reflects reality, then falls back.
            refreshAvailability()
            return nil
        }
    }

    /// Select the platform backend at construction. FoundationModels when the
    /// framework is present and the OS supports it; otherwise a permanent,
    /// silent "unavailable".
    nonisolated private static func makeDefaultBackend() -> OnDeviceTextBackend {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return FoundationModelsTextBackend()
        }
        #endif
        return UnavailableTextBackend(reason: .frameworkUnavailable)
    }
}

// MARK: - Unavailable backend

/// The backend used when FoundationModels is absent. Also handy in tests as a
/// deterministic "no" without a model handle.
struct UnavailableTextBackend: OnDeviceTextBackend {
    let reason: OnDeviceTextUnavailableReason

    var availability: OnDeviceTextAvailability { .unavailable(reason) }

    func prewarm() {}

    func generate(_ task: OnDeviceTextTask) async throws -> String {
        throw OnDeviceTextError.unavailable(reason)
    }
}
