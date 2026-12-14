//
//  PersonaDetailView.swift
//  BurinApp
//
//  Right-pane detail view for the persona manager — renders every manifest
//  field that the spec calls out: triggers, tools, autonomy, budgets, model
//  policy, handoffs, context packs, evals, receipts, fixtures. Risky
//  capabilities and side effects get their own emphasised section so they
//  are not lost in the body.
//

import SwiftUI
import BurinCore

struct PersonaDetailView: View {
    let manifest: PersonaManifest
    let onInstall: () -> Void
    let onUninstall: (PersonaInstallScope) -> Void
    let onRunFixture: (PersonaFixture) -> Void
    /// Optional supervision-pane opener; only the persona manager wires it
    /// today (for personas with operator-facing surfaces like merge_captain).
    var onOpenSupervision: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if !manifest.riskyCapabilities.isEmpty {
                    riskySection
                }
                triggersSection
                policySection
                toolsSection
                handoffsSection
                contextPacksSection
                evalsSection
                receiptsSection
                fixturesSection
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: manifest.iconName)
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundColor(BurinColors.accent)
                    .frame(width: 44, height: 44)
                    .background(BurinColors.accentWash)
                    .continuousCornerRadius(BurinCornerRadius.md)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(manifest.name)
                            .font(.burin(BurinFontSize.title, weight: .semibold))
                        Text("v\(manifest.version)")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }
                    HStack(spacing: 6) {
                        PersonaPill(text: manifest.source.displayName, tone: .accent)
                        PersonaPill(text: manifest.autonomy.displayName, tone: .neutral)
                        PersonaPill(
                            text: manifest.sideEffect.displayName,
                            tone: manifest.sideEffect == .none ? .neutral : .warning
                        )
                    }
                }
                Spacer()
            }
            Text(manifest.description)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                Button(action: onInstall, label: {
                    Label("Install for repo", systemImage: "square.and.arrow.down")
                })
                .keyboardShortcut("i", modifiers: [.command])

                if let onOpenSupervision {
                    Button(action: onOpenSupervision, label: {
                        Label("Open supervision", systemImage: "rectangle.stack.badge.person.crop")
                    })
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                }

                if manifest.source == .repo {
                    Button(role: .destructive, action: { onUninstall(.repo) }, label: {
                        Label("Uninstall (repo)", systemImage: "trash")
                    })
                }
                if manifest.source == .workspace {
                    Button(role: .destructive, action: { onUninstall(.workspace) }, label: {
                        Label("Uninstall (workspace)", systemImage: "trash")
                    })
                }
            }
        }
    }

    // MARK: - Sections

    private var riskySection: some View {
        section(title: String(localized: "Risky capabilities"), systemImage: "exclamationmark.triangle.fill") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(manifest.riskyCapabilities, id: \.self) { capability in
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                            .foregroundColor(.orange)
                            .font(.system(size: 9))
                        Text(capability)
                            .font(.burin(BurinFontSize.body, weight: .medium))
                            .foregroundColor(.primary)
                    }
                }
                Text("These are the actions that can change shared state. Approve them in the install flow only when you trust the policy.")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
            }
            .padding(10)
            .background(BurinColors.warningSubtle)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    private var triggersSection: some View {
        section(title: String(localized: "Triggers"), systemImage: "bolt.horizontal.fill") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(manifest.triggers.enumerated()), id: \.offset) { _, trigger in
                    HStack(spacing: 8) {
                        Text(trigger.kind.rawValue.uppercased())
                            .font(.burin(BurinFontSize.caption, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: 70, alignment: .leading)
                        Text(trigger.label)
                            .font(.burin(BurinFontSize.body))
                        if let value = trigger.value {
                            Text(value)
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var policySection: some View {
        section(title: String(localized: "Budgets & model policy"), systemImage: "speedometer") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    if let n = manifest.budgets.maxTurns {
                        budgetCell(label: String(localized: "Turns"), value: "\(n)")
                    }
                    if let n = manifest.budgets.maxTokens {
                        budgetCell(label: String(localized: "Tokens"), value: "\(n)")
                    }
                    if let n = manifest.budgets.maxUSD {
                        budgetCell(label: String(localized: "$/run"), value: String(format: "$%.2f", n))
                    }
                }
                Text("Model: \(manifest.modelPolicy.preferred)")
                    .font(.burin(BurinFontSize.body, weight: .medium))
                if let fallback = manifest.modelPolicy.fallback {
                    Text("Fallback: \(fallback)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                Text(manifest.modelPolicy.allowOverride
                    ? "Users may override the model when installing."
                    : "Model is pinned by the persona policy.")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func budgetCell(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
            Text(value)
                .font(.burin(BurinFontSize.body, weight: .semibold))
        }
        .padding(8)
        .frame(minWidth: 60, alignment: .leading)
        .background(BurinColors.surfaceChrome)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var toolsSection: some View {
        section(title: String(localized: "Tools"), systemImage: "wrench.and.screwdriver") {
            FlowLayout(spacing: 6) {
                ForEach(manifest.tools, id: \.self) { tool in
                    PersonaPill(text: tool, tone: .neutral)
                }
            }
        }
    }

    private var handoffsSection: some View {
        section(title: String(localized: "Handoffs"), systemImage: "tray.and.arrow.up") {
            if manifest.handoffs.isEmpty {
                Text("This persona produces no typed handoffs.")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(manifest.handoffs, id: \.name) { handoff in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(handoff.name)
                                    .font(.burin(BurinFontSize.body, weight: .semibold))
                                if let schema = handoff.schemaRef {
                                    Text(schema)
                                        .font(.burin(BurinFontSize.caption))
                                        .foregroundColor(.secondary)
                                }
                            }
                            Text(handoff.description)
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var contextPacksSection: some View {
        section(title: String(localized: "Context packs"), systemImage: "books.vertical") {
            if manifest.contextPacks.isEmpty {
                Text("No context packs declared.")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(manifest.contextPacks, id: \.name) { pack in
                        HStack(alignment: .top, spacing: 8) {
                            Text(pack.name)
                                .font(.burin(BurinFontSize.body, weight: .medium))
                            Text(pack.description)
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var evalsSection: some View {
        section(title: String(localized: "Evals"), systemImage: "checkmark.seal") {
            if manifest.evals.isEmpty {
                Text("No evals listed.")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(manifest.evals, id: \.name) { eval in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(eval.name)
                                .font(.burin(BurinFontSize.body, weight: .medium))
                            Text(eval.path)
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var receiptsSection: some View {
        section(title: String(localized: "Receipts"), systemImage: "doc.text") {
            VStack(alignment: .leading, spacing: 4) {
                Text(manifest.receipts.required ? "Required after every run." : "Optional — recorded when produced.")
                    .font(.burin(BurinFontSize.body, weight: .medium))
                if !manifest.receipts.redactPaths.isEmpty {
                    Text("Redacted paths:")
                        .font(.burin(BurinFontSize.caption, weight: .semibold))
                        .foregroundColor(.secondary)
                    ForEach(manifest.receipts.redactPaths, id: \.self) { path in
                        Text(path)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private var fixturesSection: some View {
        section(title: String(localized: "Run a fixture locally"), systemImage: "play.circle") {
            if manifest.fixtures.isEmpty {
                Text("No fixtures bundled with this persona.")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(manifest.fixtures, id: \.name) { fixture in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fixture.name)
                                    .font(.burin(BurinFontSize.body, weight: .medium))
                                Text(fixture.description)
                                    .font(.burin(BurinFontSize.caption))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if let cents = fixture.estimatedCostCents {
                                Text(String(format: "≈ $%.2f", Double(cents) / 100.0))
                                    .font(.burin(BurinFontSize.caption))
                                    .foregroundColor(.secondary)
                            }
                            Button(action: { onRunFixture(fixture) }, label: {
                                Label("Run", systemImage: "play.fill")
                            })
                        }
                        .padding(8)
                        .background(BurinColors.surfaceChrome)
                        .continuousCornerRadius(BurinCornerRadius.sm)
                    }
                }
            }
        }
    }

    private func section<Content: View>(
        title: String,
        systemImage: String,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .foregroundColor(BurinColors.accent)
                Text(title)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            }
            content()
        }
    }
}

// MARK: - FlowLayout helper

/// Lightweight flow layout for the tools pill row.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : x, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x: CGFloat = bounds.minX
        var y: CGFloat = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
