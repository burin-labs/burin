//
//  BurinControlProminence.swift
//  burin
//
//  Semantic control roles for product actions. Prefer these over ad-hoc
//  `.controlSize(.small)` so primary CTAs, standard actions, compact chrome,
//  and destructive actions stay visually and accessibly distinct.
//

import SwiftUI

/// Product-facing control prominence. Maps to sizing and button chrome once
/// at this seam; call sites choose a role instead of inventing geometry.
enum BurinControlProminence: String, CaseIterable, Sendable {
    /// Primary call to action. Stronger fill hierarchy and a
    /// comfortable pointer target.
    case primary
    /// Standard product action (Sign Out, Push, Restore). Comfortable size
    /// without competing with a nearby primary CTA.
    case standard
    /// Dense toolbar / low-priority utility chrome (status-row Refresh).
    case compact
    /// Destructive action. Pair with `Button(role: .destructive)`.
    case destructive

    /// Resolved AppKit/SwiftUI control size for this role.
    var controlSize: ControlSize {
        switch self {
        case .primary, .standard, .destructive:
            return .regular
        case .compact:
            return .small
        }
    }

    /// Whether this role uses bordered chrome rather than compact toolbar chrome.
    var ownsButtonChrome: Bool {
        switch self {
        case .primary, .standard, .destructive:
            return true
        case .compact:
            return false
        }
    }

    /// Stable suffix used by visual fixture accessibility identifiers.
    var accessibilityIdentifierSuffix: String { rawValue }
}

private struct BurinControlProminenceModifier: ViewModifier {
    let prominence: BurinControlProminence

    func body(content: Content) -> some View {
        switch prominence {
        case .primary:
            content
                .buttonStyle(.burinPrimary)
                .controlSize(prominence.controlSize)
        case .standard:
            content
                .buttonStyle(.burinStandard)
                .controlSize(prominence.controlSize)
        case .compact:
            content
                .buttonStyle(BurinCompactButtonStyle())
                .controlSize(prominence.controlSize)
        case .destructive:
            content
                .buttonStyle(.burinDestructive)
                .controlSize(prominence.controlSize)
        }
    }
}

extension View {
    /// Apply a semantic control prominence role from the design system.
    func burinControl(_ prominence: BurinControlProminence) -> some View {
        modifier(BurinControlProminenceModifier(prominence: prominence))
    }
}
