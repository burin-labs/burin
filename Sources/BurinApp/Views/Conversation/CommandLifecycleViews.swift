//
//  CommandLifecycleViews.swift
//  burin
//
//  SwiftUI presentation for the Harn command-runner v2 lifecycle and
//  the supervision-event surface.
//
//  Two views live here:
//  - `AgentCommandLifecycleCard`: rendered inside `AgentToolCallView`
//    when the entry's `command` summary is populated. Shows status,
//    pid, duration, exit code, output artifact link, and an inline
//    output preview. For background commands with a live handle it
//    also surfaces a Cancel affordance bound to the owning conversation.
//  - `SupervisionEventView`: a transcript row for permission requests,
//    deny / approve / rewrite / escalate / flag decisions emitted by
//    `HarnHostServer+Permissions` (and the future
//    `session/policy_decision` adapter for harn#824).
//
//  Both views read structured data from `BurinCore` value types so
//  every transcript surface (CLI, TUI, GUI) renders the same source of
//  truth.
//

import Foundation

import BurinCore
import SwiftUI

// MARK: - Command lifecycle card

/// Compact card rendered inside an expanded tool-call row when the
/// underlying tool returned a Harn command-runner v2 envelope. The
/// status badge / pid / duration / exit-code chips read directly from
/// `entry.command` so no derived state lives here.
struct AgentCommandLifecycleCard: View {
    let entry: ToolCallEntry
    let onCancelCommand: ((String, String) -> Void)?
    /// Most recent envelope on the entry. Re-derived on every redraw
    /// so live updates from the background waiter (issue #445)
    /// reactively flow through.
    private var summary: CommandLifecycleSummary {
        entry.command ?? CommandLifecycleSummary(status: "completed")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            statusRow
            chipsRow
            if let preview = summary.inlinePreview, !preview.isEmpty {
                outputPreview(preview)
            }
            artifactRow
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    // MARK: Sections

    private var statusRow: some View {
        HStack(spacing: 6) {
            Text(summary.displayStatus)
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(statusColor)
                .continuousCornerRadius(3)

            if let exit = summary.exitCode {
                Text("exit \(exit)")
                    .font(AgentTypography.font(10, minimum: 9).monospaced())
                    .foregroundColor(.secondary)
            }
            if let signalLabel = signalLabel {
                Text(signalLabel)
                    .font(AgentTypography.font(10, minimum: 9).monospaced())
                    .foregroundColor(.orange)
            }
            if let duration = summary.durationMs {
                Text(formatDurationMs(duration))
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }
            Spacer()
            if summary.isBackgroundRunning, let handleID = summary.handleID, onCancelCommand != nil {
                cancelButton(handleID: handleID)
            }
        }
    }

    @ViewBuilder
    private var chipsRow: some View {
        let chips = composedChips
        if !chips.isEmpty {
            HStack(spacing: 4) {
                ForEach(chips, id: \.label) { chip in
                    Text(chip.label)
                        .font(AgentTypography.font(9, minimum: 8).monospaced())
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.08))
                        .continuousCornerRadius(3)
                        .help(chip.help)
                }
                Spacer()
            }
        }
    }

    private var composedChips: [Chip] {
        var chips: [Chip] = []
        if let pid = summary.pid {
            chips.append(Chip(label: "pid \(pid)", help: "Process ID"))
        }
        if let handleID = summary.handleID {
            chips.append(Chip(label: handleID, help: "Background handle"))
        }
        if let mode = summary.mode {
            chips.append(Chip(label: mode, help: "Execution mode"))
        }
        if let shell = summary.shellID, !shell.isEmpty {
            chips.append(Chip(label: shell, help: "Shell"))
        }
        if let sandbox = summary.sandboxKind, !sandbox.isEmpty, sandbox != "none" {
            let label = (summary.sandboxEnforced == true) ? "\(sandbox)*" : sandbox
            chips.append(Chip(label: label, help: "Sandbox"))
        }
        return chips
    }

    private func outputPreview(_ preview: String) -> some View {
        ScrollView {
            Text(String(preview.prefix(2_000)))
                .font(AgentTypography.font(11, minimum: 10).monospaced())
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .frame(maxHeight: 180)
        .padding(6)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    @ViewBuilder
    private var artifactRow: some View {
        if let path = summary.outputPath, !path.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
                Text("Full output")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
                Button(action: {
                    NotificationCenter.default.post(
                        name: .openFileInEditor,
                        object: nil,
                        userInfo: ["filePath": path, Notification.isFromPerson: true]
                    )
                }, label: {
                    Text(shortPath(path))
                        .font(AgentTypography.font(10, minimum: 9).monospaced())
                        .foregroundColor(.accentColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                })
                .buttonStyle(.plain)
                .help(path)

                if let lines = summary.lineCount, lines > 0 {
                    Text("\(lines) lines")
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                }
                if let bytes = summary.byteCount, bytes > 0 {
                    Text("\(formatByteCount(bytes))")
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                }
                Spacer()

                Button(action: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                }, label: {
                    Image(systemName: "doc.on.doc")
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                })
                .buttonStyle(.plain)
                .help("Copy artifact path")
            }
        }
    }

    // MARK: Cancel affordance

    private func cancelButton(handleID: String) -> some View {
        Button(action: {
            onCancelCommand?(entry.id, handleID)
        }, label: {
            HStack(spacing: 3) {
                Image(systemName: "stop.circle.fill")
                    .font(AgentTypography.font(10, minimum: 9))
                Text("Cancel")
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.red.opacity(0.85))
            .continuousCornerRadius(3)
        })
        .buttonStyle(.plain)
        .help("Stop background command")
        .accessibilityLabel("Cancel background command")
    }

    // MARK: Visual helpers

    private var statusColor: Color {
        switch summary.status {
        case "completed":
            return summary.exitCode == 0 ? .green : .orange
        case "running", "queued":
            return BurinColors.info
        case "killed":
            return .gray
        case "timed_out":
            return .yellow.opacity(0.85)
        case "blocked":
            return .orange
        case "spawn_failed":
            return .red
        default:
            return .secondary
        }
    }

    private var signalLabel: String? {
        if let name = summary.signalName, !name.isEmpty {
            return name
        }
        if let signal = summary.signal {
            return "SIG\(signal)"
        }
        return nil
    }

    private struct Chip {
        let label: String
        let help: String
    }
}

