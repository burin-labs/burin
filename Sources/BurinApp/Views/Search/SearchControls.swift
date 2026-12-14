import SwiftUI

struct BurinSearchField: View {
    let title: String
    @Binding var text: String
    var systemImage = "magnifyingglass"
    var focus: FocusState<Bool>.Binding?
    @FocusState private var internalFocus: Bool

    var body: some View {
        HStack(spacing: BurinSpacing.xs) {
            Image(systemName: systemImage).foregroundStyle(.secondary)
            TextField(title, text: $text)
                .textFieldStyle(.plain)
                .focused(focus ?? $internalFocus)
        }
        .font(.burin(BurinFontSize.bodyLarge))
        .padding(6)
        .background(BurinColors.surfaceChrome)
        .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
            .stroke(BurinColors.borderSubtle, lineWidth: 0.5))
    }
}

struct BurinSearchOptions: View {
    @Binding var caseSensitive: Bool
    @Binding var wholeWord: Bool
    @Binding var useRegex: Bool
    let onChange: () -> Void

    var body: some View {
        HStack(spacing: BurinSpacing.xs) {
            option("Aa", title: L10n.FindReplace.caseSensitive, help: L10n.FindReplaceChrome.matchCaseHint, value: $caseSensitive)
            option("W", title: L10n.FindReplaceExt.wholeWord, help: L10n.FindReplaceChrome.wholeWordHint, value: $wholeWord)
            option(".*", title: L10n.FindReplaceExt.regex, help: L10n.FindReplaceChrome.regexHint, value: $useRegex)
        }
    }

    private func option(_ symbol: String, title: String, help: String, value: Binding<Bool>) -> some View {
        Toggle(symbol, isOn: value)
            .toggleStyle(.burinChip)
            .buttonStyle(BurinCompactButtonStyle(isSelected: value.wrappedValue))
            .help(help)
            .accessibilityLabel(title)
            .accessibilityHint(help)
            .onChange(of: value.wrappedValue) { onChange() }
    }
}
