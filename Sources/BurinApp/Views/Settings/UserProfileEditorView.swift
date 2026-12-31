//
//  UserProfileEditorView.swift
//  burin
//
//  Settings audit panel for auto-learned planner preferences.
//

import BurinCore
import SwiftUI

struct UserProfileEditorView: View {
    @StateObject private var store = UserProfileAuditStore()

    let projectRoot: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            preferenceCard
            ProtectedProfileEditorView()
        }
    }

    private var preferenceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if let errorMessage = store.errorMessage {
                Text(errorMessage)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.danger.opacity(0.85))
            }

            lessonsRow

            if store.layers.flatMap(\.bullets).isEmpty {
                Text(SettingsL10n.UserProfile.noPreferences)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(BurinColors.textMuted)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(store.layers) { layer in
                        if !layer.bullets.isEmpty {
                            profileLayerSection(layer)
                        }
                    }
                }
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.learnedPreferences)
        .onAppear { store.refresh(projectRoot: projectRoot) }
        .onChange(of: projectRoot) { _, newValue in
            store.refresh(projectRoot: newValue)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(SettingsRow.learnedPreferences.title)
                    .font(.system(.headline))
                    .foregroundColor(BurinColors.accent)
                Text(SettingsRow.learnedPreferences.help)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted)
            }
            Spacer()
            Button(SettingsL10n.UserProfile.refresh) {
                store.refresh(projectRoot: projectRoot)
            }
            .font(.burin(BurinFontSize.label))
        }
    }

    /// The project's lessons live in one view, the workbench's Memories tab;
    /// Settings counts them and opens it rather than keeping a second copy.
    private var lessonsRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("What Burin learned about this project")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                if let lessons = store.lessons {
                    Text(String.localizedStringWithFormat(
                        String(localized: "Kept: %lld. Not kept yet: %lld."),
                        lessons.memories.filter { $0.status == .accepted }.count,
                        lessons.memories.filter { $0.status == .pending }.count
                    ))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted)
                }
            }
            Spacer(minLength: 12)
            Button(String(localized: "Open")) {
                NotificationCenter.default.post(name: .openAgentContextWorkbench, object: nil)
            }
            .font(.burin(BurinFontSize.label))
        }
    }

    private func profileLayerSection(_ layer: UserProfileLayer) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(title(for: layer.scope))
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Text(layer.path)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            ForEach(layer.bullets) { bullet in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("•")
                        .foregroundColor(BurinColors.accent)
                    Text(bullet.text)
                        .font(.burin(BurinFontSize.body))
                        .textSelection(.enabled)
                    Spacer(minLength: 12)
                    Button(SettingsL10n.UserProfile.forgetThis) {
                        store.forget(bullet: bullet.text, scope: layer.scope, projectRoot: projectRoot)
                    }
                    .font(.burin(BurinFontSize.label))
                }
            }
        }
    }

    private func title(for scope: UserProfileScope) -> String {
        switch scope {
        case .user: return SettingsL10n.UserProfile.user
        case .project: return SettingsL10n.UserProfile.project
        case .cwd: return SettingsL10n.UserProfile.cwd
        }
    }
}

@MainActor
private final class UserProfileAuditStore: ObservableObject {
    @Published var layers: [UserProfileLayer] = []
    /// Nil until read, so a slow read never counts as nothing learned.
    @Published var lessons: ProjectMemoryListing?
    @Published var errorMessage: String?

    private let profileStore = UserProfileStore()

    func refresh(projectRoot: String) {
        Task { await refreshAsync(projectRoot: projectRoot) }
    }

    func refreshAsync(projectRoot: String) async {
        let root = workspaceRoot(projectRoot)
        do {
            layers = try profileStore.loadLayers(workspaceRoot: root, cwd: root)
            let listing = try await ProjectMemoryClient(projectRoot: root).list()
            lessons = listing
            // An unreadable store is not an empty one: say the list is incomplete.
            errorMessage = listing.isComplete ? nil : listing.unavailableReason
                ?? String(localized: "Burin could not read every memory store.")
        } catch {
            layers = []
            lessons = nil
            errorMessage = error.localizedDescription
        }
    }

    func forget(bullet: String, scope: UserProfileScope, projectRoot: String) {
        let root = workspaceRoot(projectRoot)
        do {
            try profileStore.forgetBullet(scope: scope, bullet: bullet, workspaceRoot: root, cwd: root)
            refresh(projectRoot: projectRoot)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func workspaceRoot(_ projectRoot: String) -> String {
        let trimmed = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }
}
