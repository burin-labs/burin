//
//  ComposerSendControls.swift
//  burin
//

import SwiftUI
import BurinCore

/// The controls at the trailing edge of the composer: send guidance for local
/// runs and a separate stop action.
///
/// Hierarchy: send (idle) or stop (running) is the one filled, colored action.
/// Steering guidance joins stop while a run accepts it.
struct ComposerSendControls: View {
    /// Shared glyph size for every control in this cluster.
    static let glyphSize = BurinFontSize.iconAction
    /// Shared square box, so the controls are equal hit targets and sit on one
    /// optical line with the field's text.
    static let controlSide: CGFloat = 20
    /// Gap between composer controls, so every icon row has one rhythm.
    static let spacing: CGFloat = 8

    let isProcessing: Bool
    let canSend: Bool
    let canSteerActiveRun: Bool
    let submitHint: String
    let sendAccentColor: Color
    let onSend: () -> Void
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: Self.spacing) {
            if isProcessing {
                if canSteerActiveRun && canSend {
                    Button(action: onSend, label: {
                        Label(L10n.Steering.sendGuidance, systemImage: "arrow.up.circle.fill")
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(sendAccentColor)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .help(L10n.Steering.sendGuidanceHelp)
                    .accessibilityLabel(L10n.Steering.sendGuidance)
                    .accessibilityIdentifier("agent-mode-composer-send-guidance")
                }

                Button(action: onStop, label: {
                    Label(L10n.Steering.stopActiveRun, systemImage: "stop.circle.fill")
                        .font(.burin(BurinFontSize.caption, weight: .medium))
                        .foregroundColor(.red)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.LLMPanelExt.stopGeneration)
                .accessibilityLabel(L10n.LLMPanelExt.stopGeneration)
            } else {
                Button(action: onSend, label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.burin(Self.glyphSize))
                        .foregroundColor(canSend ? sendAccentColor : .gray)
                        .frame(width: Self.controlSide, height: Self.controlSide)
                        .contentShape(Rectangle())
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(!canSend)
                .help("Send (\(submitHint))")
                .accessibilityLabel(L10n.LLMPanelExt.sendMessage(submitHint))
            }
        }
    }
}
