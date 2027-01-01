//
//  ConversationManager+DrainDecisionControl.swift
//  burin
//

import Foundation

extension ConversationManager {

    func startObservingDrainDecisionControlIntents() {
        if let token = drainDecisionControlObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .drainDecisionControlIntent,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let intent = DrainDecisionControlIntent.from(userInfo: notification.userInfo) else {
                return
            }
            Task { @MainActor [weak self] in
                self?.handleDrainDecisionControlIntent(intent)
            }
        }
        drainDecisionControlObserverToken = token
    }

    func handleDrainDecisionControlIntent(_ intent: DrainDecisionControlIntent) {
        let bridge = activeVMBridge
        answer(from: { () -> Bool in
            let messageId: String?
            do {
                switch intent.kind {
                case .override:
                    guard let requestedAction = intent.requestedAction else {
                        messageId = nil
                        break
                    }
                    messageId = try await bridge?.sendDrainDecisionOverrideRequest(
                        pipelineId: intent.pipelineId,
                        itemId: intent.itemId,
                        originalAction: intent.originalAction,
                        requestedAction: requestedAction
                    )
                case .undo:
                    messageId = try await bridge?.sendDrainDecisionUndoRequest(
                        pipelineId: intent.pipelineId,
                        itemId: intent.itemId,
                        originalAction: intent.originalAction
                    )
                }
            } catch {
                messageId = nil
            }
            return messageId != nil
        }, show: { [weak self] delivered in
            self?.appendDrainDecisionControlNotice(intent: intent, delivered: delivered)
        })
    }

    private func appendDrainDecisionControlNotice(
        intent: DrainDecisionControlIntent,
        delivered: Bool
    ) {
        let action = intent.kind == .override ? "Override" : "Undo"
        let item = intent.itemSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let itemLabel = item.isEmpty ? intent.itemId : item
        let delivery = delivered
            ? "sent to the parent agent"
            : "recorded in the transcript, but the parent agent is not ready for steering"
        var entry = ChatEntry(
            kind: .assistantText,
            text: "\(action) request for drain item \(itemLabel) \(delivery).",
            stream: .activity
        )
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }
}
