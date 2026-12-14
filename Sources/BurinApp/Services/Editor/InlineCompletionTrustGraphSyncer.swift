//
//  InlineCompletionTrustGraphSyncer.swift
//  burin
//
//  Forwards inline-completion accept/reject decisions into Harn's trust
//  graph. The IDE buffers decisions in
//  `InlineCompletionReplayRecorder.pendingTrustHandoffs` and this
//  service drains the queue by invoking the bundled
//  `harn-scripts/inline_completion_trust.harn` helper, which projects each
//  decision and calls `harness.runtime.trust_graph_record(...)`. We coalesce
//  repeated calls
//  through a 750ms scheduling window so a burst of accepts only spawns
//  one Harn process.
//

import Foundation
import BurinCore

@MainActor
final class InlineCompletionTrustGraphSyncer {
    static let shared = InlineCompletionTrustGraphSyncer()

    private static let coalesceWindow: TimeInterval = 0.75
    private static let trustHelperBundleName = "inline_completion_trust.harn"

    private var pendingTimer: Timer?
    private var inflight: Bool = false
    private let recorder: InlineCompletionReplayRecorder
    private let logger = BurinLogger(subsystem: "com.burin.code", category: "InlineCompletionTrust")

    init(recorder: InlineCompletionReplayRecorder? = nil) {
        self.recorder = recorder ?? .shared
    }

    func scheduleSync(projectRoot: String) {
        guard !projectRoot.isEmpty else { return }
        pendingTimer?.invalidate()
        pendingTimer = Timer.scheduledTimer(withTimeInterval: Self.coalesceWindow, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.flush(projectRoot: projectRoot)
            }
        }
    }

    func flush(projectRoot: String) async {
        guard !inflight else { return }
        let handoffs = recorder.consumePendingTrustHandoffs()
        guard !handoffs.isEmpty else { return }

        inflight = true
        defer { inflight = false }

        guard let scriptPath = bundledHelperPath() else {
            logger.error("Trust-graph helper script not found in bundle; tape entries remain on disk and can be replayed manually")
            return
        }
        guard let binaryPath = HarnVMBridge.findHarnBinary(
            config: HarnVMConfig(extraEnvironment: HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot))
        ) else {
            logger.error("Harn binary not found; trust-graph emission disabled this session")
            return
        }

        let payload = encodePayload(handoffs)
        let arguments = ["run", scriptPath, "--", payload]
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot) {
            environment[key] = value
        }
        let result = await BoundedCLIProcessRunner.run(
            binaryPath: binaryPath,
            arguments: arguments,
            projectRoot: projectRoot,
            environment: environment,
            timeoutSeconds: 8
        )
        if result.exitCode == 0 {
            recorder.markTrustEmitted(handoffs)
        } else {
            logger.error("Trust-graph helper failed (exit=\(result.exitCode)): \(result.output)")
        }
    }

    private func bundledHelperPath() -> String? {
        guard let resourceURL = BurinAppResources.bundle.resourceURL else { return nil }
        let path = resourceURL
            .appendingPathComponent("harn-scripts", isDirectory: true)
            .appendingPathComponent(Self.trustHelperBundleName, isDirectory: false)
            .path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    private func encodePayload(_ handoffs: [InlineCompletionReplayRecorder.PendingTrustHandoff]) -> String {
        let entries: [[String: Any]] = handoffs.map { handoff in
            var entry: [String: Any] = [
                "record_id": handoff.handle.recordID,
                "session_id": recorder.sessionID,
                "decision": handoff.decision.rawValue,
                "model_id": handoff.handle.event.modelID,
                "provider": handoff.handle.event.provider,
                "language": handoff.handle.event.language,
                "completion_kind": handoff.handle.event.completionKind.rawValue,
                "local": handoff.handle.event.local,
                "context_hash": handoff.handle.event.contextHash,
                "cost_usd": handoff.handle.event.costUSD.map { $0 as Any } ?? NSNull(),
                "known_cost_usd": handoff.handle.event.usage.knownCostUSD,
                "unpriced_calls": handoff.handle.event.usage.unpricedCalls,
                "usage_unknown_calls": handoff.handle.event.usage.usageUnknownCalls,
                "latency_ms": handoff.handle.event.latencyMs,
                "decision_latency_ms": handoff.decisionLatencyMs
            ]
            if let tapePath = handoff.handle.tapePath {
                entry["tape_path"] = tapePath.path
            }
            if let chainID = handoff.handle.event.chainID {
                entry["chain_id"] = chainID
            }
            if let candidateIndex = handoff.handle.event.candidateIndex {
                entry["candidate_index"] = candidateIndex
            }
            return entry
        }
        let data = (try? JSONSerialization.data(
            withJSONObject: entries,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data("[]".utf8)
        return String(data: data, encoding: .utf8) ?? "[]"
    }
}
