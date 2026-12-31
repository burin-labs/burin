//
//  SavedKeyGuard.swift
//  BurinApp
//
//  Asks before a typed key replaces one that is already saved.
//

import SwiftUI

/// The one way a typed key reaches the key store. A key that is replaced cannot
/// be recovered, so nothing is written until the person agrees.
@MainActor
final class SavedKeyGuard: ObservableObject {
    struct Question: Identifiable {
        let id = UUID()
        let title: String
        let replace: @MainActor () async -> Void
    }

    @Published var question: Question?
    private var isChecking = false
    private let credentials: BurinCredentialProviding

    init(credentials: BurinCredentialProviding) {
        self.credentials = credentials
    }

    /// Runs `store` now when no other key would be lost, or once the person agrees.
    func save(
        _ value: String, account: String, name: String, store: @escaping @MainActor () async -> Void
    ) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        let saved = await credentials.get(account)
        if credentials.didLastReadTimeOut(for: account) {
            question = Question(title: SettingsL10n.APIKeys.replaceUnreadKeyQuestion(name), replace: store)
        } else if let saved, !saved.isEmpty, saved != value.trimmingCharacters(in: .whitespacesAndNewlines) {
            question = Question(title: SettingsL10n.APIKeys.replaceSavedKeyQuestion(name), replace: store)
        } else {
            await store()
        }
    }
}

extension View {
    func asksBeforeReplacingSavedKey(_ keyGuard: SavedKeyGuard) -> some View {
        modifier(SavedKeyQuestion(keyGuard: keyGuard))
    }
}

private struct SavedKeyQuestion: ViewModifier {
    @ObservedObject var keyGuard: SavedKeyGuard

    func body(content: Content) -> some View {
        content.alert(
            keyGuard.question?.title ?? "",
            isPresented: Binding(get: { keyGuard.question != nil }, set: { if !$0 { keyGuard.question = nil } }),
            presenting: keyGuard.question
        ) { question in
            Button(SettingsL10n.APIKeys.replaceKey, role: .destructive) { Task { await question.replace() } }
            Button(SettingsL10n.APIKeys.keepSavedKey, role: .cancel) {}
        } message: { _ in
            Text(SettingsL10n.APIKeys.replaceKeyWarning)
        }
    }
}
