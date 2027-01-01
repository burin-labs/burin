//
//  ComposerState.swift
//  burin
//
//  The message being written. Kept apart from the pane so a typed letter
//  redraws the composer and not the conversation above it.
//

import SwiftUI

@MainActor
final class ComposerDraft: ObservableObject {
    @Published var text = ""
}

/// Owns the message being written. The draft and its mention popup do not publish
/// their changes here: `ComposerScope` observes them where they are drawn.
@MainActor
final class ComposerState: ObservableObject {
    let draft = ComposerDraft()
    let mentions = MentionAutocompleteManager()
    /// Images to send, as PNG.
    @Published var images: [Data] = []

    var textBinding: Binding<String> {
        Binding(get: { self.draft.text }, set: { self.draft.text = $0 })
    }
}

/// The part of a pane that redraws as the draft changes.
struct ComposerScope<Content: View>: View {
    @ObservedObject private var draft: ComposerDraft
    @ObservedObject private var mentions: MentionAutocompleteManager
    private let content: () -> Content

    init(_ state: ComposerState, @ViewBuilder content: @escaping () -> Content) {
        draft = state.draft
        mentions = state.mentions
        self.content = content
    }

    var body: some View { content() }
}