// MARK: - Supervision event view

struct SupervisionEventView: View {
    let event: SupervisionEventEntry

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: kindIcon)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(kindColor)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(kindLabel)
                        .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                        .foregroundColor(kindColor)
                    Text(event.toolName.isEmpty ? "tool" : event.toolName)
                        .font(AgentTypography.font(11, minimum: 10).monospaced())
                        .foregroundColor(.secondary)
                    Spacer()
                    ForEach(event.labels, id: \.self) { label in
                        Text(label)
                            .font(AgentTypography.font(9, minimum: 8))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(kindColor.opacity(0.7))
                            .continuousCornerRadius(3)
                    }
                }
                if !event.reason.isEmpty {
                    Text(event.reason)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                }
            }
        }
        .padding(8)
        .background(kindColor.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(kindColor.opacity(0.2), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.sm)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kindLabel) \(event.toolName): \(event.reason)")
    }

    private var kindIcon: String {
        switch event.kind {
        case .requested: return "questionmark.circle"
        case .granted: return "checkmark.shield"
        case .denied: return "hand.raised.slash.fill"
        case .rewritten: return "arrow.triangle.swap"
        case .escalated: return "exclamationmark.triangle"
        case .flagged: return "flag.fill"
        }
    }

    private var kindLabel: String {
        switch event.kind {
        case .requested: return "Awaiting approval"
        case .granted: return "Approved"
        case .denied: return "Denied"
        case .rewritten: return "Rewritten"
        case .escalated: return "Escalated"
        case .flagged: return "Flagged"
        }
    }

    private var kindColor: Color {
        switch event.kind {
        case .requested: return BurinColors.info
        case .granted: return .green
        case .denied: return .red
        case .rewritten: return BurinColors.reasoning
        case .escalated, .flagged: return .orange
        }
    }
}

