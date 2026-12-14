//
//  PersonaManifestCard.swift
//  BurinApp
//
//  Manifest-driven persona card. Replaces the AgentPersonaRecipe-enum-driven
//  card so the same surface can render bundled, repo, workspace, and cloud
//  personas without enumerating them in code.
//

import SwiftUI
import BurinCore

struct PersonaManifestCard: View {
    let manifest: PersonaManifest
    var compact: Bool = false
    var actionTitle: String?
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action, label: {
            VStack(alignment: .leading, spacing: compact ? 10 : 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: manifest.iconName)
                        .font(.burin(compact ? BurinFontSize.body : BurinFontSize.bodyLarge, weight: .semibold))
                        .foregroundColor(BurinColors.accent)
                        .frame(width: 28, height: 28)
                        .background(BurinColors.accentWash)
                        .continuousCornerRadius(BurinCornerRadius.sm)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(manifest.name)
                                .font(.burin(compact ? BurinFontSize.body : BurinFontSize.bodyLarge, weight: .semibold))
                                .foregroundColor(.primary)
                            if manifest.requiresReview {
                                PersonaRiskBadge()
                            }
                        }
                        Text(manifest.description)
                            .font(.burin(compact ? BurinFontSize.caption : BurinFontSize.label))
                            .foregroundColor(.secondary)
                            .lineLimit(compact ? 2 : 3)
                    }
                }

                if !compact {
                    HStack(spacing: 6) {
                        PersonaPill(text: manifest.autonomy.displayName, tone: .neutral)
                        PersonaPill(text: manifest.sideEffect.displayName, tone: manifest.sideEffect == .none ? .neutral : .warning)
                        PersonaPill(text: manifest.source.displayName, tone: .accent)
                    }
                }

                if !compact, !manifest.tools.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(manifest.tools.prefix(4), id: \.self) { tool in
                            PersonaPill(text: tool, tone: .muted)
                        }
                        if manifest.tools.count > 4 {
                            PersonaPill(text: "+\(manifest.tools.count - 4)", tone: .muted)
                        }
                    }
                }

                Text(actionTitle ?? (compact ? "Open" : "Open in manager"))
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(BurinColors.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(compact ? 12 : 14)
            .background(BurinColors.accentWash.opacity(isHovering ? 1.0 : 0.82))
            .continuousCornerRadius(BurinCornerRadius.md)
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md)
                    .stroke(BurinColors.accentMuted.opacity(isHovering ? 0.8 : 0.55), lineWidth: 1)
            )
            .shadow(color: BurinColors.accent.opacity(isHovering ? 0.12 : 0.0), radius: 10, y: 4)
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .onHover { isHovering = $0 }
        .accessibilityLabel(manifest.name)
        .accessibilityHint("Open the \(manifest.name) persona in the manager")
    }
}

struct PersonaManifestPickerRow: View {
    let manifests: [PersonaManifest]
    var compact: Bool = false
    let onSelect: (PersonaManifest) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(manifests) { manifest in
                    PersonaManifestCard(manifest: manifest, compact: compact, action: {
                        onSelect(manifest)
                    })
                    .frame(width: compact ? 260 : 320)
                }
            }
        }
    }
}

// MARK: - Pills

enum PersonaPillTone {
    case neutral, accent, warning, muted, success
}

struct PersonaPill: View {
    let text: String
    var tone: PersonaPillTone = .neutral

    var body: some View {
        Text(text)
            .font(.burin(BurinFontSize.caption, weight: .medium))
            .foregroundColor(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(background)
            .clipShape(Capsule())
    }

    private var foreground: Color {
        switch tone {
        case .neutral, .muted: return .secondary
        case .accent: return BurinColors.accent
        case .warning: return Color.orange
        case .success: return Color.green
        }
    }

    private var background: Color {
        switch tone {
        case .neutral: return Color(nsColor: .controlBackgroundColor).opacity(0.9)
        case .muted: return Color(nsColor: .controlBackgroundColor).opacity(0.55)
        case .accent: return BurinColors.accentWash
        case .warning: return BurinColors.warningSubtle
        case .success: return Color.green.opacity(0.12)
        }
    }
}

struct PersonaRiskBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 8, weight: .bold))
            Text("REVIEW")
                .font(.burin(BurinFontSize.caption, weight: .bold))
        }
        .foregroundColor(.orange)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(BurinColors.warningSubtle)
        .clipShape(Capsule())
    }
}
