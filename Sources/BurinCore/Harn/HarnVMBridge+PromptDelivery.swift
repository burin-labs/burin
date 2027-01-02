//
//  HarnVMBridge+PromptDelivery.swift
//  BurinCore
//
//  Mid-turn user input over ACP prompt delivery: `session/prompt` with
//  `delivery`. The request stays open until Harn inserts the message and is
//  then answered with its `messageId`; `$/cancel_request` withdraws it first.
//  A message the running turn misses opens a turn of its own, which Harn
//  reports with `state_update` session updates. The bridge stays on that turn
//  until it ends, so one host turn covers every message the person sent.
//

import Foundation

/// How a delivery prompt ended.
public enum PromptDeliveryOutcome: Sendable, Equatable {
    /// Harn inserted the message into a turn.
    case inserted(messageId: String)
    /// Withdrawn before insertion, by `$/cancel_request` or by the session
    /// closing. `reason` is Harn's withdrawal reason when it gave one.
    case withdrawn(reason: String?)
    /// No session to deliver to, or the agent does not take this delivery.
    case unavailable
}

/// A delivery prompt on the wire. `requestId` is set once it is written.
struct PendingPromptDelivery: Sendable {
    let messageId: String
    let delivery: HarnPromptDelivery
    var requestId: JsonRpcId?
}

extension HarnVMBridge {
    /// Compare with the profile in this process, even if a looser choice was
    /// saved in the meantime. An unreadable profile cannot authorize a reply.
    public func privacyTightened(to profile: PrivacyProfile?) -> Bool {
        guard let launched = launchedPrivacy.withLock({ $0 }) else { return false }
        return profile?.isTighter(than: launched) ?? true
    }

    public var savedPrivacyTightened: Bool {
        privacyTightened(to: try? PrivacyProfile.loadValidated(path: config.privacyProfilePath))
    }

    public var isBetweenReplies: Bool {
        serialQueue.sync { promptRequestIDIsClear && !deliveredTurnRunning && !pendingDeliveries.isEmpty }
    }

    /// JSON-RPC code Harn answers a withdrawn delivery prompt with.
    static let requestCancelledCode: Int32 = -32800

    /// Send user-authored text to the running session.
    ///
    /// SAFETY: must be user-originated content. Hook stdout, context digests,
    /// memory recalls, and other host reminders go through
    /// `sendReminder(spec:)`; this is the user-role path.
    @discardableResult
    public func deliverUserMessage(
        _ text: String,
        delivery: HarnPromptDelivery = .steer,
        messageId: String = UUID().uuidString,
        objective: String? = nil,
        interruptRunningTurn: Bool = false,
        onDispatched: (@Sendable () -> Void)? = nil
    ) async throws -> PromptDeliveryOutcome {
        assert(
            !text.hasPrefix("[system]") && !text.hasPrefix("<system>") && !text.hasPrefix("<system-reminder>"),
            "deliverUserMessage received system-tagged content; route reminders through sendReminder(spec:)."
        )
        return try await deliverUserMessage(
            content: .array(Self.sessionPromptBlocks(task: text)),
            delivery: delivery,
            messageId: messageId,
            objective: objective,
            interruptRunningTurn: interruptRunningTurn,
            onDispatched: onDispatched
        )
    }

