//
//  LLMPanelView+Personas.swift
//  burin
//

import SwiftUI

extension LLMPanelView {
    /// Personas are an advanced feature most new users don't need. Surface the
    /// inline picker only when opted in.
    var showsPersonasSection: Bool {
        showPersonas
    }

    /// Collapsible personas picker shown in agent mode. Lives here (an
    /// extension) rather than inline in `panelBody` to keep the main view
    /// struct under SwiftLint's body-length limit.
    @ViewBuilder
    var personasSection: some View {
        if showsPersonasSection {
            VStack(alignment: .leading, spacing: 8) {
                Button(action: { withAnimation(BurinMotion.standard) { isPersonasExpanded.toggle() } }, label: {
                    HStack(spacing: 6) {
                        Image(systemName: isPersonasExpanded ? "chevron.down" : "chevron.right")
                            .font(AgentTypography.font(9, weight: .semibold, minimum: 8))
                            .foregroundColor(.secondary)
                            .frame(width: 10)
                        Text(L10n.Personas.title)
                            .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Personas.disclosureHelp)
                .accessibilityLabel(isPersonasExpanded ? L10n.Personas.collapse : L10n.Personas.expand)

                if isPersonasExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        PersonaManifestPickerRow(
                            manifests: conversation.availablePersonas,
                            compact: true
                        ) { manifest in
                            if !conversation.entries.isEmpty {
                                newChat()
                            }
                            conversation.invokePersona(manifest)
                        }
                        Button(action: { showPersonaManager = true }, label: {
                            Label(L10n.Personas.manage, systemImage: "person.crop.square.badge.gearshape")
                                .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                        })
                        .buttonStyle(.plain)
                        .foregroundColor(BurinColors.accent)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, isPersonasExpanded ? 12 : 8)
            .background(BurinColors.surfaceSubtle)
        }
    }
}
