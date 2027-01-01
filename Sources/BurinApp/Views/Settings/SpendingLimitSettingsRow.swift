import BurinCore
import SwiftUI

/// Settings > Agent: what a session may cost before the agent stops. The
/// terminal app's `/limit` writes the same values.
struct SpendingLimitSettingsRow: View {
    @State private var limits = AgentSettings.load().spendingLimits
    @State private var saveProblem: String?

    /// The amount in force, or the one that applies once the limit is on again.
    private var dollars: Double {
        limits.normalized.maxCostUsd ?? AgentSettings.defaultMaxCostUsd
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            SettingsControlRow(SettingsRow.spendingLimit.title, help: SettingsRow.spendingLimit.help) {
                if limits.enabled {
                    TextField(
                        SettingsRow.spendingLimit.title,
                        value: Binding(get: { dollars }, set: { save(dollars: $0) }),
                        format: .number.precision(.fractionLength(0...4))
                    )
                    .textFieldStyle(.burin)
                    .frame(maxWidth: 120)
                    Text(verbatim: "USD")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                } else {
                    Text(SettingsL10n.Agent.noSpendingLimit)
                        .foregroundColor(.secondary)
                }
                Toggle(SettingsL10n.Agent.limitSpending, isOn: Binding(get: { limits.enabled }, set: { save(enabled: $0) }))
                    .toggleStyle(.burinSwitch)
                    .labelsHidden()
            }
            if let saveProblem {
                Text(saveProblem).font(.caption).foregroundColor(BurinColors.warning)
            }
        }
        .onAppear { limits = AgentSettings.load().spendingLimits }
        .settingsSearchAnchor(SettingsRow.spendingLimit)
    }

    private func save(dollars: Double) {
        // Anything that is no amount leaves the limit as it is.
        guard dollars.isFinite, dollars > 0, dollars != self.dollars else { return }
        save { try AgentSettings.saveMaxCostUsd(dollars) }
    }

    private func save(enabled: Bool) {
        save { try AgentSettings.saveSpendingLimitsEnabled(enabled) }
    }

    private func save(_ write: () throws -> Void) {
        do {
            try write()
            saveProblem = nil
        } catch {
            saveProblem = L10n.Rewind.settingSaveFailed(error.localizedDescription)
        }
        limits = AgentSettings.load().spendingLimits
    }
}
