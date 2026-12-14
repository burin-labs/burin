import SwiftUI

struct AssistantAccessPicker: View {
    @ObservedObject var conversation: ConversationManager
    @ObservedObject private var runtime: ConversationRuntimeState

    init(conversation: ConversationManager) {
        self.conversation = conversation
        runtime = conversation.runtimeState
    }

    var body: some View {
        Menu {
            ForEach(AssistantAccess.allCases, id: \.self) { access in
                Button {
                    conversation.setAssistantAccess(access)
                } label: {
                    if conversation.assistantAccess == access {
                        Label(access.title, systemImage: "checkmark")
                    } else {
                        Text(access.title)
                    }
                }
                .help(access.detail)
            }
        } label: {
            HStack(spacing: BurinSpacing.xs) {
                Text(conversation.assistantAccessTitle)
                Image(systemName: "chevron.down")
                    .font(.burin(BurinFontSize.micro, weight: .medium))
            }
            .burinQuietChip()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(runtime.isProcessing || conversation.admittingTurn)
        .help(conversation.assistantAccessDetail)
        .accessibilityLabel("Turn access")
        .accessibilityValue(conversation.assistantAccessTitle)
        .accessibilityHint("The access limit stays fixed while the assistant is running.")
        .accessibilityIdentifier("assistant-turn-access")
    }
}
