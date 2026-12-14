import Foundation
import BurinHostCoreBindings
import BurinCore

@MainActor
final class ConversationMonitorDelivery {
    let native: NativeMonitorSession
    let root: String
    let draft: UUID
    let session: String
    weak var bridge: HarnVMBridge?
    var batches: [String: NativeMonitorBatch] = [:]
    var sent: Set<String> = []
    var observed: Set<String> = []
    var idlePresentations: Set<String> = []
    var recover = true
    var paused = false
    var nextWake = Date.distantPast

    init(native: NativeMonitorSession, root: String, draft: UUID, session: String, bridge: HarnVMBridge) {
        self.native = native
        self.root = root
        self.draft = draft
        self.session = session
        self.bridge = bridge
    }
}

extension ConversationManager {
    func installMonitorDelivery(using bridge: HarnVMBridge) {
        let settings = SignalsSettings.load()
        guard settings.enabled else { pauseMonitorDelivery(); return }
        guard let session = bridge.sessionId else { return }
        if let state = monitorDelivery, state.root == projectRoot,
           state.draft == draftConversationID, state.session == session, state.bridge === bridge { return }
        monitorDeliveryTask?.cancel()
        do {
            guard let native = try bridge.makeMonitorSession(
                projectRoot: projectRoot, intervalSeconds: settings.dispatchIntervalSeconds
            ) else { return }
            monitorDelivery = ConversationMonitorDelivery(native: native, root: projectRoot,
                                                         draft: draftConversationID, session: session, bridge: bridge)
            startMonitorReceiver()
        } catch { reportMonitorFailure(error) }
    }

    private func startMonitorReceiver() {
        guard let state = monitorDelivery, !state.paused else { return }
        monitorDeliveryTask?.cancel()
        monitorDeliveryTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    guard self.ownsMonitor(state), !state.paused else { return }
                    await self.receiveMonitorBatch(state)
                } else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func ownsMonitor(_ state: ConversationMonitorDelivery) -> Bool {
        monitorDelivery === state && projectRoot == state.root && draftConversationID == state.draft
            && state.bridge?.isReusable == true
            && (representedSessionID == state.session || activeVMBridge?.sessionId == state.session)
    }

    private func receiveMonitorBatch(_ state: ConversationMonitorDelivery) async {
        do {
            guard try await completeMonitorReceipts(state) else { return }
            let native = state.native
            let sent = Array(state.sent)
            let recover = state.recover
            let batch = try await Task.detached { try native.poll(sent: sent, recover: recover) }.value
            guard ownsMonitor(state), !Task.isCancelled, !state.paused else { return }
            state.recover = false
            if let batch {
                // Recovery returns the complete unsent set. A larger snapshot
                // replaces earlier unsent presentations while a wake is deferred.
                state.batches = state.batches.filter {
                    state.observed.contains($0.key) || $0.value.batchIds.contains(where: state.sent.contains)
                }
                state.batches[batch.id] = batch
            }
            guard !isProcessing, state.batches.keys.contains(where: { !state.observed.contains($0) }),
                  Date() >= state.nextWake else { return }
            let now = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
            let delay = try await Task.detached { try native.reserveWake(nowMs: now) }.value
            guard ownsMonitor(state), !Task.isCancelled, !state.paused, !isProcessing else { return }
            if delay > 0 {
                state.nextWake = Date().addingTimeInterval(Double(delay) / 1_000)
                return
            }
            let pending = state.batches.filter { !state.observed.contains($0.key) }
                .sorted { $0.key < $1.key }
            guard !pending.isEmpty else { return }
            for (_, batch) in pending { state.sent.formUnion(batch.batchIds) }
            startMonitorTurn(pending.map(\.value))
        } catch {
            guard ownsMonitor(state), !Task.isCancelled, !state.paused else { return }
            pauseMonitorDelivery()
            reportMonitorFailure(error)
        }
    }

    private func completeMonitorReceipts(_ state: ConversationMonitorDelivery) async throws -> Bool {
        guard !isProcessing else { return true }
        for id in state.observed {
            guard let batch = state.batches[id] else { continue }
            let native = state.native
            try await Task.detached {
                for original in batch.batchIds { try native.complete(batchId: original) }
            }.value
            guard ownsMonitor(state), !Task.isCancelled, !state.paused else { return false }
            state.sent.subtract(batch.batchIds)
            state.batches.removeValue(forKey: id)
            state.observed.remove(id)
        }
        return true
    }

    private func startMonitorTurn(_ batches: [NativeMonitorBatch]) {
        monitorDelivery?.idlePresentations.formUnion(batches.map(\.id))
        let context = ([monitorWakePrompt()] + batches.map(\.body)).joined(separator: "\n\n")
        var entry = ChatEntry(kind: .userMessage, text: monitorWakePrompt())
        entry.origin = .system
        entry.stream = .conversation
        tree.append(entry: entry, parentId: nil)
        runtimeState.activeExecutionState = .localStarting
        executionGeneration = UUID()
        acceptAssistantTurn(task: entry.text)
        activeExecutionRequestIDs = [entry.id]
        let entryID = entry.id
        let generation = executionGeneration
        isProcessing = true
        isCancelling = false
        agentTask = Task {
            await self.runAgentLoop(prompt: context, userEntryID: entryID)
            guard generation == executionGeneration else { return }
            monitorIdleTurnSettled(completed: false)
            isProcessing = false
            isCancelling = false
        }
    }

    func monitorIdleTurnSettled(completed: Bool) {
        guard let state = monitorDelivery, ownsMonitor(state), !state.idlePresentations.isEmpty else { return }
        if completed, !state.paused {
            state.observed.formUnion(state.idlePresentations)
        } else { pauseMonitorDelivery() }
        state.idlePresentations.removeAll()
    }

    func pauseMonitorDelivery() {
        guard let state = monitorDelivery else { return }
        state.paused = true
        monitorDeliveryTask?.cancel()
        monitorDeliveryTask = nil
    }

    func resumeMonitorDelivery() {
        guard let state = monitorDelivery, state.paused else { return }
        state.sent.removeAll()
        state.batches.removeAll()
        state.observed.removeAll()
        state.idlePresentations.removeAll()
        state.recover = true
        state.paused = false
        startMonitorReceiver()
    }

    private func reportMonitorFailure(_ error: Error) {
        var entry = ChatEntry(kind: .assistantText, text: "Monitor delivery paused: \(error)")
        entry.origin = .system
        entry.stream = .activity
        tree.append(entry: entry, parentId: nil)
    }
}
