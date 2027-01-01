import BurinCore
import SwiftUI

/// Settings > Agent: the answer to the question a chat asks about the GitHub login.
struct GitHubCliLoginRow: View {
    @State private var isAllowed = GitHubCliLoginSettings.load().decision == .allowed
    @State private var saveProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingsToggle(
                SettingsRegistry.gitHubCliLogin,
                title: CatalogCopyL10n.text(SettingsRegistry.gitHubCliLogin.title),
                subtitle: CatalogCopyL10n.text(SettingsRegistry.gitHubCliLogin.help),
                isOn: Binding(get: { isAllowed }, set: { save($0) })
            )
            if let saveProblem {
                Text(saveProblem).font(.caption).foregroundColor(BurinColors.warning)
            }
        }
        .onAppear { isAllowed = GitHubCliLoginSettings.load().decision == .allowed }
    }

    private func save(_ allowed: Bool) {
        do {
            try GitHubCliLoginSettings.save(allowed ? .allowed : .declined)
            isAllowed = allowed
            saveProblem = nil
        } catch {
            saveProblem = L10n.Rewind.settingSaveFailed(error.localizedDescription)
        }
    }
}
