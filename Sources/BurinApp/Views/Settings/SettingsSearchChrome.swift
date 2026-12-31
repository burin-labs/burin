//
//  SettingsSearchChrome.swift
//  burin
//
//  Shared settings card styling, toggles, and search deep-link anchors.
//

import BurinCore
import SwiftUI

struct SettingsSectionCard: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceChrome)
            .continuousCornerRadius(BurinCornerRadius.lg)
            .overlay {
                RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                    .strokeBorder(
                        BurinColors.boundary(.panel, increasedContrast: contrast == .increased),
                        lineWidth: 1
                    )
            }
    }
}

extension View {
    func settingsSectionCard() -> some View {
        modifier(SettingsSectionCard())
    }
}

/// One left edge for every "label, then control" settings row.
enum SettingsRowMetrics {
    static let labelWidth: CGFloat = 170
    /// Lines a note up with the controls above it.
    static let controlLeading: CGFloat = labelWidth + BurinSpacing.sm
}

extension View {
    func settingsRowLabel() -> some View {
        font(.burin(BurinFontSize.bodyLarge, weight: .medium))
            .frame(width: SettingsRowMetrics.labelWidth, alignment: .leading)
    }

    /// Keeps a picker at its natural width. A wider frame centers it, and an unhidden
    /// empty label indents it, so either one moves it off the shared edge.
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
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                }
            }
            Spacer()
            // The row draws the title; the custom toggle style would draw a second copy.
            Toggle("", isOn: $isOn)
                .toggleStyle(.burinSwitch)
                .labelsHidden()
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
