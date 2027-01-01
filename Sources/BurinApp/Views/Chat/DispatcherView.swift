//
//  DispatcherView.swift
//  burin
//

import SwiftUI
import BurinCore

struct DispatcherView: View {
    @ObservedObject var conversation: ConversationManager
    @ObservedObject var harnSidebarStore: HarnOrchestratorSidebarStore
    private var chatHistory: ChatHistoryService { conversation.chatHistory }
    @State private var showsSessionDrawer = false

    let openHitlInbox: () -> Void
    let openWorkflowInbox: () -> Void
    let onCreateTaskFromChat: ((DashboardChatTaskRequest) -> Void)?

    init(
        conversation: ConversationManager,
        harnSidebarStore: HarnOrchestratorSidebarStore,
        openHitlInbox: @escaping () -> Void = {},
        openWorkflowInbox: @escaping () -> Void = {},
        onCreateTaskFromChat: ((DashboardChatTaskRequest) -> Void)? = nil
    ) {
        self.conversation = conversation
        self.harnSidebarStore = harnSidebarStore
        self.openHitlInbox = openHitlInbox
        self.openWorkflowInbox = openWorkflowInbox
        self.onCreateTaskFromChat = onCreateTaskFromChat
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            LLMPanelView(
                conversation: conversation,
                harnSidebarStore: harnSidebarStore,
                openHitlInbox: openHitlInbox,
                openWorkflowInbox: openWorkflowInbox,
                showsSideChatWorkspace: false,
                showsConversationTabs: false,
                dispatcherMode: true,
                openDispatcherSessionDrawer: { showsSessionDrawer = true },
                onCreateTaskFromChat: onCreateTaskFromChat
            )

            if showsSessionDrawer {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    SessionDrawer(
                        chatHistory: chatHistory,
                        onSelect: { id in
                            DispatcherConversationController.restore(
                                conversation: conversation,
                                chatHistory: chatHistory,
                                id: id
                            )
                            showsSessionDrawer = false
                        },
                        onNew: {
                            DispatcherConversationController.createNew(
                                conversation: conversation,
                                chatHistory: chatHistory,
                                title: SessionTitleNaming.placeholder
                            )
                            showsSessionDrawer = false
                        },
                        onDelete: { id in
                            let wasActive = chatHistory.activeConversationId == id
                            // A running turn would go on writing to the chat.
                            if wasActive, conversation.isProcessing { conversation.cancelCurrentOperation() }
                            chatHistory.deleteConversation(id: id) {
                                guard wasActive else { return }
                                if let next = chatHistory.activeConversationId {
                                    chatHistory.activeConversationId = nil
                                    DispatcherConversationController.restore(
                                        conversation: conversation,
                                        chatHistory: chatHistory,
                                        id: next
                                    )
                                } else {
                                    conversation.clearConversation()
                                }
                            }
                        },
                        onClose: { showsSessionDrawer = false }
                    )
                    .frame(width: 320)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .shadow(color: .black.opacity(0.18), radius: 18, x: -6, y: 0)
                }
                .background(Color.black.opacity(0.08).onTapGesture { showsSessionDrawer = false })
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showsSessionDrawer)
    }
}
