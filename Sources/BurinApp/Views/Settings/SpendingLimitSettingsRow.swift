import BurinCore
import SwiftUI

/// Settings > Agent: what a session may cost before the agent stops. The
/// terminal app's `/limit` writes the same values.
struct SpendingLimitSettingsRow: View {
    @State private var limits = AgentSettings.load().spendingLimits
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            SettingsControlRow(SettingsRow.spendingLimit.title, help: SettingsRow.spendingLimit.help) {
                if limits.enabled {
                    AmountField(
                        title: SettingsRow.spendingLimit.title,
                        // Or the one that applies once the limit is on again.
                        amount: limits.normalized.maxCostUsd ?? AgentSettings.defaultMaxCostUsd,
                        problem: $problem
                    ) { amount in save { try AgentSettings.saveMaxCostUsd(amount) } }
                    Text(verbatim: "USD")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                } else {
                    Text(SettingsL10n.Agent.noSpendingLimit)
                        .foregroundColor(.secondary)
                }
                Toggle(SettingsL10n.Agent.limitSpending, isOn: Binding(get: { limits.enabled }, set: { enabled in
                    save { try AgentSettings.saveSpendingLimitsEnabled(enabled) }
                }))
                .toggleStyle(.burinSwitch)
                .labelsHidden()
            }
            if let problem {
                Text(problem).font(.caption).foregroundColor(BurinColors.warning)
            }
        }
        .onAppear { limits = AgentSettings.load().spendingLimits }
        .settingsSearchAnchor(SettingsRow.spendingLimit)
    }

    private func save(_ write: () throws -> Void) {
        do {
            try write()
            problem = nil
        } catch {
            problem = L10n.Rewind.settingSaveFailed(error.localizedDescription)
        }
        limits = AgentSettings.load().spendingLimits
    }
}

/// Settings > Agent: what 1,000 inline suggestions may cost. Zero is no cap.
struct InlineCompletionCostCapRow: View {
    @State private var cap = InlineCompletionPolicy.costCapPer1kUSD()
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            SettingsControlRow(SettingsL10n.Agent.inlineCompletionCostCap) {
                AmountField(
                    title: SettingsL10n.Agent.inlineCompletionCostCap, amount: cap, allowsZero: true,
                    prompt: Text("0 (no cap)").foregroundStyle(.secondary), problem: $problem
                ) { amount in
                    InlineCompletionPolicy.setCostCapPer1kUSD(amount)
                    cap = InlineCompletionPolicy.costCapPer1kUSD()
                }
                Text("USD / 1,000 suggestions")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            if let problem {
                Text(problem).font(.caption).foregroundColor(BurinColors.warning)
            }
        }
        .onAppear { cap = InlineCompletionPolicy.costCapPer1kUSD() }
    }
}
