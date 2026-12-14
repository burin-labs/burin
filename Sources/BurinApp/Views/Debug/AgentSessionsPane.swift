//
//  AgentSessionsPane.swift
//  burin
//
//  Right-column pane that lists every in-scope agent session as vertically
//  stacked foldable panels. Each panel shows session metadata + transcript
//  in either raw JSON or markdown-formatted view. Critical lens for
//  debugging the coding-agent harness.
//

import SwiftUI
import BurinCore

struct AgentSessionsPane: View {
    @ObservedObject var registry = HarnSessionRegistry.shared

    enum RenderMode: String, CaseIterable {
        case markdown
        case raw

        var title: String {
            switch self {
            case .markdown: return L10n.AgentSessions.markdown
            case .raw: return L10n.AgentSessions.raw
            }
        }
    }

    @AppStorage(SettingsRegistry.sessionTranscriptFormat.key) private var renderMode: RenderMode = .markdown
    @State private var filterText: String = ""
    @State private var expanded: Set<UUID> = []
    /// When on, the transcript renderer surfaces intermediate agent
    /// prose (thought chunks, system/tool notes) as chat bubbles. When
    /// off, only user-visible assistant replies show — matching the
    /// experience end-users get.
    @AppStorage("harnSessions.debugMode") private var debugMode: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AgentSessionsHeader(filterText: $filterText, debugMode: $debugMode)
            Divider()
            if filteredEntries.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(flattenedTreeEntries, id: \.entry.id) { row in
                            sessionRow(row.entry)
                                .padding(.leading, CGFloat(row.depth) * 14)
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSubagentTranscript)) { notification in
            guard let intent = SubagentTranscriptOpenIntent.from(userInfo: notification.userInfo),
                  let session = matchingSession(for: intent) else {
                return
            }
            expanded.insert(session.id)
        }
    }

    private var filteredEntries: [HarnSessionEntry] {
        guard !filterText.isEmpty else { return registry.entries }
        let needle = filterText.lowercased()
        return registry.entries.filter {
            $0.label.lowercased().contains(needle)
                || ($0.model ?? "").lowercased().contains(needle)
                || $0.task.lowercased().contains(needle)
        }
    }

    private var rootEntries: [HarnSessionEntry] {
        let ids = Set(filteredEntries.map { $0.id.uuidString })
        let roots = filteredEntries.filter { entry in
            guard let parentId = entry.parentId else { return true }
            return !ids.contains(parentId)
        }
        return roots.isEmpty ? filteredEntries : roots
    }

    private func matchingSession(for intent: SubagentTranscriptOpenIntent) -> HarnSessionEntry? {
        registry.entries.first { entry in
            if let sessionId = intent.sessionId, entry.id.uuidString == sessionId {
                return true
            }
            if let snapshotRef = intent.snapshotRef, entry.runRecordPath == snapshotRef {
                return true
            }
            return entry.id.uuidString == intent.handle
        }
    }

    private func children(of entry: HarnSessionEntry) -> [HarnSessionEntry] {
        let childIds = Set(entry.childIds)
        return filteredEntries.filter { candidate in
            candidate.parentId == entry.id.uuidString || childIds.contains(candidate.id.uuidString)
        }
    }

    private var flattenedTreeEntries: [(entry: HarnSessionEntry, depth: Int)] {
        var rows: [(entry: HarnSessionEntry, depth: Int)] = []
        var seen: Set<UUID> = []

        func append(_ entry: HarnSessionEntry, depth: Int) {
            guard !seen.contains(entry.id) else { return }
            seen.insert(entry.id)
            rows.append((entry, depth))
            for child in children(of: entry) {
                append(child, depth: depth + 1)
            }
        }

        for entry in rootEntries {
            append(entry, depth: 0)
        }
        for entry in filteredEntries where !seen.contains(entry.id) {
            append(entry, depth: 0)
        }
        return rows
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "tray")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text(L10n.AgentSessions.empty)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    @ViewBuilder
    private func sessionRow(_ entry: HarnSessionEntry) -> some View {
        let isOpen = expanded.contains(entry.id)
        VStack(alignment: .leading, spacing: 4) {
            SessionRowHeader(isOpen: isOpen, entry: entry, durationText: durationText(for: entry)) {
                if isOpen { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
            }

            if isOpen, entry.state == .failed {
                SessionFailureNotice(entry: entry) { registry.acknowledgeFailure(id: entry.id) }
                    .padding(.leading, 18)
            }
            if isOpen {
                HarnTranscriptRenderer(entry: entry, mode: renderMode, debugMode: debugMode)
                    .padding(.leading, 18)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func durationText(for entry: HarnSessionEntry) -> String {
        let end = entry.endedAt ?? Date()
        let seconds = Int(end.timeIntervalSince(entry.startedAt))
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m \(seconds % 60)s"
    }
}

/// Primary chrome shares the workbench header baseline; filtering is secondary.
struct AgentSessionsHeader: View {
    @Binding var filterText: String
    @Binding var debugMode: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.3.group")
                    .font(.system(size: 12, weight: .medium))
                Text(L10n.AgentSessions.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Toggle(L10n.AgentSessions.debug, isOn: $debugMode)
                    .toggleStyle(.burinCheckbox)
                    .controlSize(.small)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .fixedSize()
                    .help(L10n.AgentSessions.debugHelp)
            }
            .padding(.horizontal, 10)
            .workbenchHeader()
            Divider()
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 11))
                    TextField(L10n.AgentSessions.filter, text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                }
                .help(L10n.AgentSessions.filterHelp)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }
}

