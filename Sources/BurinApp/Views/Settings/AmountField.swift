import Combine
import SwiftUI

/// An amount in US dollars that is saved once you are done typing. Use it for
/// amounts instead of a `TextField` with a number format, which reads one of the
/// two decimal marks as a thousands mark: 1.25 became 125 in a German region.
struct AmountField: View {
    let title: String
    /// The amount in force. The field shows it again after every change, which
    /// makes a misreading visible.
    let amount: Double
    var allowsZero = false
    var prompt: Text?
    /// Why the typed amount was not saved, for the row to show.
    @Binding var problem: String?
    let save: (Double) -> Void

    /// The amount as it is being typed; nil shows the one in force.
    @State private var typed: String?
    @FocusState private var isEditing: Bool
    @Environment(\.locale) private var locale

    /// Ways to leave the field that take no keyboard focus from it: another
    /// window, closing Settings, and quitting.
    private static let leaving = Publishers.MergeMany(
        [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSApplication.willTerminateNotification]
            .map { NotificationCenter.default.publisher(for: $0) }
    )

    var body: some View {
        TextField(title, text: Binding(get: { typed ?? shown(amount) }, set: { type($0) }), prompt: prompt)
            .textFieldStyle(.burin)
            .focused($isEditing)
            .onSubmit(saveTyped)
            .onChange(of: isEditing) { if !isEditing { saveTyped() } }
            .onReceive(Self.leaving) { if isAboutThisField($0) { saveTyped() } }
            .onDisappear(perform: saveTyped)
            .frame(maxWidth: 120)
    }

    private func shown(_ amount: Double) -> String {
        amount.formatted(.number.precision(.fractionLength(0...4)).grouping(.never).locale(locale))
    }

    private func type(_ text: String) {
        guard text != typed ?? shown(amount) else { return }
        typed = text
        problem = nil
    }

    /// Every window posts these, also ones the system opens and closes by itself.
    private func isAboutThisField(_ notification: Notification) -> Bool {
        guard let window = notification.object as? NSWindow else { return true }
        return (window.firstResponder as? NSText)?.string == typed
    }

    private func saveTyped() {
        guard let text = typed else { return }
        typed = nil
        guard let amount = Self.amount(in: text), amount > 0 || allowsZero else {
            guard !text.isEmpty else { return }
            let problem = SettingsL10n.Agent.amountNotSaved(example: shown(2.5))
            self.problem = problem
            return BurinAccessibilityAnnouncementCenter.announce(problem)
        }
        if amount != self.amount { save(amount) }
    }

    /// A dot and a comma both mark the decimals, in every region. With a second
    /// mark, or three digits after the only one, it could be thousands, and that
    /// is not guessed. After a zero it can't be.
    static func amount(in text: String) -> Double? {
        let parts = text.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
            .split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard parts.count == 1 || (parts.count == 2 && (parts[1].count != 3 || parts[0] == "0")),
              parts.joined().allSatisfy({ ("0"..."9").contains($0) }),
              let amount = Double(parts.joined(separator: ".")), amount.isFinite else { return nil }
        return amount
    }
}
