//
//  SettingsView+Tools.swift
//  burin
//
//  Settings sections: MCP servers, keybindings, about, and helper functions.
//

import AppKit
import SwiftUI
import BurinCore

extension SettingsView {

    // MARK: - Keybindings

    var keybindingsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Spacer()

                Button(SettingsL10n.Keybindings.editJSON) {
                    revealKeybindingsFile()
                }
                .font(.burin(BurinFontSize.label))

                Button(L10n.Settings.resetToDefaults) {
                    keybindingsManager.resetToDefaults()
                }
                .font(.burin(BurinFontSize.label))
            }

            if let error = keybindingsManager.errorMessage {
                Text(error).foregroundColor(BurinColors.warning)
            }
            ForEach(Array(keybindingsManager.inactiveEntries.enumerated()), id: \.offset) { _, inactive in
                Text(SettingsL10n.Keybindings.inactiveEntry(inactive))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.warning)
            }

            let categories = Dictionary(grouping: KeybindingAction.allCases, by: \.category)
            ForEach(["Editor", "Navigation", "Files", "System", "AI"], id: \.self) { category in
                if let actions = categories[category], !actions.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(category)
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                            .foregroundColor(BurinColors.textMuted)
                            .padding(.top, 4)

                        ForEach(actions, id: \.self) { action in
                            HStack {
                                Text(action.displayName)
                                    .font(.burin(BurinFontSize.body))
                                    .frame(width: 200, alignment: .leading)

                                Spacer()

                                if recordingAction == action {
                                    Text(SettingsL10n.Keybindings.pressAKey)
                                        .font(.burin(BurinFontSize.body, weight: .medium))
                                        .foregroundColor(BurinColors.warning)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(BurinColors.warning.opacity(0.12))
                                        .continuousCornerRadius(BurinCornerRadius.sm)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: BurinCornerRadius.sm)
                                                .stroke(BurinColors.warning.opacity(0.4), lineWidth: 1)
                                        )

                                                                        Button(action: { stopRecording() }, label: {
                                        Text(L10n.Common.cancel)
                                            .font(.burin(BurinFontSize.label))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .contentShape(Rectangle())
                                    })
                                    .buttonStyle(.plain)
                                    .plainButtonHover()
                                    .frame(width: 70)
                                } else {
                                    let shortcuts = keybindingsManager.bindings.filter { $0.action == action }
                                    Text(shortcuts.isEmpty ? SettingsL10n.Keybindings.unassigned
                                         : shortcuts.map(\.displayString).joined(separator: ", "))
                                        .font(.burin(BurinFontSize.body, weight: .medium))
                                        .foregroundColor(BurinColors.accent)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(BurinColors.accent.opacity(0.08))
                                        .continuousCornerRadius(BurinCornerRadius.sm)
                                        .frame(minWidth: 80, alignment: .center)

                                                                        Button(action: { startRecording(for: action) }, label: {
                                        Text(SettingsL10n.Keybindings.remap)
                                            .font(.burin(BurinFontSize.label))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .contentShape(Rectangle())
                                            .background(BurinColors.surfaceSubtle)
                                            .continuousCornerRadius(BurinCornerRadius.sm)
                                    })
                                    .buttonStyle(.plain)
                                    .plainButtonHover()
                                    .frame(width: 70)
                                }
                            }
                        }
                    }
                }
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.keyboardShortcuts)
        .onAppear { keybindingsManager.reloadFromDisk() }
        .onDisappear { stopRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            keybindingsManager.reloadFromDisk()
        }
    }

    // MARK: - MCP Servers

    /// Whether any configured HTTP MCP server is not yet connected, so the
    /// "Connect all" affordance has something to do.
    var hasConnectableMCPServers: Bool {
        mcpStore.servers.contains { server in
            server.transport == .http
                && !server.url.isEmpty
                && server.connectionState != .connected
        }
    }

    var mcpServersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(SettingsRow.mcpServers.title)
                    .font(.system(.headline))
                    .foregroundColor(BurinColors.accent)

                Spacer()

                Button(action: {
                    Task { await mcpConnections.refreshCatalog(projectRoot: conversation.projectRoot) }
                }, label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.burin(BurinFontSize.body, weight: .medium))
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(SettingsL10n.MCP.refreshCatalog)

                Button(action: {
                    Task { await mcpConnections.connectAll() }
                }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bolt.horizontal.circle")
                        Text(SettingsL10n.MCP.connectAll)
                    }
                    .font(.burin(BurinFontSize.body, weight: .medium))
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(!hasConnectableMCPServers)
                .help(SettingsL10n.MCP.connectAllHelp)

                Button(action: {
                    editingMCPServer = MCPServerConfig()
                    showMCPEditor = true
                }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                        Text(SettingsL10n.MCP.addStdioServer)
                    }
                    .font(.burin(BurinFontSize.body, weight: .medium))
                })
            }

            Text(SettingsRow.mcpServers.help)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(BurinColors.textMuted)

            mcpCatalogDashboard

            connectorRecoveryDashboard

            oauthRedirectURIsSection

            // Preconfigured cloud MCP servers
            VStack(alignment: .leading, spacing: 6) {
                Text(SettingsL10n.MCP.cloudIntegrations)
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(BurinColors.textMuted)
                    .padding(.top, 4)

                ForEach(mcpStore.preconfiguredServers) { server in
                    preconfiguredServerRow(server)
                }
            }

            // User-configured servers
            if !mcpStore.servers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(SettingsL10n.MCP.customServers)
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(BurinColors.textMuted)
                        .padding(.top, 4)

                    ForEach(mcpStore.servers) { server in
                        mcpServerRow(server)
                    }
                }
            }
        }
        .task(id: conversation.projectRoot) {
            mcpStore.loadFromConfigFile(projectRoot: conversation.projectRoot)
            await mcpStore.loadPreconfiguredServers(projectRoot: conversation.projectRoot)
            await mcpConnections.refreshCatalog(projectRoot: conversation.projectRoot)
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.mcpServers)
        .sheet(isPresented: $showMCPEditor) {
            if let server = editingMCPServer {
                MCPServerEditorView(
                    config: server,
                    onSave: { updated in
                        if mcpStore.servers.contains(where: { $0.id == updated.id }) {
                            mcpStore.updateServer(updated)
                        } else {
                            mcpStore.addServer(updated)
                        }
                        showMCPEditor = false
                    },
                    onCancel: { showMCPEditor = false }
                )
            }
        }
    }

    @ViewBuilder
    private var mcpCatalogDashboard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(SettingsL10n.MCP.mcpCatalog)
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(BurinColors.textMuted)
                Text(
                    mcpConnections.catalog.defaultEnabled
                    ? SettingsL10n.MCP.catalogDefaultOn
                    : SettingsL10n.MCP.catalogDefaultOff
                )
                .font(.burin(BurinFontSize.micro, weight: .bold))
                .foregroundColor(BurinColors.textMuted)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(BurinColors.surfaceSubtle)
                .continuousCornerRadius(BurinCornerRadius.xs)
                Spacer()
                if mcpConnections.catalogIsLoading {
                    Text(SettingsL10n.MCP.catalogLoading)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                }
            }

            if let error = mcpConnections.catalogError {
                Text(error)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.warning)
                    .lineLimit(2)
            }

            if mcpConnections.catalog.servers.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(SettingsL10n.MCP.noCatalogItems)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                    Text(SettingsL10n.MCP.noCatalogItemsHelp)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                }
                .padding(.vertical, 6)
            } else {
                Picker(SettingsL10n.MCP.server, selection: selectedMCPCatalogServerBinding) {
                    ForEach(mcpConnections.catalog.servers) { server in
                        Text(server.name).tag(server.name)
                    }
                }
                .pickerStyle(.menu)
                .settingsPicker()

                if let server = selectedMCPCatalogServer {
                    ForEach(MCPItemKind.allCases, id: \.self) { kind in
                        let items = server.items.filter { $0.kind == kind }
                        if !items.isEmpty {
                            mcpCatalogKindGroup(server: server.name, kind: kind, items: items)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var selectedMCPCatalogServerBinding: Binding<String> {
        Binding(
            get: { selectedMCPCatalogServer?.name ?? mcpConnections.catalog.servers.first?.name ?? "" },
            set: { selectedMCPCatalogServerName = $0 }
        )
    }

    private var selectedMCPCatalogServer: MCPCatalogServer? {
        if let selected = mcpConnections.catalog.servers.first(where: { $0.name == selectedMCPCatalogServerName }) {
            return selected
        }
        return mcpConnections.catalog.servers.first
    }

    private func mcpCatalogKindGroup(
        server: String,
        kind: MCPItemKind,
        items: [MCPCatalogItem]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: kind.iconName)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.textMuted)
                Text(kind.title)
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(BurinColors.textMuted)
            }
            ForEach(items) { item in
                mcpCatalogItemRow(server: server, item: item)
            }
        }
        .padding(.top, 4)
    }

    private func mcpCatalogItemRow(server: String, item: MCPCatalogItem) -> some View {
        Toggle(isOn: Binding(
            get: { item.enabled },
            set: { enabled in
                Task {
                    await mcpConnections.setCatalogItemEnabled(
                        server: server,
                        kind: item.kind,
                        name: item.name,
                        enabled: enabled,
                        projectRoot: conversation.projectRoot
                    )
                }
            }
        ), label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                if let description = item.description?.mcpNilIfBlank {
                    Text(description)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                        .lineLimit(2)
                } else if item.displayTitle != item.name {
                    Text(item.name)
                        .font(.burin(BurinFontSize.label, design: .monospaced))
                        .foregroundColor(BurinColors.textMuted)
                        .lineLimit(1)
                }
            }
        })
        .toggleStyle(.burinSwitch)
    }

    private var oauthRedirectURIsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SettingsL10n.MCP.oauthRedirectURIs)
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(BurinColors.textMuted)
                .padding(.top, 4)

            Text(SettingsL10n.MCP.redirectURIHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)

            redirectURIRow(
                title: SettingsL10n.MCP.localRedirectURI,
                value: mcpConnections.localRedirectURI
            )
        }
    }

    private func redirectURIRow(title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .frame(width: 140, alignment: .leading)
            Text(value)
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .textSelection(.enabled)
                .foregroundColor(BurinColors.textMuted)
            Spacer()
            Button(SettingsL10n.MCP.copy) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
            .font(.burin(BurinFontSize.label))
            .buttonStyle(.plain)
            .plainButtonHover()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    @ViewBuilder
    private var connectorRecoveryDashboard: some View {
        if !mcpConnections.connectorRecoveryRows.isEmpty || mcpConnections.connectorRecoveryError != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(SettingsL10n.MCP.connectorHealth)
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(BurinColors.textMuted)
                    Spacer()
                    Button(SettingsL10n.MCP.refresh) {
                        Task {
                            await mcpConnections.refreshConnectorRecovery(projectRoot: ProjectStateManager.shared.projectRoot)
                        }
                    }
                    .font(.burin(BurinFontSize.label))
                    .buttonStyle(.plain)
                    .plainButtonHover()
                }

                if let error = mcpConnections.connectorRecoveryError {
                    Text(error)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.warning)
                }

                ForEach(mcpConnections.connectorRecoveryRows) { row in
                    connectorRecoveryRow(row)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .background(BurinColors.surfaceSubtle)
            .continuousCornerRadius(BurinCornerRadius.md)
        }
    }

    private func connectorRecoveryRow(_ row: ConnectorRecoveryRow) -> some View {
        let setup = mcpConnections.connectorSetupPresentations[row.id]
        let credentialInput = Binding(
            get: { connectorCredentialInputs[row.id, default: ""] },
            set: { connectorCredentialInputs[row.id] = $0 }
        )
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(row.isUsable ? BurinColors.success : BurinColors.warning)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.name)
                            .font(.burin(BurinFontSize.body, weight: .medium))
                        Text(row.statusLabel.uppercased())
                            .font(.burin(BurinFontSize.micro, weight: .bold))
                            .foregroundColor(row.isUsable ? BurinColors.success : BurinColors.warning)
                    }
                    Text(row.detail)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted)
                        .lineLimit(2)
                    if let description = row.description, !description.isEmpty {
                        Text(description)
                            .font(.burin(BurinFontSize.micro))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Button(setup?.isBusy == true ? "Working…" : (row.isUsable ? "Reconnect" : row.actionLabel)) {
                    Task {
                        _ = await mcpConnections.beginConnectorSetup(
                            connector: row.id,
                            serviceName: row.name,
                            projectRoot: ProjectStateManager.shared.projectRoot
                        )
                    }
                }
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(row.isUsable ? BurinColors.textMuted : BurinColors.accent)
                .disabled(setup?.isBusy == true)
            }

            if let setup {
                Text(setup.message)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(setup.phase == .failed ? BurinColors.warning : .secondary)
                    .accessibilityLabel("\(row.name) setup: \(setup.message)")
            }

            if setup?.needsCredential == true {
                HStack(spacing: 8) {
                    SecureField("\(row.name) key", text: credentialInput)
                        .textFieldStyle(.burin)
                    Button("Save securely") {
                        let credential = connectorCredentialInputs.removeValue(forKey: row.id) ?? ""
                        Task {
                            _ = await mcpConnections.submitConnectorCredential(
                                connector: row.id,
                                value: credential,
                                projectRoot: ProjectStateManager.shared.projectRoot
                            )
                        }
                    }
                    .disabled(credentialInput.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(L10n.Common.cancel) {
                        connectorCredentialInputs.removeValue(forKey: row.id)
                        mcpConnections.cancelConnectorCredentialEntry(connector: row.id)
                    }
                }
                .font(.burin(BurinFontSize.label))
            }
        }
    }

    /// "Logged in as …" caption shown under a server row's status when Harn
    /// resolved an identity (harn#3350). Shared by both row kinds.
    @ViewBuilder
    private func mcpIdentityCaption(_ identity: String?) -> some View {
        if let identity, !identity.isEmpty {
            Text(SettingsL10n.MCP.connectedAs(identity))
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(BurinColors.textMuted)
                .lineLimit(1)
        }
    }

    private func preconfiguredServerRow(_ server: PreconfiguredMCPServer) -> some View {
        let configured = mcpStore.server(named: server.id, transport: .http)
        let state = configured?.connectionState ?? .disconnected
        let statusLabel = configured?.statusMessage ?? SettingsL10n.MCP.notConnected

        return HStack(spacing: 8) {
            Image(systemName: server.icon)
                .font(.burin(BurinFontSize.headline))
                .foregroundColor(BurinColors.accent)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(server.name).font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                Text(server.description)
                    .font(.burin(BurinFontSize.label)).foregroundColor(BurinColors.textMuted)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: iconName(for: state))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(color(for: state))
                    Text(statusLabel)
                        .font(.burin(BurinFontSize.label, weight: .medium))
                        .foregroundColor(color(for: state))
                }

                mcpIdentityCaption(configured?.identityString)

                HStack(spacing: 6) {
                    if state == .connected || state == .needsAuth || state == .error {
                        Button(action: {
                            Task { await mcpConnections.connect(server) }
                        }, label: {
                            HStack(spacing: 4) {
                                Image(systemName: state == .connected ? "arrow.clockwise" : "link")
                                    .font(.burin(BurinFontSize.label))
                                Text(state == .connected ? SettingsL10n.MCP.reconnect : SettingsL10n.MCP.connect)
                                    .font(.burin(BurinFontSize.body, weight: .medium))
                            }
                            .foregroundColor(BurinColors.accent)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(BurinColors.accent.opacity(0.1)).continuousCornerRadius(BurinCornerRadius.base)
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                    } else {
                        Button(action: {
                            Task { await mcpConnections.connect(server) }
                        }, label: {
                            HStack(spacing: 4) {
                                Image(systemName: "link").font(.burin(BurinFontSize.label))
                                Text(state == .connecting ? SettingsL10n.MCP.connecting : SettingsL10n.MCP.connect)
                                    .font(.burin(BurinFontSize.body, weight: .medium))
                            }
                            .foregroundColor(BurinColors.accent)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(BurinColors.accent.opacity(0.1)).continuousCornerRadius(BurinCornerRadius.base)
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .disabled(state == .connecting)
                    }

                    if let configured, configured.connectionState != .disconnected {
                        Button(action: {
                            Task { await mcpConnections.disconnect(configured) }
                        }, label: {
                            Text(SettingsL10n.MCP.disconnect)
                                .font(.burin(BurinFontSize.body, weight: .medium))
                                .foregroundColor(BurinColors.danger.opacity(0.85))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(BurinColors.diffRemoved).continuousCornerRadius(BurinCornerRadius.base)
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private func mcpServerRow(_ server: MCPServerConfig) -> some View {
        let userConfigured = mcpStore.isUserConfigured(server)
        return HStack(spacing: 8) {
            Circle()
                .fill(color(for: server.connectionState))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(server.effectiveDisplayName).font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    Text(server.transport == .http ? SettingsL10n.MCP.http : SettingsL10n.MCP.stdio)
                        .font(.burin(BurinFontSize.micro, weight: .bold))
                        .foregroundColor(server.transport == .http ? BurinColors.info : BurinColors.textMuted)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background((server.transport == .http ? BurinColors.info : BurinColors.textMuted).opacity(0.1))
                        .continuousCornerRadius(BurinCornerRadius.xs)
                }
                if server.transport == .stdio {
                    Text(server.command + " " + server.arguments.joined(separator: " "))
                        .font(.burin(BurinFontSize.label)).foregroundColor(BurinColors.textMuted).lineLimit(1)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(server.url)
                            .font(.burin(BurinFontSize.label)).foregroundColor(BurinColors.textMuted).lineLimit(1)
                        if !server.statusMessage.isEmpty {
                            Text(server.statusMessage)
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(color(for: server.connectionState))
                        }
                        mcpIdentityCaption(server.identityString)
                    }
                }
            }

            Spacer()

            if server.transport == .stdio, userConfigured {
                Button(action: { editingMCPServer = server; showMCPEditor = true }, label: {
                    Image(systemName: "pencil").font(.burin(BurinFontSize.label)).foregroundColor(BurinColors.textMuted)
                }).buttonStyle(.plain)
                  .plainButtonHover()
            } else {
                Button(action: { Task { await mcpConnections.connect(server) } }, label: {
                    Image(systemName: server.connectionState == .connected ? "arrow.clockwise" : "link")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.accent)
                }).buttonStyle(.plain)
                  .plainButtonHover()
            }

            if server.transport == .http {
                Button(action: { Task { await mcpConnections.disconnect(server) } }, label: {
                    Image(systemName: "power").font(.burin(BurinFontSize.label)).foregroundColor(BurinColors.warning)
                }).buttonStyle(.plain)
                  .plainButtonHover()
            }

            if userConfigured {
                Button(action: { mcpStore.removeServer(id: server.id) }, label: {
                    Image(systemName: "trash").font(.burin(BurinFontSize.label)).foregroundColor(BurinColors.danger.opacity(0.6))
                }).buttonStyle(.plain)
                  .plainButtonHover()
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    // MARK: - About

    var aboutSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsRow.about.title)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)
            HStack {
                Text(SettingsL10n.MCP.version)
                    .frame(width: 120, alignment: .leading)
                Text(SettingsL10n.MCP.versionValue)
                    .foregroundColor(BurinColors.textMuted)
                Spacer()
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.about)
    }

    // MARK: - MCP Action Button

    private func mcpActionButton(_ label: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.burin(BurinFontSize.label))
                Text(label)
                    .font(.burin(BurinFontSize.body, weight: .medium))
            }
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(color.opacity(0.08))
            .continuousCornerRadius(BurinCornerRadius.base)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
    }

    private func color(for state: MCPConnectionState) -> Color {
        switch state {
        case .connected: return BurinColors.success
        case .connecting: return BurinColors.info
        case .needsAuth: return BurinColors.warning
        case .error: return BurinColors.danger
        case .disconnected: return BurinColors.textMuted
        }
    }

    private func iconName(for state: MCPConnectionState) -> String {
        switch state {
        case .connected: return "checkmark.circle.fill"
        case .connecting: return "clock.arrow.circlepath"
        case .needsAuth: return "exclamationmark.circle.fill"
        case .error: return "xmark.circle.fill"
        case .disconnected: return "circle"
        }
    }

    // MARK: - Keybindings file + conflicts

    /// Open `keybindings.json` in the user's default editor. If the file doesn't
    /// exist yet, write the empty array first so the editor opens onto a valid
    /// template instead of a blank document.
    private func revealKeybindingsFile() {
        guard keybindingsManager.prepareFileForEditing() else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: keybindingsManager.keybindingsFilePath))
    }

    // MARK: - Key Recording

    private func startRecording(for action: KeybindingAction) {
        stopRecording()
        recordingAction = action

        keyRecordMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let key = CommandKey(event: event) else { return event }
            self.keybindingsManager.updateBinding(action: action, key: key.key, modifiers: key.modifierFlags)
            self.stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor = keyRecordMonitor {
            NSEvent.removeMonitor(monitor)
            keyRecordMonitor = nil
        }
        recordingAction = nil
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        if self < range.lowerBound { return range.lowerBound }
        if self > range.upperBound { return range.upperBound }
        return self == 0 ? 25 : self  // default to 25 if unset
    }
}
