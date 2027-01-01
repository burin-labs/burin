//
//  AssistantStatusBanner.swift
//  burin
//

import AppKit
import SwiftUI

/// Says that a chat has messages on their way. Most arrive before it shows.
struct LoadingMessagesLine: View {
    var text = String(localized: "Loading messages…")
    @State private var isShown = false

    var body: some View {
        Text(text)
            .font(.burin(BurinFontSize.body))
            .foregroundStyle(BurinColors.textMuted)
            .padding(.top, BurinSpacing.md)
            .opacity(isShown ? 1 : 0)
            .accessibilityHidden(!isShown)
            .task {
                try? await Task.sleep(for: .milliseconds(500))
                isShown = !Task.isCancelled
            }
    }
}

/// Says so while the saved chats are not listed yet, or cannot be. Files, editor,
/// and a new chat work meanwhile.
struct ChatListStatus: View {
    @ObservedObject var chatHistory: ChatHistoryService

    var body: some View {
        switch chatHistory.listState {
        case .loaded:
            EmptyView()
        case .loading:
            LoadingMessagesLine(text: String(localized: "Loading chats…"))
        case .unavailable:
            AssistantStatusBanner(banner: .init(
                icon: "exclamationmark.triangle",
                message: String(localized: "Your saved chats could not be loaded. They are still on this Mac, and you can start a new one."),
                color: BurinColors.warning,
                action: .init(title: String(localized: "Retry")) { chatHistory.loadInBackground() }
            ))
        }
    }
}

/// Why the chosen model cannot answer, and what to do about it. The message is
/// never cut short, and a command it names can be copied.
struct AssistantStatusBanner: View {
    let banner: LLMPanelView.BannerInfo

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
            Image(systemName: banner.icon)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundStyle(banner.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                Text(styledMessage)
                    .font(.burin(BurinFontSize.body))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if banner.action != nil || command != nil {
                    // Side by side when both names fit whole, otherwise stacked.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: BurinSpacing.sm) { actions.fixedSize() }
                        VStack(alignment: .leading, spacing: BurinSpacing.xsm) { actions }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(banner.color.opacity(0.08))
    }

    @ViewBuilder
    private var actions: some View {
        if let command {
            BurinActionButton(title: L10n.LLMPanelExt.copyCommand, systemImage: "doc.on.doc", isCompact: true) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
            .help(command)
            .accessibilityHint(command)
        }
        if let action = banner.action {
            BurinActionButton(title: action.title, isCompact: true, action: action.perform)
                .accessibilityHint(banner.message)
        }
    }

    /// Status messages write a command between backticks.
    private var styledMessage: AttributedString {
        (try? AttributedString(
            markdown: banner.message,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(banner.message)
    }

    private var command: String? { Self.command(in: styledMessage) }

    static func command(in message: AttributedString) -> String? {
        message.runs
            .first { $0.inlinePresentationIntent?.contains(.code) == true }
            .map { String(message[$0.range].characters) }
    }
}
