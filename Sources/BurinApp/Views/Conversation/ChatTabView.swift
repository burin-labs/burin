//
//  ChatTabView.swift
//  burin
//

import SwiftUI
import BurinCore

/// The chats that get a tab. Drawing a tab for every chat ever kept made each
/// redraw of the assistant slower with every chat; the menu lists them all.
enum ChatTabPage {
    static let size = 12

    /// The page holding the active chat. Choosing another tab on it moves none
    /// of them, so the last page is short rather than borrowing from the one before.
    static func range(count: Int, active: Int?) -> Range<Int> {
        let start = (active ?? 0) / size * size
        return start..<min(count, start + size)
    }
}

struct ChatTabView: View {
    let conv: SavedConversation
    let sessionMetadata: HarnSessionMetadata?
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onRename: (String) -> Void

    @State private var isEditing = false
    @State private var editText = ""

    @State private var isHovering = false
    @State private var isHoveringClose = false
    @State private var didTriggerMouseDown = false

    private let tabHeight: CGFloat = 22
    /// Long titles truncate here; the full title is in the tab's help.
    private static let maxLabelWidth: CGFloat = 160

    var body: some View {
        let _: Void = BodyCounts.note(Self.self)
        HStack(spacing: 6) {
            if isEditing {
                TextField("", text: $editText, onCommit: {
                    let trimmed = editText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        onRename(trimmed)
                    }
                    isEditing = false
                })
                .textFieldStyle(.plain)
                .frame(maxWidth: Self.maxLabelWidth)
            } else {
                tabLabel

                if let sessionMetadata, conv.lastRunRecordPath != nil {
                    HStack(spacing: 3) {
                        Image(systemName: sessionMetadata.statusIcon)
                            .font(.burin(BurinFontSize.caption))
                        Text(sessionMetadata.badgeText)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                    }
                    .foregroundColor(.secondary)
                    .padding(.trailing, 1)
                }
            }

            BurinIconButton(
                title: conv.history.source == .harnProjection ? L10n.Sessions.delete : L10n.Accessibility.closeChat,
                systemImage: "xmark",
                help: conv.history.source == .harnProjection ? L10n.Sessions.deleteMessage : L10n.Accessibility.closeChat,
                action: onClose
            )
            .opacity(isHoveringClose ? 1 : (isActive || isHovering ? 0.7 : 0.4))
            .onHover { isHoveringClose = $0 }
        }
        .frame(minHeight: tabHeight, alignment: .center)
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 2)
        .burinTabChrome(isActive: isActive, isHovered: isHovering)
        .onHover { isHovering = $0 }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !didTriggerMouseDown, !isEditing, !isHoveringClose else { return }
                    didTriggerMouseDown = true
                    onSelect()
                }
                .onEnded { _ in
                    didTriggerMouseDown = false
                }
        )
        .onTapGesture(count: 2) {
            editText = conv.title
            isEditing = true
        }
    }

    static func help(for conv: SavedConversation, sessionMetadata: HarnSessionMetadata?) -> String {
        sessionMetadata.map {
            let summary = ($0.recipeSummary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if summary.isEmpty {
                return "\(conv.title)\n\(conv.history.displayLabel)\n\($0.detailText)"
            }
            return "\(conv.title)\n\(conv.history.displayLabel)\n\($0.detailText)\n\(summary)"
        } ?? "\(conv.title)\n\(conv.history.displayLabel)"
    }

    private var tabLabel: some View {
        Text(conv.title)
            .lineLimit(1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: false)
            .frame(maxWidth: Self.maxLabelWidth, alignment: .leading)
            .help(Self.help(for: conv, sessionMetadata: sessionMetadata))
    }

}
