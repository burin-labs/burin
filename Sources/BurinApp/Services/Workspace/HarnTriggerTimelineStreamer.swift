//
//  HarnTriggerTimelineStreamer.swift
//  burin
//
//  Polls the orchestrator's `observability.action_graph` topic for the active
//  run trace and stitches in remote A2A graph segments. Drives the live
//  trigger timeline view (#176).
//
//  The local Harn orchestrator does not yet expose a WebSocket stream
//  (cross-checked against Harn 0.8.4 `harn orchestrator --help`), so this
//  component implements the long-poll equivalent against the bundled
//  `trigger-timeline.harn` helper. Polling stops as soon as a run reaches a
//  terminal status to avoid burning CLI invocations on closed runs.
//

import BurinCore
import Foundation
import os

private let triggerTimelineLogger = Logger(subsystem: "com.burin.code", category: "TriggerTimeline")

@MainActor
final class HarnTriggerTimelineStreamer: ObservableObject {
    typealias CommandRunner = @Sendable (
        String,
        [String],
        String,
        [String: String]
    ) async -> HarnSidebarCommandResult
    typealias RemoteFetcher = @Sendable (URL) async -> Result<TriggerTimelineSnapshot, Error>
    typealias Clock = @Sendable () -> Date

    @Published private(set) var state: TriggerTimelineLoadState = .idle
    @Published private(set) var remoteSegments: [String: RemoteTimelineFetchStatus] = [:]

    private let commandRunner: CommandRunner
    private let remoteFetcher: RemoteFetcher
    private let pollInterval: TimeInterval
    private let clock: Clock

    private var streamingTask: Task<Void, Never>?
    private var subscription: Subscription?
    private var fetchedRemotePointers: Set<String> = []

    init(
        commandRunner: @escaping CommandRunner,
        remoteFetcher: @escaping RemoteFetcher = HarnTriggerTimelineStreamer.defaultRemoteFetcher,
        pollInterval: TimeInterval = 2.0,
        clock: @escaping Clock = { Date() }
    ) {
        self.commandRunner = commandRunner
        self.remoteFetcher = remoteFetcher
        self.pollInterval = pollInterval
        self.clock = clock
    }

    deinit {
        streamingTask?.cancel()
    }

    /// Begin (or restart) the polling stream for a given event identifier.
    /// Calling `subscribe` again with a different event tears down the previous
    /// subscription so the timeline reflects only the currently focused run.
    @discardableResult
    func subscribe(
        eventID: String,
        binaryPath: String,
        scriptPath: String,
        projectRoot: String,
        environment: [String: String]
    ) -> Task<Void, Never>? {
        let next = Subscription(
            eventID: eventID,
            binaryPath: binaryPath,
            scriptPath: scriptPath,
            projectRoot: projectRoot,
            environment: environment
        )
        if subscription == next { return streamingTask }
        cancel()
        subscription = next
        state = .loading
        remoteSegments = [:]
        fetchedRemotePointers = []

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runPollLoop(for: next)
        }
        streamingTask = task
        return task
    }

    func cancel() {
        streamingTask?.cancel()
        streamingTask = nil
        subscription = nil
    }

    private func runPollLoop(for subscription: Subscription) async {
        var consecutiveFailures = 0
        while !Task.isCancelled, self.subscription == subscription {
            await tick(subscription: subscription)
            if shouldStopPolling(state) { return }
            if case .failed = state {
                consecutiveFailures += 1
            } else {
                consecutiveFailures = 0
            }
            let delay = pollDelay(consecutiveFailures: consecutiveFailures)
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
        }
    }

    private func tick(subscription: Subscription) async {
        let result = await commandRunner(
            subscription.binaryPath,
            ["run", subscription.scriptPath, "--", "--event-id", subscription.eventID],
            subscription.projectRoot,
            subscription.environment
        )
        guard self.subscription == subscription else { return }
        guard result.exitCode == 0 else {
            let message = result.output.isEmpty ? String(localized: "Failed to load timeline.") : result.output
            triggerTimelineLogger.error("Trigger timeline load failed: \(message, privacy: .public)")
            state = .failed(message: message)
            return
        }

        do {
            let snapshot = try Self.decode(result.output)
            if snapshot.isEmpty {
                state = .empty(message: String(localized: "No orchestrator activity recorded for this event yet."))
            } else {
                state = .loaded(snapshot: snapshot, lastFetchedAt: clock())
            }
            await fetchRemoteSegments(in: snapshot)
        } catch {
            let message = String(localized: "Failed to decode trigger timeline: \(error.localizedDescription)")
            triggerTimelineLogger.error("\(message, privacy: .public)")
            state = .failed(message: message)
        }
    }

    private func fetchRemoteSegments(in snapshot: TriggerTimelineSnapshot) async {
        guard !snapshot.remotePointers.isEmpty else { return }
        for pointer in snapshot.remotePointers {
            guard !fetchedRemotePointers.contains(pointer.id) else { continue }
            guard let url = URL(string: pointer.runGraphPtr), url.scheme == "http" || url.scheme == "https" else {
                remoteSegments[pointer.id] = .failed(message: String(localized: "Invalid remote pointer URL."))
                fetchedRemotePointers.insert(pointer.id)
                continue
            }
            fetchedRemotePointers.insert(pointer.id)
            remoteSegments[pointer.id] = .fetching
            let outcome = await remoteFetcher(url)
            guard self.subscription != nil else { return }
            switch outcome {
            case .success(let remoteSnapshot):
                remoteSegments[pointer.id] = .loaded(remoteSnapshot)
            case .failure(let error):
                remoteSegments[pointer.id] = .failed(message: error.localizedDescription)
            }
        }
    }

    private func shouldStopPolling(_ state: TriggerTimelineLoadState) -> Bool {
        guard case .loaded(let snapshot, _) = state else { return false }
        let status = (snapshot.status ?? "").lowercased()
        return Self.terminalRunStatuses.contains(status)
    }

    private func pollDelay(consecutiveFailures: Int) -> TimeInterval {
        guard consecutiveFailures > 0 else { return pollInterval }
        // Exponential backoff with a tight ceiling so failure modes
        // (orchestrator down, permission denied) don't hammer the CLI while
        // healthy runs still update close to the base poll interval.
        let factor = min(pow(2.0, Double(consecutiveFailures - 1)), 8.0)
        return pollInterval * factor
    }

    private struct Subscription: Equatable {
        let eventID: String
        let binaryPath: String
        let scriptPath: String
        let projectRoot: String
        let environment: [String: String]
    }

    nonisolated private static let terminalRunStatuses: Set<String> = [
        "succeeded", "success", "ok", "completed",
        "failed", "error", "timeout", "timed_out",
        "cancelled", "canceled", "discarded"
    ]

    nonisolated static func decode(_ output: String) throws -> TriggerTimelineSnapshot {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Empty trigger timeline output"
            ))
        }
        return try JSONDecoder().decode(TriggerTimelineSnapshot.self, from: data)
    }

    nonisolated static let defaultRemoteFetcher: RemoteFetcher = { url in
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 4.0
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                let message = String(localized: "Remote run-graph fetch failed: HTTP \(http.statusCode)")
                return .failure(NSError(
                    domain: "HarnTriggerTimelineStreamer",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: message]
                ))
            }
            let snapshot = try JSONDecoder().decode(TriggerTimelineSnapshot.self, from: data)
            return .success(snapshot)
        } catch {
            return .failure(error)
        }
    }
}
