//
//  SessionDrawer.swift
//  burin
//

import SwiftUI

struct SessionDrawer: View {
    @ObservedObject var chatHistory: ChatHistoryService
    let shownChat: UUID?

    let onSelect: (UUID) -> Void
    let onNew: () -> Void
    let onDelete: (UUID) -> Void
    let onClose: () -> Void

    @State private var renameDrafts: [UUID: String] = [:]
    @State private var pendingDelete: SavedConversation?
    @State private var hoveredRowId: UUID?
    @FocusState private var editingRowId: UUID?

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            ChatListStatus(chatHistory: chatHistory)

            if chatHistory.conversations.isEmpty {
                if chatHistory.listState == .loaded { emptyState } else { Spacer() }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(chatHistory.conversations) { conversation in
                            sessionRow(conversation)
                            Divider()
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("dispatcher-session-drawer")
        .confirmsDeletion(of: $pendingDelete, delete: onDelete)
    }

    private var header: some View {
        HStack(spacing: BurinSpacing.sm) {
            Image(systemName: "rectangle.stack")
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .foregroundStyle(.secondary)

            Text(L10n.Sessions.title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))

            Spacer()

            Button(action: onNew, label: {
                Image(systemName: "plus")
                    .frame(width: BurinFontSize.iconPrimary, height: BurinFontSize.iconPrimary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.Sessions.new)
            .accessibilityLabel(L10n.Sessions.new)

            Button(action: onClose, label: {
                Image(systemName: "xmark")
                    .frame(width: BurinFontSize.iconPrimary, height: BurinFontSize.iconPrimary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.Sessions.close)
            .accessibilityLabel(L10n.Sessions.close)
        }
        .padding(.horizontal, BurinSpacing.lg)
        .padding(.vertical, BurinSpacing.md)
    }

    private var emptyState: some View {
        VStack(spacing: BurinSpacing.sm) {
            Image(systemName: "rectangle.stack")
                .font(.burin(BurinFontSize.iconPrimary, weight: .medium))
                .foregroundStyle(.tertiary)
            Text(L10n.Sessions.emptyTitle)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundStyle(.secondary)
            Text(L10n.Sessions.emptyHint)
                .font(.burin(BurinFontSize.label))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(BurinSpacing.xl)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.Sessions.emptyTitle)
    }

    private func sessionRow(_ conversation: SavedConversation) -> some View {
        let isActive = shownChat == conversation.id
        let isHovered = hoveredRowId == conversation.id
        let isEditing = editingRowId == conversation.id
        return VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            sessionRowHeader(
                conversation: conversation,
                isActive: isActive,
                isHovered: isHovered,
                isEditing: isEditing
            )
            sessionRowSummary(conversation: conversation)
        }
        .padding(.horizontal, BurinSpacing.lg)
        .padding(.leading, conversation.parentSessionId == nil ? 0 : BurinSpacing.md)
        .padding(.vertical, BurinSpacing.md)
        .background(isActive ? BurinColors.accentWash : (isHovered ? BurinColors.hoverFill : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredRowId = conversation.id
            } else if hoveredRowId == conversation.id {
                hoveredRowId = nil
            }
        }
    }

    private func sessionRowHeader(
        conversation: SavedConversation,
        isActive: Bool,
        isHovered: Bool,
        isEditing: Bool
    ) -> some View {
        HStack(alignment: .center, spacing: BurinSpacing.sm) {
            if conversation.parentSessionId != nil {
                Image(systemName: "arrow.turn.down.right")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel(L10n.Sessions.relatedTo(conversation.parentSessionId ?? ""))
            }
            Button(action: { onSelect(conversation.id) }, label: {
                Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(isActive ? BurinColors.accent : .secondary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.Sessions.open)
            .accessibilityLabel(L10n.Sessions.openTitle(conversation.title))

            TextField(
                L10n.Sessions.sessionNamePlaceholder,
                text: Binding(
                    get: { renameDrafts[conversation.id] ?? conversation.title },
                    set: { renameDrafts[conversation.id] = $0 }
                )
            )
            .textFieldStyle(.plain)
            .font(.burin(BurinFontSize.body, weight: isActive ? .semibold : .regular))
            .focused($editingRowId, equals: conversation.id)
            .onSubmit { commitRename(conversation) }

            // Subtle rename affordance: a pencil that fades in on hover or
            // while the field is focused. Tapping it focuses the title —
            // the title itself no longer doubles as the row-switch target.
            if isHovered || isEditing {
                Button(action: { editingRowId = conversation.id }, label: {
                    Image(systemName: "pencil")
                        .font(.burin(BurinFontSize.label))
                        .foregroundStyle(isEditing ? BurinColors.accent : BurinColors.textDimmed)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Sessions.rename)
                .accessibilityLabel(L10n.Sessions.renameTitle(conversation.title))
            }

            Button(action: { pendingDelete = conversation }, label: {
                Image(systemName: "trash")
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(.secondary)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.Sessions.delete)
            .accessibilityLabel(L10n.Sessions.deleteTitle(conversation.title))
        }
    }

    private func sessionRowSummary(conversation: SavedConversation) -> some View {
        // Summary + timestamp double as the row-switch target, so aiming
        // at the title above never triggers a session switch.
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            Text(summaryText(for: conversation))
                .font(.burin(BurinFontSize.label))
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(conversation.history.displayLabel)
                .font(.burin(BurinFontSize.caption, weight: .medium))
                .foregroundStyle(.tertiary)

            if let parentSessionId = conversation.parentSessionId {
                Text(L10n.Sessions.relatedTo(parentSessionId))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onSelect(conversation.id) }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(L10n.Sessions.openTitle(conversation.title))
    }

    private func commitRename(_ conversation: SavedConversation) {
        let title = (renameDrafts[conversation.id] ?? conversation.title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            chatHistory.renameConversation(id: conversation.id, title: title)
        }
        renameDrafts[conversation.id] = nil
        editingRowId = nil
    }

    private func summaryText(for conversation: SavedConversation) -> String {
        if let summary = conversation.dispatcherSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            return summary
        }
        if let last = conversation.messages.last(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return last.text
        }
        return L10n.Sessions.noMessages
    }
}

extension View {
    /// Asks before a saved chat and its messages are deleted.
    func confirmsDeletion(of chat: Binding<SavedConversation?>, delete: @escaping (UUID) -> Void) -> some View {
        confirmationDialog(
            chat.wrappedValue.map { L10n.Sessions.deleteTitle($0.title) } ?? L10n.Sessions.delete,
            isPresented: Binding(get: { chat.wrappedValue != nil }, set: { if !$0 { chat.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: chat.wrappedValue
        ) { chat in
            Button(L10n.Sessions.delete, role: .destructive) { delete(chat.id) }
            Button(L10n.Sessions.cancel, role: .cancel) {}
        } message: { _ in
            Text(L10n.Sessions.deleteMessage)
        }
    }
}
