import BurinCore
import SwiftUI

/// Settings > Agent: whether a rewind shows its preview first. The preview's
/// "Don't show this again" box writes the same setting.
struct RewindSettingsRow: View {
    @State private var confirmation = RewindSettings.load().confirmation
    @State private var saveProblem: String?

    var body: some View {
        SettingsLabeledSegmentedPicker(
            title: SettingsRegistry.rewindConfirmation.title,
            help: SettingsRegistry.rewindConfirmation.help,
            selection: $confirmation
        ) {
            Text(L10n.Rewind.askFirst).tag(RewindConfirmation.preview)
            Text(L10n.Rewind.withFiles).tag(RewindConfirmation.conversationAndFiles)
            Text(L10n.Rewind.conversationOnly).tag(RewindConfirmation.conversationOnly)
        } footer: {
            if let saveProblem {
                Text(saveProblem).font(.caption).foregroundColor(BurinColors.warning)
            }
        }
        .onChange(of: confirmation) { _, newValue in
            do {
                try RewindSettings.update { $0.confirmation = newValue }
                saveProblem = nil
            } catch {
                saveProblem = L10n.Rewind.settingSaveFailed(error.localizedDescription)
            }
        }
        .onAppear { confirmation = RewindSettings.load().confirmation }
        .settingsSearchAnchor(SettingsRegistry.rewindConfirmation)
    }
}