    /// Send typed ACP content blocks to the running session.
    ///
    /// `objective` replaces the run's goal as the steer lands, which retires
    /// its acceptance criteria; Harn refuses one on a queued prompt.
    /// `interruptRunningTurn` is "deliver now": the steer is followed by
    /// `session/cancel`, so the running turn ends and the steer opens the next.
    @discardableResult
    public func deliverUserMessage(
        content: ACPValue,
        delivery: HarnPromptDelivery = .steer,
        messageId: String = UUID().uuidString,
        objective: String? = nil,
        interruptRunningTurn: Bool = false,
        onDispatched: (@Sendable () -> Void)? = nil
    ) async throws -> PromptDeliveryOutcome {
        guard isRunning, let sessionId, promptDeliveryCapability.deliveries.contains(delivery) else {
            return .unavailable
        }
        var params: [String: ACPValue] = [
            "sessionId": .string(sessionId),
            "delivery": .string(delivery.rawValue),
            "messageId": .string(messageId),
            "prompt": content
        ]
        if let objective {
            params["_meta"] = .object(["harn": .object(["goal": .object(["objective": .string(objective)])])])
        }
        do {
            _ = try await sendRequest(
                method: ACPAgentMethod.sessionPrompt.rawValue,
                params: .object(params),
                delivery: PendingPromptDelivery(messageId: messageId, delivery: delivery),
                onDispatched: { [weak self] in
                    if interruptRunningTurn { self?.sendNotification(
                        method: "session/cancel",
                        params: .object(["sessionId": .string(sessionId)])
                    ) }
                    onDispatched?()
                }
            )
            // The response boundary requires Harn's matching insertion receipt
            // before it can resume this request successfully.
            return .inserted(messageId: messageId)
        } catch HarnVMError.cancelled {
            return .unavailable
        } catch HarnVMError.rpcError(let code, _, let data) where code == Self.requestCancelledCode {
            return .withdrawn(reason: data?.objectValue?["reason"]?.stringValue)
        }
    }

    /// Withdraw a delivery prompt Harn has not inserted yet. Its own request
    /// then ends `.withdrawn`, or `.inserted` when insertion won the race.
    /// Returns false when this bridge has no such pending prompt.
    @discardableResult
    public func withdrawPendingPrompt(messageId: String) -> Bool {
        serialQueue.sync {
            guard let requestId = pendingDeliveries.first(where: { $0.messageId == messageId })?.requestId else {
                return false
            }
            sendCancelRequest(requestId)
            return true
        }
    }

    /// Ask the running parent session to resume a suspended child at the next
    /// agent boundary. Harn owns the lifecycle primitive; the bridge supplies
    /// a precise operator instruction that names the intended call.
    @discardableResult
    public func sendSubagentResumeRequest(
        handle: String,
        input: ACPValue? = nil,
        continueTranscript: Bool = true
    ) async throws -> String? {
        let trimmedHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHandle.isEmpty else { return nil }
        return try await deliverUserMessage(Self.subagentResumeDirective(
            handle: trimmedHandle,
            input: input,
            continueTranscript: continueTranscript
        )).insertedMessageId
    }

    /// Ask the running parent session to close a suspended child at the next
    /// agent boundary.
    @discardableResult
    public func sendSubagentCancelRequest(handle: String) async throws -> String? {
        let trimmedHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHandle.isEmpty else { return nil }
        return try await deliverUserMessage(Self.subagentCancelDirective(handle: trimmedHandle)).insertedMessageId
    }

    /// Wait until no delivery prompt is pending and no turn Harn opened for
    /// one is running. Called once the turn's own prompt has been answered.
    func awaitDeliveredTurns() async {
        while true {
            let settled: Bool = await withCheckedContinuation { continuation in
                serialQueue.async { [weak self] in
                    guard let self else { return continuation.resume(returning: true) }
                    if self.deliveriesSettled {
                        continuation.resume(returning: true)
                    } else {
                        self.deliverySettlementWaiters.append(continuation)
                    }
                }
            }
            if settled { return }
        }
    }

    // MARK: - serialQueue hooks

    private var deliveriesSettled: Bool {
        !isRunning || (pendingDeliveries.isEmpty && !deliveredTurnRunning)
    }

    func resumeDeliverySettlementWaiters() {
        let waiters = deliverySettlementWaiters
        deliverySettlementWaiters.removeAll()
        // Each waiter re-reads the state on the queue before it returns.
        waiters.forEach { $0.resume(returning: false) }
    }

    func removePendingDelivery(requestId: JsonRpcId) {
        pendingDeliveries.removeAll { $0.requestId == requestId }
        resumeDeliverySettlementWaiters()
    }

