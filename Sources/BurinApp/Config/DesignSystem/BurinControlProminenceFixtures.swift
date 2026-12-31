//
//  BurinControlProminenceFixtures.swift
//  burin
//
//  Stable visual catalog for semantic control roles.
//  Identifiers are fixed for accessibility and visual regression checks.
//

import SwiftUI

/// Fixture gallery covering every semantic control role.
struct BurinControlProminenceFixtures: View {
    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.md) {
            Text("Control prominence")
                .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            HStack(spacing: BurinSpacing.sm) {
                Button("Continue") {}
                    .burinControl(.primary)
                    .accessibilityIdentifier(Self.id(.primary))

                Button("Cancel") {}
                    .burinControl(.standard)
                    .accessibilityIdentifier(Self.id(.standard))

                Button("Refresh") {}
                    .burinControl(.compact)
                    .accessibilityIdentifier(Self.id(.compact))

                Button("Delete", role: .destructive) {}
                    .burinControl(.destructive)
                    .accessibilityIdentifier(Self.id(.destructive))

                Button("Unavailable") {}
                    .burinControl(.standard)
                    .disabled(true)
                    .accessibilityIdentifier(Self.idDisabled)
            }

            Grid(horizontalSpacing: BurinSpacing.md, verticalSpacing: BurinSpacing.md) {
                ForEach(Self.roles, id: \.name) { row in
                    GridRow {
                        ForEach(Self.interactions, id: \.name) { state in
                            BurinButtonChrome(role: row.role, interaction: state.interaction) {
                                Text(verbatim: "\(row.name) \(state.name)")
                            }
                        }
                    }
                }
            }
            .accessibilityHidden(true)
        }
        .padding(BurinSpacing.lg)
        .accessibilityIdentifier(Self.rootID)
    }

    /// Every state side by side, because a still image cannot hover, press, or tab.
    private static let roles: [(name: String, role: BurinButtonStyle.Role)] = [
        ("Primary", .primary), ("Standard", .standard), ("Destructive", .destructive),
        ("Quiet", .quiet(isSelected: false)), ("Selected", .quiet(isSelected: true))
    ]
    private static let interactions: [(name: String, interaction: BurinButtonInteraction)] = [
        ("rest", .init()), ("hover", .init(isHovered: true)), ("press", .init(isPressed: true)),
        ("focus", .init(isFocused: true)), ("disabled", .init(isEnabled: false))
    ]

    static let rootID = "fixture.controlProminence.root"
    static let idDisabled = "fixture.control.disabled"

    static func id(_ prominence: BurinControlProminence) -> String {
        "fixture.control.\(prominence.accessibilityIdentifierSuffix)"
    }
}

#if DEBUG
#Preview("Control prominence fixtures") {
    BurinControlProminenceFixtures()
        .frame(width: 860)
}
#endif
