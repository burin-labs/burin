//
//  ConversationManager+SubagentLifecycleControl.swift
//  burin
//

import Foundation

extension ConversationManager {

    func startObservingSubagentLifecycleControlIntents() {
        if let token = subagentLifecycleControlObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .subagentLifecycleControlIntent,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let intent = SubagentLifecycleControlIntent.from(userInfo: notification.userInfo) else {
                return
            }
            Task { @MainActor [weak self] in
                self?.handleSubagentLifecycleControlIntent(intent)
            }
        }
        subagentLifecycleControlObserverToken = token
    }

    func handleSubagentLifecycleControlIntent(_ intent: SubagentLifecycleControlIntent) {
        if intent.kind == .forget {
            forgetStaleSubagent(intent)
            return
        }

        let bridge = activeVMBridge
        Task { [weak self, intent] in
            let messageId: String?
            do {
                switch intent.kind {
                case .resume:
                    messageId = try await bridge?.sendSubagentResumeRequest(
                        handle: intent.handle,
                        input: intent.input,
                        continueTranscript: intent.continueTranscript
                    )
                case .resumeFromSnapshot:
                    let target = intent.snapshotRef ?? intent.handle
                    messageId = try await bridge?.sendSubagentResumeRequest(
                        handle: target,
                        input: intent.input,
                        continueTranscript: intent.continueTranscript
                    )
                case .cancel:
                    messageId = try await bridge?.sendSubagentCancelRequest(handle: intent.handle)
                case .forget:
                    messageId = nil
                }
            } catch {
                messageId = nil
            }
            let delivered = messageId != nil
            await MainActor.run { [weak self] in
                self?.appendSubagentLifecycleControlNotice(intent: intent, delivered: delivered)
            }
        }
    }

    private func forgetStaleSubagent(_ intent: SubagentLifecycleControlIntent) {
        transcriptStore.apply(.removeSubagentSuspension(handle: intent.handle))
        if let id = ChatHistoryService.shared.activeConversationId {
            ChatHistoryService.shared.forgetChildHandle(for: id, handle: intent.handle)
        }
    }

    private func appendSubagentLifecycleControlNotice(
        intent: SubagentLifecycleControlIntent,
        delivered: Bool
    ) {
        let action: String
        switch intent.kind {
        case .resume: action = "Resume"
        case .resumeFromSnapshot: action = "Resume from snapshot"
        case .cancel: action = "Cancel"
        case .forget: action = "Forget"
        }
        let delivery = delivered
            ? "sent to the parent agent"
            : "recorded in the transcript, but the parent agent is not ready for steering"
        var entry = ChatEntry(
            kind: .assistantText,
            text: "\(action) request for subagent \(intent.handle) \(delivery).",
            stream: .activity
        )
        entry.origin = .system
        tree.append(entry: entry, parentId: nil)
        appendConversationLogEntry(entry)
    }
}
