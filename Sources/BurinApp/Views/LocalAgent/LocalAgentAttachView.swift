//
//  LocalAgentAttachView.swift
//  burin
//
//  Native attach surface that talks to a `burin serve` server as a peer
//  client. Mirrors the inspection model exposed by `burin attach` and
//  the local browser console: sessions, recent events, pending
//  permission requests, and quick approve/deny affordances. The window
//  also surfaces server health/protocol metadata so the user can verify
//  they are talking to the expected version.
//

import SwiftUI
import AppKit
import BurinCore

struct LocalAgentAttachView: View {
    @StateObject private var manager = LocalAgentAttachManager()
    @ObservedObject private var bridge = LocalAgentAttachWindow.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            runtimeModeBar
            Divider()
            connectionBar
            Divider()
            statusBanner
            Divider()
            content
        }
        .frame(minWidth: 720, minHeight: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if let locator = bridge.pendingLocator {
                bridge.pendingLocator = nil
                manager.adoptLocator(locator)
            } else {
                manager.connect(reason: .focusReturn)
            }
        }
        .onChange(of: bridge.pendingLocator) { _, newValue in
            guard let locator = newValue else { return }
            bridge.pendingLocator = nil
            manager.adoptLocator(locator)
        }
    }

    private var runtimeModeBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Harn runtime")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Text(runtimeModeBlurb)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.gray)
            }
            Spacer()
            Picker("", selection: runtimeModeBinding) {
                Text("External (default)").tag(HarnRuntimeMode.externalServe)
                Text("In-process").tag(HarnRuntimeMode.inProcess)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.3))
    }

    private var runtimeModeBlurb: String {
        switch LocalAgentServerSettings.runtimeMode {
        case .externalServe:
            return "Long-running agent loops survive IDE quit. The IDE attaches as a peer to harn serve api."
        case .inProcess:
            return "Each agent run owns its own harn serve acp subprocess. Quitting the IDE terminates active runs."
        }
    }

    private var runtimeModeBinding: Binding<HarnRuntimeMode> {
        Binding(
            get: { LocalAgentServerSettings.runtimeMode },
            set: { LocalAgentServerSettings.runtimeMode = $0 }
        )
    }

    private var connectionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.LocalAgentAttach.descriptionHint)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.LocalAgentAttach.baseURLLabel)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                    TextField(
                        L10n.LocalAgentAttach.baseURLPlaceholder,
                        text: $manager.baseURLInput
                    )
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body))
                    .frame(minWidth: 220)
                    .onSubmit { manager.connectAndPersist() }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.LocalAgentAttach.tokenLabel)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                    SecureField(
                        L10n.LocalAgentAttach.tokenPlaceholder,
                        text: $manager.tokenInput
                    )
                    .textFieldStyle(.burin)
                    .font(.burin(BurinFontSize.body))
                    .frame(minWidth: 220)
                    .onSubmit { manager.connectAndPersist() }
                    tokenNote
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 8) {
                        Button(
                            connectButtonLabel,
                            action: { manager.connectAndPersist() }
                        )
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!manager.connectButtonEnabled)

                        Button(L10n.LocalAgentAttach.refresh) {
                            manager.refreshNow()
                        }
                        .disabled(manager.state == .idle)

                        Button(L10n.LocalAgentAttach.disconnect) {
                            manager.disconnect()
                        }
                        .disabled(manager.state == .idle)

                        if let runtime = manager.supervisedRuntime {
                            Button("Stop local server") {
                                Task { await manager.stopLocalRuntime() }
                            }
                            .help("Stop \(runtime.baseURL?.absoluteString ?? "local harn serve api"). Active sessions will be terminated.")
                        } else {
                            Button("Start local server…") {
                                startLocalRuntime()
                            }
                            .help("Launch harn serve api for the current project. The server survives IDE quit so long-running agent loops keep making progress.")
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .asksBeforeReplacingSavedKey(manager.keyGuard)
    }

    private func startLocalRuntime() {
        guard let workspace = resolveActiveWorkspace(),
              let binary = HarnVMBridge.findHarnBinary(config: HarnVMConfig())
        else {
            // No project open and no recent fallback — leave a hint in
            // the manager state so the status banner explains why the
            // button did nothing.
            Task { @MainActor in manager.surfaceLocalRuntimeUnavailableHint() }
            return
        }
        let pipeline = HarnVMBridge.resolvePipelineWithFallback(named: "mode/auto", projectRoot: workspace)
            ?? (workspace as NSString).appendingPathComponent(".harn/burin-agent.harn")
        Task {
            await manager.startLocalRuntime(
                workspaceRoot: workspace,
                pipelinePath: pipeline,
                harnBinaryPath: binary
            )
        }
    }

    private func resolveActiveWorkspace() -> String? {
        // Prefer the currently-focused window's root path (the IDE stores
        // it on the NSWindow via the SwiftUI scene), falling back to the
        // most recently opened project from RecentProjectsManager. We do
        // not invent a workspace from `NSDocumentController` — Burin's
        // editor doesn't register NSDocuments, so that path is misleading.
        if let recent = RecentProjectsManager.shared.recentProjects.first?.path,
           FileManager.default.fileExists(atPath: recent) {
            return recent
        }
        return nil
    }

    private var connectButtonLabel: String {
        switch manager.state {
        case .connected: return L10n.LocalAgentAttach.reconnect
        default: return L10n.LocalAgentAttach.connect
        }
    }

    @ViewBuilder
    private var statusBanner: some View {
        HStack(alignment: .center, spacing: 14) {
            statusIndicator
            if let health = manager.health, let version = health.version {
                metadataPill(label: L10n.LocalAgentAttach.serverHealth, value: version)
            }
            if let protocolVersion = manager.discovery?.protocolVersion {
                metadataPill(label: L10n.LocalAgentAttach.serverProtocol, value: protocolVersion)
            }
            if let focused = manager.focusedSessionID {
                metadataPill(
                    label: L10n.LocalAgentAttach.focusedSessionPrefix,
                    value: shortID(focused)
                )
            }
            Spacer()
            Text(refreshSummary)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        switch manager.state {
        case .idle:
            placeholder(L10n.LocalAgentAttach.statusIdle)
        case .error(let message):
            placeholder(message, icon: "exclamationmark.triangle.fill", iconColor: .red)
        case .connecting, .connected:
            HSplitView {
                permissionsAndSessionsColumn
                    .frame(minWidth: 320)
                eventsColumn
                    .frame(minWidth: 320)
            }
        }
    }

    private func placeholder(_ message: String, icon: String = "antenna.radiowaves.left.and.right", iconColor: Color = .secondary) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundColor(iconColor)
            Text(message)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var permissionsAndSessionsColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(L10n.LocalAgentAttach.permissionRequestsHeader, count: manager.permissionRequests.count)
            if manager.permissionRequests.isEmpty {
                emptyRow(L10n.LocalAgentAttach.noPermissionRequests)
                    .padding(12)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(manager.permissionRequests) { request in
                            permissionRow(request)
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 240)
            }
            Divider()
            sectionHeader(L10n.LocalAgentAttach.sessionsHeader, count: manager.sessions.count)
            if manager.sessions.isEmpty {
                emptyRow(L10n.LocalAgentAttach.noSessions)
                    .padding(12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(manager.sessions) { session in
                            sessionRow(session)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private var eventsColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(L10n.LocalAgentAttach.eventsHeader, count: manager.events.count)
            if manager.events.isEmpty {
                emptyRow(L10n.LocalAgentAttach.noEvents)
                    .padding(12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(manager.events) { event in
                            eventRow(event)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .semibold))
            Text("\(count)")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                .continuousCornerRadius(BurinCornerRadius.sm)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
    }

    private func emptyRow(_ message: String) -> some View {
        Text(message)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sessionRow(_ session: LocalAgentSession) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(shortID(session.id))
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .textSelection(.enabled)
                    if let status = session.status {
                        Text(status)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }
                    if manager.focusedSessionID == session.id {
                        Image(systemName: "scope")
                            .font(.system(size: 10))
                            .foregroundColor(BurinColors.accent)
                            .help(L10n.LocalAgentAttach.focusedSessionPrefix)
                    }
                }
                if let workspace = session.workspaceID {
                    Text("workspace, \(shortID(workspace))")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
                if let updated = session.updatedAt ?? session.createdAt {
                    Text(updated)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Button {
                manager.attachToConversation(session: session)
            } label: {
                Image(systemName: "arrowshape.turn.up.right")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .help(L10n.LocalAgentAttach.attachSession)
            .accessibilityLabel(L10n.LocalAgentAttach.attachSession)

            Button {
                copyToClipboard(session.id)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .help(L10n.LocalAgentAttach.copySessionID)
            .accessibilityLabel(L10n.LocalAgentAttach.copySessionID)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground(focused: manager.focusedSessionID == session.id))
        .continuousCornerRadius(BurinCornerRadius.sm)
        .contentShape(Rectangle())
        .onTapGesture { manager.focusedSessionID = session.id }
    }

    private func rowBackground(focused: Bool) -> some View {
        focused
            ? BurinColors.accentMuted
            : Color(nsColor: .controlBackgroundColor).opacity(0.35)
    }

    private func eventRow(_ event: LocalAgentEvent) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(event.type ?? "event")
                    .font(.burin(BurinFontSize.body, weight: .medium))
                if let session = event.sessionID {
                    Text("session \(shortID(session))")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    copyToClipboard(jsonPayload(event.raw))
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help(L10n.LocalAgentAttach.copyEventJSON)
                .accessibilityLabel(L10n.LocalAgentAttach.copyEventJSON)
            }
            if let timestamp = event.createdAt {
                Text(timestamp)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func permissionRow(_ request: LocalAgentPermissionRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(request.toolName ?? "permission")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                if let session = request.sessionID {
                    Text("session \(shortID(session))")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Text(request.status ?? "pending")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            if let summary = request.summary {
                Text(summary)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.primary)
                    .lineLimit(3)
            }
            HStack(spacing: 8) {
                Button(L10n.LocalAgentAttach.approve) {
                    Task { await manager.respond(toPermissionRequest: request.id, approved: true) }
                }
                .keyboardShortcut("a", modifiers: [.command])
                .buttonStyle(.burinPrimary)
                Button(L10n.LocalAgentAttach.deny) {
                    Task { await manager.respond(toPermissionRequest: request.id, approved: false) }
                }
                Spacer()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.accentMuted.opacity(0.4))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var statusIndicator: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.burin(BurinFontSize.label, weight: .medium))
        }
    }

    private var statusText: String {
        switch manager.state {
        case .idle: return L10n.LocalAgentAttach.statusIdle
        case .connecting: return L10n.LocalAgentAttach.statusConnecting
        case .connected: return L10n.LocalAgentAttach.statusConnected
        case .error(let message): return message
        }
    }

    private var statusColor: Color {
        switch manager.state {
        case .idle: return .gray
        case .connecting: return .yellow
        case .connected: return .green
        case .error: return .red
        }
    }

    private var refreshSummary: String {
        guard let date = manager.lastRefreshAt else {
            return L10n.LocalAgentAttach.neverRefreshed
        }
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        formatter.dateStyle = .none
        return "\(L10n.LocalAgentAttach.lastRefreshed): \(formatter.string(from: date))"
    }

    private func metadataPill(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
            Text(value)
                .font(.burin(BurinFontSize.label, weight: .medium))
                .textSelection(.enabled)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func shortID(_ value: String) -> String {
        value.count > 12 ? String(value.prefix(12)) + "…" : value
    }

    private func copyToClipboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }

    private func jsonPayload(_ value: ACPValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return value.displayString
        }
        return text
    }
}

extension LocalAgentAttachView {
    @ViewBuilder fileprivate var tokenNote: some View {
        switch manager.tokenSource {
        case .environment:
            Text(L10n.LocalAgentAttach.tokenFromEnvironment(LocalAgentServerSettings.environmentTokenKey))
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
        case .unknown:
            Text(L10n.LocalAgentAttach.tokenNotChecked)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.warning)
        case .saved:
            Button(L10n.LocalAgentAttach.removeSavedToken) { Task { await manager.removeSavedToken() } }
                .buttonStyle(.plain)
                .plainButtonHover()
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
        case .none:
            EmptyView()
        }
    }
}