/// Full-row clickable header for a session entry with hover highlight.
private struct SessionRowHeader: View {
    let isOpen: Bool
    let entry: HarnSessionEntry
    let durationText: String
    let onToggle: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            SessionStateIcon(entry: entry)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.label)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(metadata)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.primary.opacity(isHovered ? 0.06 : 0))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { onToggle() }
        .help(entry.task.isEmpty ? entry.label : entry.task)
    }

    /// State, kind (agent rows omit it: nearly every row is one), model,
    /// and duration.
    private var metadata: String {
        var parts: [String] = []
        if entry.state == .failed { parts.append(L10n.AgentSessions.failed) }
        if entry.kind != .agentLoop { parts.append(entry.kind.displayName) }
        if let model = entry.model, !model.isEmpty { parts.append(model) }
        parts.append(durationText)
        return parts.metadataJoined()
    }
}

/// The row's state marker. A failure is red until the user dismisses it,
/// and its hover label says why the session failed.
private struct SessionStateIcon: View {
    let entry: HarnSessionEntry

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 10))
            .foregroundStyle(color)
            .help(label)
            .accessibilityLabel(label)
    }

    private var isQuietFailure: Bool { entry.failureAcknowledged }

    private var systemName: String {
        switch entry.state {
        case .starting: return "circle.dotted"
        case .running: return "circle.fill"
        case .paused: return "pause.circle.fill"
        case .finished: return "checkmark.circle.fill"
        case .stopped: return "stop.circle"
        case .failed: return isQuietFailure ? "exclamationmark.circle" : "exclamationmark.circle.fill"
        }
    }

    private var color: Color {
        switch entry.state {
        case .starting, .finished, .stopped: return .secondary
        case .running: return .green
        case .paused: return .orange
        case .failed: return isQuietFailure ? .secondary : .red
        }
    }

    private var label: String {
        switch entry.state {
        case .starting: return L10n.AgentSessions.starting
        case .running: return L10n.AgentSessions.running
        case .paused: return L10n.AgentSessions.paused
        case .finished: return L10n.AgentSessions.finished
        case .stopped: return L10n.AgentSessions.stopped
        case .failed: return entry.failureReason.map(L10n.AgentSessions.failedBecause) ?? L10n.AgentSessions.failedNoReason
        }
    }
}

/// Why an open failed session failed, with a way to stop highlighting it.
private struct SessionFailureNotice: View {
    let entry: HarnSessionEntry
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(entry.failureReason ?? L10n.AgentSessions.failedNoReason)
                .font(.system(size: 11))
                .foregroundStyle(entry.failureAcknowledged ? Color.secondary : Color.red)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if !entry.failureAcknowledged {
                Button(L10n.AgentSessions.dismissFailure, action: onDismiss)
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .help(L10n.AgentSessions.dismissFailureHelp)
            }
        }
    }
}

private extension HarnSessionKind {
    var displayName: String {
        switch self {
        case .agentLoop: return L10n.AgentSessions.agentKind
        case .notebookCell: return L10n.AgentSessions.notebookCellKind
        case .debugLaunch: return L10n.AgentSessions.debugLaunchKind
        }
    }
}