// MARK: - Composition run view

struct CompositionRunView: View {
    let run: CompositionRunEntry

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: statusIcon)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(statusColor)

            VStack(alignment: .leading, spacing: 4) {
                headerRow
                if let detailLine {
                    Text(detailLine)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                }
                ForEach(run.children.prefix(4)) { child in
                    childRow(child)
                }
                if run.children.count > 4 {
                    Text("\(run.children.count - 4) more child operations")
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(8)
        .background(statusColor.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(statusColor.opacity(0.2), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.sm)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var headerRow: some View {
        HStack(spacing: 4) {
            Text("Composition")
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(statusColor)
            Text(languageLabel)
                .font(AgentTypography.font(11, minimum: 10).monospaced())
                .foregroundColor(.secondary)
            Text("Operations: \(run.children.count)")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
            if let duration = formattedDuration(run.durationMs) {
                Text(duration)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }
            Text(runPolicyLabel)
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(policyColor)
            if !run.snippetHash.isEmpty {
                Text(shortDigest(run.snippetHash))
                    .font(AgentTypography.font(10, minimum: 9).monospaced())
                    .foregroundColor(.secondary)
                    .help("Snippet hash")
            }
            if !run.bindingManifestHash.isEmpty {
                Text("bindings \(shortDigest(run.bindingManifestHash))")
                    .font(AgentTypography.font(10, minimum: 9).monospaced())
                    .foregroundColor(.secondary)
                    .help("Binding manifest hash")
            }
            Spacer()
            if !run.requestedSideEffectCeiling.isEmpty {
                Text(run.requestedSideEffectCeiling)
                    .font(AgentTypography.font(9, minimum: 8))
                    .foregroundColor(statusColor)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(statusColor.opacity(0.08))
                    .continuousCornerRadius(3)
            }
        }
    }

    private func childRow(_ child: CompositionChildOperationEntry) -> some View {
        HStack(spacing: 4) {
            Text(childGlyph(child))
                .font(AgentTypography.font(10, minimum: 9).monospaced())
                .foregroundColor(childColor(child))
            Text(child.toolName.isEmpty ? "tool" : child.toolName)
                .font(AgentTypography.font(10, minimum: 9).monospaced())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let summary = childSummary(child) {
                Text(summary)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !child.requestedSideEffectLevel.isEmpty {
                Text(child.requestedSideEffectLevel)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }
            if let policy = childPolicyLabel(child) {
                Text(policy)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(childPolicyColor(child))
            }
            if let duration = formattedDuration(child.durationMs) {
                Text(duration)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }
            if let errorCategory = child.errorCategory, !errorCategory.isEmpty {
                Text(errorCategory)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(childColor(child))
            }
            Spacer()
        }
    }

    private var detailLine: String? {
        if let error = run.error, !error.isEmpty {
            return [run.failureCategory, error].compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }.joined(separator: ": ")
        }
        if let stdout = run.stdout, !stdout.isEmpty {
            return stdout
        }
        if let result = run.result {
            let text = result.displayString
            return text == "nil" ? nil : text
        }
        return run.snippetHash.isEmpty ? nil : shortDigest(run.snippetHash)
    }

    private var languageLabel: String {
        run.language.isEmpty ? "harn" : run.language
    }

    private var statusIcon: String {
        switch run.status {
        case .running: return "curlybraces.square"
        case .completed: return "checkmark.square"
        case .failed: return "xmark.square"
        }
    }

    private var statusColor: Color {
        switch run.status {
        case .running: return BurinColors.info
        case .completed: return .green
        case .failed: return .red
        }
    }

    private var runPolicyLabel: String {
        if run.children.contains(where: isDeniedChild) || run.failureCategory == "permission_denied" {
            return "denied"
        }
        if run.children.contains(where: isApprovalGatedChild) {
            return "approval-gated"
        }
        let ceiling = run.requestedSideEffectCeiling.isEmpty ? "read_only" : run.requestedSideEffectCeiling
        let allReadOnly = run.children.allSatisfy { child in
            child.requestedSideEffectLevel.isEmpty || child.requestedSideEffectLevel == "read_only"
        }
        return ceiling == "read_only" && allReadOnly ? "read-only" : "\(ceiling) ceiling"
    }

    private var policyColor: Color {
        switch runPolicyLabel {
        case "denied":
            return .red
        case "approval-gated":
            return .orange
        default:
            return .secondary
        }
    }

    private var accessibilityLabel: String {
        String(localized: "Composition \(languageLabel) \(run.status.rawValue), \(runPolicyLabel), \(run.children.count) child operations")
    }

    private func childGlyph(_ child: CompositionChildOperationEntry) -> String {
        switch child.status {
        case "completed": return "✓"
        case "failed": return "✕"
        default: return "◌"
        }
    }

    private func childColor(_ child: CompositionChildOperationEntry) -> Color {
        child.status == "failed" ? .red : .secondary
    }

    private func childPolicyLabel(_ child: CompositionChildOperationEntry) -> String? {
        if isDeniedChild(child) {
            return "denied"
        }
        if isApprovalGatedChild(child) {
            return "approval-gated"
        }
        if child.requestedSideEffectLevel == "read_only" {
            return "allowed"
        }
        return stringField(child.policyContext?.objectValue, "disposition", "approval")
    }

    private func childPolicyColor(_ child: CompositionChildOperationEntry) -> Color {
        if isDeniedChild(child) {
            return .red
        }
        if isApprovalGatedChild(child) {
            return .orange
        }
        return .secondary
    }

    private func isDeniedChild(_ child: CompositionChildOperationEntry) -> Bool {
        if child.errorCategory == "permission_denied" {
            return true
        }
        switch stringField(child.policyContext?.objectValue, "disposition", "approval") {
        case "denied":
            return true
        default:
            return false
        }
    }

    private func isApprovalGatedChild(_ child: CompositionChildOperationEntry) -> Bool {
        switch stringField(child.policyContext?.objectValue, "disposition", "approval") {
        case "gated":
            return true
        default:
            return false
        }
    }

    private func childSummary(_ child: CompositionChildOperationEntry) -> String? {
        guard let input = child.rawInput?.objectValue else { return nil }
        for key in ["path", "file", "query", "pattern", "url", "command"] {
            if let value = input[key]?.stringValue, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func shortDigest(_ digest: String) -> String {
        if digest.hasPrefix("sha256:") {
            return String(digest.dropFirst("sha256:".count).prefix(12))
        }
        return String(digest.prefix(12))
    }

    private func stringField(_ object: [String: ACPValue]?, _ keys: String...) -> String? {
        guard let object else { return nil }
        for key in keys {
            if let value = object[key]?.stringValue, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func formattedDuration(_ durationMs: UInt64?) -> String? {
        guard let durationMs else { return nil }
        if durationMs < 1_000 {
            return "\(durationMs)ms"
        }
        return String(format: "%.1fs", Double(durationMs) / 1_000)
    }
}

// MARK: - Handoff event view

struct HandoffEventView: View {
    let event: HandoffEventEntry

    private var handoff: AgentHandoffArtifact {
        event.handoff
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(BurinColors.reasoning)

            VStack(alignment: .leading, spacing: 4) {
                headerRow
                if !taskText.isEmpty {
                    Text(taskText)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.primary)
                        .lineLimit(3)
                }
                if !reasonText.isEmpty {
                    Text(reasonText)
                        .font(AgentTypography.font(11, minimum: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                }
                if !metadataLines.isEmpty {
                    metadataRow
                }
                if !chips.isEmpty {
                    chipsRow
                }
            }
        }
        .padding(8)
        .background(BurinColors.reasoning.opacity(0.05))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(BurinColors.reasoning.opacity(0.2), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.sm)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Handoff \(sourceLabel) to \(targetLabel): \(taskText)")
    }

    private var headerRow: some View {
        HStack(spacing: 4) {
            Text("Handoff")
                .font(AgentTypography.font(11, weight: .medium, minimum: 10))
                .foregroundColor(BurinColors.reasoning)
            Text("\(sourceLabel) -> \(targetLabel)")
                .font(AgentTypography.font(11, minimum: 10).monospaced())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
    }

    private var chipsRow: some View {
        HStack(spacing: 4) {
            ForEach(chips, id: \.self) { chip in
                Text(chip)
                    .font(AgentTypography.font(9, minimum: 8))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(BurinColors.reasoningSubtle)
                    .continuousCornerRadius(3)
            }
            Spacer()
        }
    }

    private var chips: [String] {
        var values: [String] = []
        if !handoff.target.kind.isEmpty {
            values.append(handoff.target.kind)
        }
        if let deadline = handoff.deadlineDate {
            values.append("due \(formatHandoffDate(deadline))")
        } else if let checkback = handoff.checkbackDate {
            values.append("check \(formatHandoffDate(checkback))")
        }
        if !handoff.openQuestions.isEmpty {
            values.append("\(handoff.openQuestions.count) questions")
        }
        if !handoff.allowedSideEffects.isEmpty {
            let sideEffects = handoff.allowedSideEffects
                .prefix(2)
                .map(AgentHandoffRedactor.redacted)
                .joined(separator: ", ")
            values.append(sideEffects)
        }
        return values
    }

    private var metadataRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(metadataLines, id: \.self) { line in
                Text(line)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var metadataLines: [String] {
        var lines: [String] = []
        let evidence = handoff.evidenceRefs.map(\.displayText).filter { !$0.isEmpty }
        if !evidence.isEmpty {
            lines.append("Evidence: \(evidence.prefix(2).joined(separator: "; "))")
        }
        let questions = handoff.openQuestions
            .map(AgentHandoffRedactor.redacted)
            .filter { !$0.isEmpty }
        if !questions.isEmpty {
            lines.append("Questions: \(questions.prefix(2).joined(separator: "; "))")
        }
        let sideEffects = handoff.allowedSideEffects
            .map(AgentHandoffRedactor.redacted)
            .filter { !$0.isEmpty }
        if !sideEffects.isEmpty {
            lines.append("Allowed: \(sideEffects.prefix(3).joined(separator: ", "))")
        }
        return lines
    }

    private var sourceLabel: String {
        handoff.sourcePersona.isEmpty ? "agent" : handoff.sourcePersona
    }

    private var targetLabel: String {
        handoff.targetLabel.isEmpty ? "unassigned" : handoff.targetLabel
    }

    private var taskText: String {
        AgentHandoffRedactor.redacted(handoff.task)
    }

    private var reasonText: String {
        AgentHandoffRedactor.redacted(handoff.reason)
    }
}

// MARK: - Helpers

private func formatDurationMs(_ ms: UInt64) -> String {
    if ms < 1_000 { return "\(ms)ms" }
    let seconds = Double(ms) / 1_000
    if seconds < 10 { return String(format: "%.1fs", seconds) }
    return ElapsedTime.compact(seconds: Int(seconds))
}

private func formatByteCount(_ bytes: Int) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
    return formatter.string(fromByteCount: Int64(bytes))
}

private func shortPath(_ path: String) -> String {
    let parts = path.components(separatedBy: "/")
    if parts.count > 4 {
        return ".../" + parts.suffix(3).joined(separator: "/")
    }
    return path
}

private func formatHandoffDate(_ date: Date) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    return formatter.localizedString(for: date, relativeTo: Date())
}
