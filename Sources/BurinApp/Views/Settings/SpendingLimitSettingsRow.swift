import BurinCore
import Combine
import SwiftUI

/// Settings > Agent: what a session may cost before the agent stops. The
/// terminal app's `/limit` writes the same values.
struct SpendingLimitSettingsRow: View {
    @State private var limits = AgentSettings.load().spendingLimits
    @State private var saveProblem: String?
    /// The amount as it is being typed; nil shows the saved one.
    @State private var typed: String?
    @FocusState private var isEditing: Bool
    @Environment(\.locale) private var locale

    /// Ways to leave the field that take no keyboard focus from it: another
    /// window, closing Settings, and quitting.
    private static let leaving = Publishers.MergeMany(
        [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSApplication.willTerminateNotification]
            .map { NotificationCenter.default.publisher(for: $0) }
    )

    /// The amount in force, or the one that applies once the limit is on again.
    private var dollars: Double {
        limits.normalized.maxCostUsd ?? AgentSettings.defaultMaxCostUsd
    }

    private func shown(_ amount: Double) -> String {
        amount.formatted(.number.precision(.fractionLength(0...4)).grouping(.never).locale(locale))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            SettingsControlRow(SettingsRow.spendingLimit.title, help: SettingsRow.spendingLimit.help) {
                if limits.enabled {
                    TextField(
                        SettingsRow.spendingLimit.title,
                        text: Binding(get: { typed ?? shown(dollars) }, set: { type($0) })
                    )
                    .textFieldStyle(.burin)
                    .focused($isEditing)
                    .onSubmit(saveTyped)
                    .onChange(of: isEditing) { if !isEditing { saveTyped() } }
                    .onReceive(Self.leaving) { if isAboutThisField($0) { saveTyped() } }
                    .onDisappear(perform: saveTyped)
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

    private func type(_ text: String) {
        guard text != typed ?? shown(dollars) else { return }
        typed = text
        saveProblem = nil
    }

    /// Every window posts these, also ones the system opens and closes by itself.
    private func isAboutThisField(_ notification: Notification) -> Bool {
        guard let window = notification.object as? NSWindow else { return true }
        return (window.firstResponder as? NSText)?.string == typed
    }

    /// Saves once you are done, so no agent starts with half an amount. The field
    /// then shows the amount in force, which makes a misreading visible.
    private func saveTyped() {
        guard let text = typed else { return }
        typed = nil
        guard let amount = Self.amount(in: text) else {
            guard !text.isEmpty else { return }
            let problem = SettingsL10n.Agent.spendingLimitNotSaved(example: shown(2.5))
            saveProblem = problem
            return BurinAccessibilityAnnouncementCenter.announce(problem)
        }
        guard amount != dollars else { return }
        save { try AgentSettings.saveMaxCostUsd(amount) }
    }

    /// A dot and a comma both mark the decimals, in every region: the system's
    /// number field reads one of them as a thousands mark, and 1.25 became 125.
    /// With a second mark, or three digits after the only one, it could be
    /// thousands, and that is not guessed.
    static func amount(in text: String) -> Double? {
        let parts = text.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
            .split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard parts.count == 1 || (parts.count == 2 && parts[1].count != 3),
              parts.joined().allSatisfy({ ("0"..."9").contains($0) }),
              let amount = Double(parts.joined(separator: ".")), amount.isFinite, amount > 0 else { return nil }
        return amount
    }

    private func save(enabled: Bool) {
        saveTyped()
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
