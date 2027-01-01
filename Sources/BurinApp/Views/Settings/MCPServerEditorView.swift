//
//  MCPServerEditorView.swift
//  burin
//
//  Editor for MCP server configs, covering both local stdio servers and
//  remote HTTP MCP servers with optional OAuth client overrides.
//

import SwiftUI

struct MCPServerEditorView: View {
    let projectRoot: String
    let onSave: (MCPServerConfig) -> Void
    let onCancel: () -> Void

    @State private var draft: MCPServerEditorDraft
    @State private var isDiscovering = false

    init(
        config: MCPServerConfig,
        projectRoot: String,
        onSave: @escaping (MCPServerConfig) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.projectRoot = projectRoot
        self.onSave = onSave
        self.onCancel = onCancel
        _draft = State(initialValue: MCPServerEditorDraft(config: config))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(SettingsL10n.MCP.server)
                .font(.system(.headline))

            // Name
            VStack(alignment: .leading, spacing: 4) {
                Text(SettingsL10n.MCP.name).font(.burin(BurinFontSize.body, weight: .medium))
                TextField(SettingsL10n.MCP.namePlaceholder, text: $draft.config.name)
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.bodyLarge))
            }

            if draft.inferredTransport == .stdio {
                VStack(alignment: .leading, spacing: 4) {
                    Text(SettingsL10n.MCP.command).font(.burin(BurinFontSize.body, weight: .medium))
                    TextField(SettingsL10n.MCP.commandPlaceholder, text: $draft.config.command)
                        .textFieldStyle(.burin)
                        .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(SettingsL10n.MCP.argumentsPerLine).font(.burin(BurinFontSize.body, weight: .medium))
                    TextEditor(text: $draft.argsText)
                        .font(.burin(BurinFontSize.body, design: .monospaced))
                        .frame(height: 60)
                        .overlay(
                            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                                .stroke(BurinColors.borderSubtle, lineWidth: 1)
                        )
                        .continuousCornerRadius(BurinCornerRadius.sm)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(SettingsL10n.MCP.environmentVariables).font(.burin(BurinFontSize.body, weight: .medium))
                        Spacer()
                        Button(action: { draft.addEnvironmentVariable() }, label: {
                            Image(systemName: "plus").font(.burin(BurinFontSize.label))
                        }).buttonStyle(.plain)
                          .plainButtonHover()
                    }
                    ForEach($draft.envPairs) { $pair in
                        HStack(spacing: 4) {
                            TextField("KEY", text: $pair.key)
                            .textFieldStyle(.burin)
                            .font(.burin(BurinFontSize.body))
                            .frame(width: 120)

                            Text("=").foregroundColor(BurinColors.textMuted)

                            TextField("value", text: $pair.value)
                            .textFieldStyle(.burin)
                            .font(.burin(BurinFontSize.body))

                            Button(action: { draft.removeEnvironmentVariable(id: pair.id) }, label: {
                                Image(systemName: "minus.circle").font(.burin(BurinFontSize.label)).foregroundColor(BurinColors.danger)
                            }).buttonStyle(.plain)
                              .plainButtonHover()
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(SettingsL10n.MCP.url).font(.burin(BurinFontSize.body, weight: .medium))
                    HStack(spacing: 8) {
                        TextField(SettingsL10n.MCP.urlPlaceholder, text: $draft.config.url)
                            .textFieldStyle(.burin)
                            .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                        Button(action: discoverServer, label: {
                            if isDiscovering {
                                ProgressView()
                                    .controlSize(.small)
                                    .accessibilityLabel(SettingsL10n.MCP.discovering)
                            } else {
                                Label(SettingsL10n.MCP.discover, systemImage: "magnifyingglass")
                            }
                        })
                        .frame(minWidth: 108)
                        .disabled(isDiscovering || draft.config.url.mcpNilIfBlank == nil)
                        .help(SettingsL10n.MCP.discoveryHelp)
                    }
                }

                DisclosureGroup(isExpanded: $draft.advancedOAuthExpanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(SettingsL10n.MCP.oauthClientId) (\(SettingsL10n.MCP.optional))")
                                .font(.burin(BurinFontSize.body, weight: .medium))
                            TextField(SettingsL10n.MCP.oauthClientId, text: $draft.config.clientId)
                                .textFieldStyle(.burin)
                                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(SettingsL10n.MCP.oauthClientSecret) (\(SettingsL10n.MCP.optional))")
                                .font(.burin(BurinFontSize.body, weight: .medium))
                            SecureField(SettingsL10n.MCP.oauthClientSecret, text: $draft.config.clientSecret)
                                .textFieldStyle(.burin)
                                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                            if draft.config.clientSecretID.mcpNilIfBlank != nil {
                                Text(SettingsL10n.MCP.oauthClientSecretStored)
                                    .font(.burin(BurinFontSize.label))
                                    .foregroundColor(BurinColors.textMuted)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(SettingsL10n.MCP.oauthSecretReference) (\(SettingsL10n.MCP.optional))")
                                .font(.burin(BurinFontSize.body, weight: .medium))
                            TextField("mcp/server-client-secret", text: $draft.config.clientSecretID)
                                .textFieldStyle(.burin)
                                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(SettingsL10n.MCP.oauthScopes) (\(SettingsL10n.MCP.optional))")
                                .font(.burin(BurinFontSize.body, weight: .medium))
                            TextField("read write", text: $draft.config.oauthScopes)
                                .textFieldStyle(.burin)
                                .font(.burin(BurinFontSize.bodyLarge))
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Text(SettingsL10n.MCP.advanced)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                }
            }

            if let error = draft.validationError {
                Text(error).font(.burin(BurinFontSize.label)).foregroundColor(BurinColors.danger)
            }

            // Actions
            HStack {
                Spacer()
                Button(SettingsL10n.MCP.cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(SettingsL10n.MCP.save) { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 420)
    }

    private func save() {
        let config = draft.materializedConfig()
        if let error = MCPConfigStore.shared.validate(config) {
            draft.validationError = error
            return
        }
        onSave(config)
    }

    private func discoverServer() {
        guard let url = draft.config.url.mcpNilIfBlank else {
            draft.validationError = SettingsL10n.MCP.invalidServerURL
            return
        }
        draft.validationError = nil
        isDiscovering = true
        Task {
            do {
                let descriptor = try await MCPConnectionService.shared.discoverServer(url: url, projectRoot: projectRoot)
                await MainActor.run {
                    draft.applyDiscovery(descriptor)
                    isDiscovering = false
                }
            } catch {
                await MainActor.run {
                    draft.validationError = error.localizedDescription
                    isDiscovering = false
                }
            }
        }
    }
}
