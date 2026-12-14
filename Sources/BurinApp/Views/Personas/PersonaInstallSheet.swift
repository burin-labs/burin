//
//  PersonaInstallSheet.swift
//  BurinApp
//
//  Sheet that lets the user install a persona template into either
//  repo-local or workspace-local config, with overrides for model, budget,
//  schedule, repo scope, and an autonomy clamp.
//

import SwiftUI
import BurinCore

struct PersonaInstallSheet: View {
    let manifest: PersonaManifest
    @ObservedObject var store: PersonaManagerStore
    let onClose: () -> Void

    @State private var scope: PersonaInstallScope = .repo
    @State private var modelOverride: String = ""
    @State private var maxTurns: String = ""
    @State private var maxTokens: String = ""
    @State private var maxUSD: String = ""
    @State private var schedule: String = ""
    @State private var repoSlug: String = ""
    @State private var autonomyClamp: PersonaAutonomy?
    @State private var installError: String?
    @State private var installedPath: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: manifest.iconName)
                    .foregroundColor(BurinColors.accent)
                    .font(.system(size: 22, weight: .semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Install \(manifest.name)")
                        .font(.burin(BurinFontSize.headline, weight: .semibold))
                    Text("v\(manifest.version), \(manifest.source.displayName)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }

            scopePicker

            Form {
                labeledSection(String(localized: "Connector bindings"), content: {
                    TextField("Repo slug (owner/repo)", text: $repoSlug, prompt: Text("e.g. owner/repo"))
                })

                labeledSection(String(localized: "Model policy"), content: {
                    if manifest.modelPolicy.allowOverride {
                        TextField("Override model", text: $modelOverride, prompt: Text(manifest.modelPolicy.preferred))
                    } else {
                        Text("Pinned to \(manifest.modelPolicy.preferred)")
                            .font(.burin(BurinFontSize.body))
                            .foregroundColor(.secondary)
                    }
                })

                labeledSection(String(localized: "Budgets"), content: {
                    HStack {
                        TextField("Max turns", text: $maxTurns, prompt: Text(turnsPrompt))
                        TextField("Max tokens", text: $maxTokens, prompt: Text(tokensPrompt))
                        TextField("Max $", text: $maxUSD, prompt: Text(usdPrompt))
                    }
                })

                labeledSection(String(localized: "Schedule (cron, optional)"), content: {
                    TextField("Schedule", text: $schedule, prompt: Text("0 * * * *"))
                })

                labeledSection(String(localized: "Approval policy"), content: {
                    Picker("Autonomy ceiling", selection: $autonomyClamp) {
                        Text("Manifest default (\(manifest.autonomy.displayName))").tag(PersonaAutonomy?.none)
                        ForEach(PersonaAutonomy.allCases.filter { $0.privilegeRank <= manifest.autonomy.privilegeRank }, id: \.self) { tier in
                            Text(tier.displayName).tag(PersonaAutonomy?.some(tier))
                        }
                    }
                    .pickerStyle(.menu)
                })
            }
            .formStyle(.grouped)

            if let installError {
                Text(installError)
                    .foregroundColor(.red)
                    .font(.burin(BurinFontSize.body))
            }

            if let installedPath {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Installed at \(installedPath)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
            }

            HStack {
                Spacer()
                Button("Install", action: install)
                    .keyboardShortcut(.defaultAction)
                    .disabled(installedPath != nil)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var scopePicker: some View {
        Picker("Scope", selection: $scope) {
            ForEach(PersonaInstallScope.allCases, id: \.self) { scope in
                Text(scope.displayName).tag(scope)
            }
        }
        .pickerStyle(.segmented)
    }

    private var turnsPrompt: String {
        manifest.budgets.maxTurns.map(String.init) ?? "—"
    }
    private var tokensPrompt: String {
        manifest.budgets.maxTokens.map(String.init) ?? "—"
    }
    private var usdPrompt: String {
        manifest.budgets.maxUSD.map { String(format: "%.2f", $0) } ?? "—"
    }

    @ViewBuilder
    private func labeledSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(.secondary)
            content()
        }
    }

    private func install() {
        installError = nil
        installedPath = nil
        let overrides = PersonaInstallOverrides(
            modelOverride: modelOverride.trimmedOrNil(),
            maxTurns: Int(maxTurns),
            maxTokens: Int(maxTokens),
            maxUSD: Double(maxUSD),
            schedule: schedule.trimmedOrNil(),
            autonomyClamp: autonomyClamp,
            repoSlug: repoSlug.trimmedOrNil()
        )
        if let result = store.install(manifest, scope: scope, overrides: overrides) {
            installedPath = result.path
        } else {
            installError = store.lastError ?? "Install failed."
        }
    }
}

private extension String {
    func trimmedOrNil() -> String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
