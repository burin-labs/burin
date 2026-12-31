//
//  SettingsSearchChrome.swift
//  burin
//
//  Shared settings headings, rows, toggles, and search deep-link anchors.
//

import BurinCore
import SwiftUI

/// Heading of one grouped-form section. Work a section starts (loading, sheets, alerts)
/// hangs off this view, because a modifier on `Section` repeats for every row.
struct SettingsSectionHeader<Accessory: View>: View {
    let title: String
    let help: String?
    let anchor: SettingsAnchor?
    @ViewBuilder let accessory: () -> Accessory

    init(
        _ title: String, help: String? = nil, anchor: SettingsAnchor? = nil,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.title = title
        self.help = help
        self.anchor = anchor
        self.accessory = accessory
    }

    var body: some View {
        if let anchor {
            content.settingsSearchAnchor(anchor)
        } else {
            content
        }
    }

    private var content: some View {
        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                if let help, !help.isEmpty {
                    Text(help)
                        .font(.burin(BurinFontSize.label))
                        .foregroundStyle(BurinColors.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            accessory()
                .buttonStyle(.burinStandard)
                .controlSize(.small)
        }
    }
}

extension SettingsSectionHeader where Accessory == EmptyView {
    init(_ title: String, help: String? = nil, anchor: SettingsAnchor? = nil) {
        self.init(title, help: help, anchor: anchor) { EmptyView() }
    }
}

/// Title and help on the leading edge of a settings row.
struct SettingsRowLabel: View {
    let title: String
    var help: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
            if let help, !help.isEmpty {
                Text(help)
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(BurinColors.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A label with its control on the trailing edge.
struct SettingsControlRow<Control: View>: View {
    let title: String
    let help: String?
    @ViewBuilder let control: () -> Control

    init(_ title: String, help: String? = nil, @ViewBuilder control: @escaping () -> Control) {
        self.title = SettingsRow.plainTitle(title)
        self.help = help
        self.control = control
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: BurinSpacing.sm) { control() }
        } label: {
            SettingsRowLabel(title: title, help: help)
        }
    }
}

extension View {
    /// Keeps a picker at its natural width; the row already shows its name.
    func settingsPicker() -> some View {
        labelsHidden().fixedSize()
    }
}

/// A labeled switch row. Every toggle carries a search anchor: a catalog row
/// supplies its own label and help, so what is shown is what search finds.
struct SettingsToggle: View {
    let title: String
    let subtitle: String?
    let anchor: SettingsAnchor
    @Binding var isOn: Bool

    init(_ row: SettingsRow, isOn: Binding<Bool>) {
        self.title = row.title
        self.subtitle = row.help.isEmpty ? nil : row.help
        self.anchor = .row(row)
        self._isOn = isOn
    }

    /// A registry-backed toggle; the corpus localizes the descriptor's copy.
    init(_ setting: SettingDescriptor, title: String, subtitle: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        self.anchor = .setting(setting)
        self._isOn = isOn
    }

    var body: some View {
        HStack {
            SettingsRowLabel(title: title, help: subtitle)
                .frame(maxWidth: .infinity, alignment: .leading)
            // The row draws the title; the custom toggle style would draw a second copy.
            Toggle("", isOn: $isOn)
                .toggleStyle(.burinSwitch)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(title)
                .accessibilityHint(subtitle ?? "")
        }
        .settingsSearchAnchor(anchor)
    }
}

private struct SettingsHighlightedRowIDKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var settingsHighlightedRowID: String? {
        get { self[SettingsHighlightedRowIDKey.self] }
        set { self[SettingsHighlightedRowIDKey.self] = newValue }
    }
}

extension View {
    /// Stable scroll/deep-link anchor that highlights while search selects it.
    func settingsSearchAnchor(_ anchor: SettingsAnchor) -> some View {
        modifier(SettingsSearchAnchorModifier(anchor: anchor))
    }

    func settingsSearchAnchor(_ setting: SettingDescriptor) -> some View {
        settingsSearchAnchor(.setting(setting))
    }

    func settingsSearchAnchor(_ row: SettingsRow) -> some View {
        settingsSearchAnchor(.row(row))
    }

    func settingsSearchAnchor(_ anchor: SettingsAnchor, highlighted: Bool) -> some View {
        self
            .id(anchor.rowID)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                    .fill(highlighted ? BurinColors.accent.opacity(0.18) : Color.clear)
                    .padding(-BurinSpacing.xs)
                    .allowsHitTesting(false)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                    .stroke(highlighted ? BurinColors.accent.opacity(0.55) : Color.clear, lineWidth: 1)
                    .padding(-BurinSpacing.xs)
                    .allowsHitTesting(false)
            )
    }
}

private struct SettingsSearchAnchorModifier: ViewModifier {
    let anchor: SettingsAnchor
    @Environment(\.settingsHighlightedRowID) private var highlightedRowID

    func body(content: Content) -> some View {
        content.settingsSearchAnchor(anchor, highlighted: anchor.rowID == highlightedRowID)
    }
}
