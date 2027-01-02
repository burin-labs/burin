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

    @ViewBuilder
    var keybindingsSection: some View {
        Section {
            if let error = keybindingsManager.errorMessage {
                Text(error).foregroundColor(BurinColors.warning)
            }
            ForEach(Array(keybindingsManager.inactiveEntries.enumerated()), id: \.offset) { _, inactive in
                Text(SettingsL10n.Keybindings.inactiveEntry(inactive))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.warning)
            }
            let categories = Dictionary(grouping: KeybindingAction.allCases, by: \.category)
            ForEach(KeybindingAction.Category.allCases, id: \.self) { category in
                if let actions = categories[category], !actions.isEmpty {
                    Text(category.rawValue)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(BurinColors.textMuted)
                    ForEach(actions, id: \.self) { keybindingRow($0) }
                }
            }
        } header: {
            SettingsSectionHeader(SettingsRow.keyboardShortcuts.title, anchor: .row(.keyboardShortcuts)) {
                Button(SettingsL10n.Keybindings.editJSON) { revealKeybindingsFile() }
                Button(L10n.Settings.resetToDefaults) { keybindingsManager.resetToDefaults() }
            }
            .onAppear { keybindingsManager.reloadFromDisk() }
            .onDisappear { stopRecording() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                keybindingsManager.reloadFromDisk()
            }
        }
    }

    private func keybindingRow(_ action: KeybindingAction) -> some View {
        SettingsControlRow(action.displayName) {
            if recordingAction == action {
                Text(SettingsL10n.Keybindings.pressAKey)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(BurinColors.warning)
                Button(L10n.Common.cancel) { stopRecording() }
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
            } else {
                let shortcuts = keybindingsManager.bindings.filter { $0.action == action }
                Text(shortcuts.isEmpty ? SettingsL10n.Keybindings.unassigned
                     : shortcuts.map(\.displayString).joined(separator: ", "))
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(shortcuts.isEmpty ? BurinColors.textMuted : .primary)
                Button(SettingsL10n.Keybindings.remap) { startRecording(for: action) }
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
            }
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

    @ViewBuilder
    var mcpServersSection: some View {
        Section {
            ForEach(mcpStore.preconfiguredServers) { server in
                preconfiguredServerRow(server)
            }
        } header: {
            SettingsSectionHeader(
                SettingsRow.mcpServers.title,
                help: SettingsRow.mcpServers.help,
                anchor: .row(.mcpServers)
            ) {
                Button(SettingsL10n.MCP.connectAll) { Task { await mcpConnections.connectAll(projectRoot: conversation.projectRoot) } }
                    .disabled(!hasConnectableMCPServers)
                    .help(SettingsL10n.MCP.connectAllHelp)
                Button(SettingsL10n.MCP.addStdioServer) {
                    editingMCPServer = MCPServerConfig()
                    showMCPEditor = true
                }
            }
            .task(id: conversation.projectRoot) {
                mcpStore.showServers(of: conversation.projectRoot)
                await mcpStore.loadPreconfiguredServers(projectRoot: conversation.projectRoot)
                await mcpConnections.refreshCatalog(projectRoot: conversation.projectRoot)
            }
            .sheet(isPresented: $showMCPEditor) {
                if let server = editingMCPServer {
                    MCPServerEditorView(
                        config: server,
                        projectRoot: conversation.projectRoot,
                        onSave: { updated in
                            mcpStore.saveUserServer(updated, projectRoot: conversation.projectRoot)
                            showMCPEditor = false
                        },
                        onCancel: { showMCPEditor = false }
                    )
                }
            }
        }

        if !mcpStore.servers.isEmpty {
            Section {
                ForEach(mcpStore.servers) { server in
                    mcpServerRow(server)
                }
            } header: {
                SettingsSectionHeader(SettingsL10n.MCP.customServers)
            }
        }

        connectorRecoveryDashboard
        mcpCatalogDashboard
        oauthRedirectURIsSection
    }

    @ViewBuilder
    private var mcpCatalogDashboard: some View {
        Section {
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
        } header: {
            SettingsSectionHeader(
                SettingsL10n.MCP.mcpCatalog,
                help: mcpConnections.catalog.defaultEnabled
                    ? SettingsL10n.MCP.catalogDefaultOn
                    : SettingsL10n.MCP.catalogDefaultOff
            ) {
                if mcpConnections.catalogIsLoading {
                    ProgressView()
                        .accessibilityLabel(SettingsL10n.MCP.catalogLoading)
                }
                Button(SettingsL10n.MCP.refresh) {
                    Task { await mcpConnections.refreshCatalog(projectRoot: conversation.projectRoot) }
                }
                .help(SettingsL10n.MCP.refreshCatalog)
            }
        }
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
        Section {
            SettingsControlRow(SettingsL10n.MCP.localRedirectURI) {
                Text(mcpConnections.localRedirectURI)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .textSelection(.enabled)
                    .foregroundColor(BurinColors.textMuted)
                Button(SettingsL10n.MCP.copy) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(mcpConnections.localRedirectURI, forType: .string)
                }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            }
        } header: {
            SettingsSectionHeader(SettingsL10n.MCP.oauthRedirectURIs, help: SettingsL10n.MCP.redirectURIHelp)
        }
    }

    @ViewBuilder
    private var connectorRecoveryDashboard: some View {
        if !mcpConnections.connectorRecoveryRows.isEmpty || mcpConnections.connectorRecoveryError != nil {
            Section {
                if let error = mcpConnections.connectorRecoveryError {
                    Text(error)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.warning)
                }

                ForEach(mcpConnections.connectorRecoveryRows) { row in
                    connectorRecoveryRow(row)
                }
            } header: {
                SettingsSectionHeader(SettingsL10n.MCP.connectorHealth) {
                    Button(SettingsL10n.MCP.refresh) {
                        Task {
                            await mcpConnections.refreshConnectorRecovery(projectRoot: conversation.projectRoot)
                        }
                    }
                }
            }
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
                            projectRoot: conversation.projectRoot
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
                    SecureField("\(row.name) key", text: credentialInput, prompt: Text("\(row.name) key").foregroundStyle(.secondary))
                        .textFieldStyle(.burin)
                    Button("Save securely") {
                        let credential = credentialInput.wrappedValue
                        let account = mcpConnections.pendingConnectorCredentialAccount(for: row.id)?.rawValue
                        let submit: @MainActor () async -> Void = {
                            connectorCredentialInputs.removeValue(forKey: row.id)
                            _ = await mcpConnections.submitConnectorCredential(
                                connector: row.id,
                                value: credential,
                                projectRoot: conversation.projectRoot
                            )
                        }
                        Task {
                            // Without an account nothing can be saved, and submitting shows the row's error.
                            guard let account else { return await submit() }
                            await keyGuard.save(credential, account: account, name: row.name, store: submit)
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
                            Task { await mcpConnections.connect(server, projectRoot: conversation.projectRoot) }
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
                            Task { await mcpConnections.connect(server, projectRoot: conversation.projectRoot) }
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
                            Task { await mcpConnections.disconnect(configured, projectRoot: conversation.projectRoot) }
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
                Button(action: { Task { await mcpConnections.connect(server, projectRoot: conversation.projectRoot) } }, label: {
                    Image(systemName: server.connectionState == .connected ? "arrow.clockwise" : "link")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.accent)
                }).buttonStyle(.plain)
                  .plainButtonHover()
            }

            if server.transport == .http {
                Button(action: { Task { await mcpConnections.disconnect(server, projectRoot: conversation.projectRoot) } }, label: {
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
    }

    // MARK: - About

    var aboutSection: some View {
        Section {
            SettingsControlRow(SettingsL10n.MCP.version) {
                Text(SettingsL10n.MCP.versionValue)
                    .foregroundColor(BurinColors.textMuted)
            }
        } header: {
            SettingsSectionHeader(SettingsRow.about.title, anchor: .row(.about))
        }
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