    /// A delivery prompt was answered. A receipt that arrives after the turn's
    /// own prompt was answered means Harn opened a turn for it.
    func settleDelivery(_ response: ACPResponse) throws {
        guard let pending = pendingDeliveries.first(where: { $0.requestId == response.id }) else { return }
        defer { removePendingDelivery(requestId: response.id) }
        guard response.error == nil else {
            settleUninsertedDeliveredTurn(pending: pending, response: response)
            return
        }
        guard let insertedId = response.result?.objectValue?["messageId"]?.stringValue,
              !insertedId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              insertedId == pending.messageId else {
            settleUninsertedDeliveredTurn(pending: pending, response: response)
            throw DecodingError.dataCorrupted(.init(
                codingPath: [], debugDescription: "Prompt delivery has no matching insertion receipt"
            ))
        }
        if promptRequestIDIsClear { deliveredTurnRunning = true }
    }

    private func settleUninsertedDeliveredTurn(pending: PendingPromptDelivery, response: ACPResponse) {
        guard promptRequestIDIsClear, deliveredTurnRunning,
              activePromptMessageId == pending.messageId else { return }
        deliveredTurnRunning = false
        // Before insertion Harn answers the opener with its terminal result
        // or error instead of emitting the otherwise expected idle update.
        promptResult = nil
        if let result = response.result,
           let data = try? JSONEncoder().encode(result),
           let terminal = try? JSONDecoder().decode(HarnACPPromptResult.self, from: data),
           terminal._meta?.harn.terminal != nil {
            promptResult = terminal
        } else if response.error == nil {
            // An unclassifiable response cannot certify a reusable session.
            close()
        }
    }

    /// Harn names a turn it opens for waiting prompts after the earliest
    /// waiting steer, else the earliest queued prompt. Admit that turn's
    /// traffic under its correlation.
    func correlateNextDeliveredTurn() {
        let next = pendingDeliveries.first { $0.delivery == .steer } ?? pendingDeliveries.first
        if let next { activePromptMessageId = next.messageId }
    }

    func observeDeliveredTurnState(method: String, params: ACPValue?) {
        guard method == ACPAgentNotification.sessionUpdate.rawValue,
              let fields = params?.objectValue,
              fields["sessionId"]?.stringValue == sessionId,
              let update = fields["update"],
              update.objectValue?["sessionUpdate"]?.stringValue == HarnACPSessionUpdate.stateUpdate.rawValue,
              let data = try? JSONEncoder().encode(update),
              let state = try? JSONDecoder().decode(HarnACPStateUpdate.self, from: data),
              state.meta?.harn?.replayed != true,
              promptRequestIDIsClear
        else { return }
        if state.state == "running" {
            correlateNextDeliveredTurn()
            deliveredTurnRunning = true
            return
        }
        deliveredTurnRunning = false
        if let result = try? JSONDecoder().decode(HarnACPPromptResult.self, from: data) {
            promptResult = result
        }
        correlateNextDeliveredTurn()
        resumeDeliverySettlementWaiters()
    }

    /// Withdraw every delivery prompt on the wire. A stop calls this before
    /// `session/cancel`, so no lined-up message opens a turn after it.
    func withdrawPendingDeliveries() {
        pendingDeliveries.compactMap(\.requestId).forEach(sendCancelRequest)
    }

    private func sendCancelRequest(_ requestId: JsonRpcId) {
        // ACPValue(jsonEncodable:) rejects a bare scalar, so map the id directly.
        let id: ACPValue
        switch requestId {
        case .int(let value): id = .int(value)
        case .string(let value): id = .string(value)
        case .null: return
        }
        sendNotification(method: ACPAgentMethod.cancelRequest.rawValue, params: .object(["requestId": id]))
    }
}

extension PromptDeliveryOutcome {
    public var insertedMessageId: String? {
        if case .inserted(let messageId) = self { return messageId }
        return nil
    }
}
