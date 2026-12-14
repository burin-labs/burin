//
//  AmbientAdvisorView.swift
//  BurinApp
//
//  Opt-in single-tip ambient advisor overlay.
//

import SwiftUI
import BurinCore

struct AmbientAdvisorTipView: View {
    let tip: AmbientAdvisorTip
    let onAction: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lightbulb.max")
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    .foregroundColor(.yellow)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(tip.title)
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(2)

                        Spacer(minLength: 8)

                        Text("\(Int((tip.confidence * 100).rounded()))%")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }

                    Text(tip.message)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(tip.source)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary.opacity(0.8))
                        .lineLimit(1)
                }

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .help("Dismiss tip")
                .accessibilityLabel("Dismiss ambient advisor tip")
                .accessibilityIdentifier("AmbientAdvisor.Dismiss")
            }

            HStack {
                Spacer()
                Button(action: onAction) {
                    Label(tip.actionTitle, systemImage: "arrow.right.circle.fill")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                }
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
                .accessibilityIdentifier("AmbientAdvisor.Action")
            }
        }
        .padding(12)
        .frame(width: 320, alignment: .leading)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("AmbientAdvisor.Tip")
    }
}

struct AmbientAdvisorLayer: View {
    @ObservedObject var controller: AmbientAdvisorController
    let onAction: (AmbientAdvisorTipAction) -> Void

    var body: some View {
        if let tip = controller.currentTip {
            VStack {
                HStack {
                    Spacer()
                    AmbientAdvisorTipView(
                        tip: tip,
                        onAction: {
                            controller.acceptCurrentTip(perform: onAction)
                        },
                        onDismiss: {
                            controller.dismissCurrentTip()
                        }
                    )
                    .padding(.top, 44)
                    .padding(.trailing, 18)
                }
                Spacer()
            }
            .transition(.move(edge: .trailing).combined(with: .opacity))
            .animation(.easeInOut(duration: 0.18), value: tip.id)
        }
    }
}

#Preview {
    AmbientAdvisorTipView(
        tip: AmbientAdvisorTip(
            id: "preview",
            title: "Refresh project context",
            message: "Directory context has drifted. Review it before starting another agent run.",
            actionTitle: "Review Context",
            action: .openContextWorkbench,
            source: "Project context readiness",
            confidence: 0.93,
            priority: 90,
            createdAt: Date()
        ),
        onAction: {},
        onDismiss: {}
    )
    .padding()
}
