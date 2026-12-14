//
//  SubagentSuspensionView.swift
//  burin
//

import BurinCore
import SwiftUI

struct SubagentSuspensionView: View {
    let entry: SubagentSuspensionEntry
    let fixedNow: Date?

    private static let terminalVisibilityDuration: TimeInterval = 8

    @State private var isResumeFormPresented = false
    @State private var resumeInput = ""
    @State private var continueTranscript = true
    @State private var inputError: String?
    @State private var confirmsCancel = false

    init(entry: SubagentSuspensionEntry, fixedNow: Date? = nil) {
        self.entry = entry
        self.fixedNow = fixedNow
    }

    var body: some View {
        if let fixedNow {
            timedBody(now: fixedNow)
        } else {
            TimelineView(.periodic(from: Date(), by: refreshInterval)) { context in
                timedBody(now: context.date)
            }
        }
    }

    @ViewBuilder
    private func timedBody(now: Date) -> some View {
        if shouldRender(now: now) {
            rowBody(now: now)
        }
    }

    private func rowBody(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            row(now: now)

            if isResumeFormPresented && entry.state.isActionable {
                resumeForm
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(rowBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(accent.opacity(0.18), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .confirmationDialog(
            "Cancel suspended subagent?",
            isPresented: $confirmsCancel,
            titleVisibility: .visible
        ) {
            Button("Cancel subagent", role: .destructive) {
                postControlIntent(kind: .cancel)
            }
        } message: {
            Text("Close child \(shortHandle).")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var refreshInterval: TimeInterval {
        entry.state.isActionable ? 30 : 2
    }

    private func shouldRender(now: Date) -> Bool {
        entry.state.isActionable
            || entry.state == .stale
            || now.timeIntervalSince(entry.updatedAt) < Self.terminalVisibilityDuration
    }

    private func row(now: Date) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbolName)
                .font(AgentTypography.font(13, weight: .semibold, minimum: 12))
                .foregroundColor(accent)
                .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    statusPill
                    Text(titleText)
                        .font(AgentTypography.font(12, weight: .semibold, minimum: 11))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(ageText(now: now))
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Text(reasonText)
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .help(reasonText)

                if let conditionsSummary {
                    Text(conditionsSummary)
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary.opacity(0.85))
                        .lineLimit(1)
                        .help(conditionsSummary)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: postOpenTranscriptIntent)

            Spacer(minLength: 8)

            if entry.state == .stale {
                staleActionButtons
            } else if entry.state.isActionable {
                actionButtons
            }
        }
    }

    private var staleActionButtons: some View {
        HStack(spacing: 6) {
            if let snapshot = trimmed(entry.snapshotRef) {
                Button(action: {
                    postControlIntent(kind: .resumeFromSnapshot, snapshotRef: snapshot)
                }, label: {
                    Label("Resume from snapshot", systemImage: "arrow.clockwise.circle.fill")
                })
                .buttonStyle(.burinStandard)
                .controlSize(.small)
                .help("Resume subagent from persisted snapshot")
                .accessibilityLabel("Resume subagent from snapshot")
            }

            Button(action: { postControlIntent(kind: .forget) }, label: {
                Label("Forget", systemImage: "trash")
            })
            .buttonStyle(.burinStandard)
            .controlSize(.small)
            .foregroundColor(.secondary)
            .help("Forget stale subagent")
            .accessibilityLabel("Forget stale subagent")
        }
        .font(AgentTypography.font(11, weight: .medium, minimum: 10))
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            Button(action: { isResumeFormPresented.toggle() }, label: {
                Label("Resume", systemImage: "play.fill")
            })
            .buttonStyle(.burinStandard)
            .controlSize(.small)
            .help("Resume subagent")
            .accessibilityLabel("Resume subagent")

            Button(action: { confirmsCancel = true }, label: {
                Label("Cancel", systemImage: "xmark")
            })
            .buttonStyle(.burinStandard)
            .controlSize(.small)
            .foregroundColor(.red.opacity(0.85))
            .help("Cancel subagent")
            .accessibilityLabel("Cancel subagent")
        }
        .font(AgentTypography.font(11, weight: .medium, minimum: 10))
    }

    private var resumeForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $resumeInput)
                .font(.system(size: 11, design: .monospaced))
                .frame(minHeight: 58, maxHeight: 90)
                .scrollContentBackground(.hidden)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.75))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
                )
                .help("Optional JSON input")
                .accessibilityLabel("Resume input JSON")

            if let inputError {
                Text(inputError)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.red)
                    .lineLimit(2)
            }

            HStack(spacing: 10) {
                Toggle("continue_transcript", isOn: $continueTranscript)
                    .toggleStyle(.burinCheckbox)
                    .font(AgentTypography.font(10, minimum: 9))
                    .help("Continue child transcript")
                    .accessibilityLabel("Continue transcript")

                Spacer()

                Button("Resume") {
                    submitResume()
                }
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
                .accessibilityLabel("Submit resume")
            }
        }
        .padding(.leading, 28)
    }

    private var statusPill: some View {
        Text(statusLabel)
            .font(AgentTypography.font(9, weight: .bold, minimum: 8))
            .foregroundColor(accent)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(accent.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private var statusLabel: String {
        switch entry.state {
        case .parked: return String(localized: "PARKED")
        case .suspended: return String(localized: "SUSPENDED")
        case .resumed: return String(localized: "RESUMED")
        case .cancelled: return String(localized: "CANCELLED")
        case .stale: return String(localized: "STALE (PROCESS RESTART)")
        case .discovered: return String(localized: "DISCOVERED")
        }
    }

    private var symbolName: String {
        switch entry.state {
        case .parked, .suspended: return "pause.circle.fill"
        case .resumed: return "play.circle.fill"
        case .cancelled: return "xmark.circle.fill"
        case .stale: return "exclamationmark.triangle.fill"
        case .discovered: return "questionmark.circle.fill"
        }
    }

    private var accent: Color {
        switch entry.state {
        case .parked: return BurinColors.reasoning
        case .suspended: return .orange
        case .resumed: return .green
        case .cancelled: return .secondary
        case .stale: return .red
        case .discovered: return BurinColors.info
        }
    }

    private var rowBackground: Color {
        switch entry.state {
        case .parked: return BurinColors.reasoning.opacity(0.045)
        case .suspended: return Color.orange.opacity(0.045)
        case .resumed: return Color.green.opacity(0.045)
        case .cancelled: return Color.secondary.opacity(0.04)
        case .stale: return Color.red.opacity(0.04)
        case .discovered: return BurinColors.info.opacity(0.045)
        }
    }

    private var titleText: String {
        let label = trimmed(entry.workerName) ?? "Subagent"
        return "\(label) \(shortHandle)"
    }

    private var reasonText: String {
        trimmed(entry.reason) ?? defaultReasonText
    }

    private var defaultReasonText: String {
        switch entry.state {
        case .parked: return "Agent self-parked"
        case .suspended: return "Suspended"
        case .resumed: return "Resumed"
        case .cancelled: return "Cancelled"
        case .stale: return SubagentReconcileReason.staleProcessRestart
        case .discovered: return SubagentReconcileReason.discoveredRuntimeChild
        }
    }

    private var conditionsSummary: String? {
        if let summary = EventPresenter.lifecycleConditionsSummary(entry.conditions) {
            return summary
        }
        if let autoResumeTrigger = entry.autoResumeTrigger {
            return EventPresenter.lifecycleConditionsSummary(.object(["trigger": autoResumeTrigger]))
        }
        return nil
    }

    private var shortHandle: String {
        String(entry.handle.prefix(8))
    }

    private var accessibilityLabel: String {
        [statusLabel, titleText, reasonText, conditionsSummary].compactMap { $0 }.joined(separator: ", ")
    }

    private func ageText(now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(entry.createdAt)))
        if seconds < 60 { return "\(seconds)s ago" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    private func submitResume() {
        do {
            let input = try parsedResumeInput()
            inputError = nil
            postControlIntent(kind: .resume, input: input)
            isResumeFormPresented = false
        } catch {
            inputError = error.localizedDescription
        }
    }

    private func parsedResumeInput() throws -> ACPValue? {
        let trimmedInput = resumeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return nil }
        let data = Data(trimmedInput.utf8)
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard let value = ACPValue(jsonObject: object) else {
            throw ResumeInputError.invalidJSON
        }
        return value
    }

    private func postControlIntent(
        kind: SubagentLifecycleControlKind,
        input: ACPValue? = nil,
        snapshotRef: String? = nil
    ) {
        let intent = SubagentLifecycleControlIntent(
            kind: kind,
            handle: entry.handle,
            input: input,
            continueTranscript: continueTranscript,
            snapshotRef: snapshotRef
        )
        NotificationCenter.default.post(name: .subagentLifecycleControlIntent, object: nil, userInfo: intent.asUserInfo)
    }

    private func postOpenTranscriptIntent() {
        let intent = SubagentTranscriptOpenIntent(
            handle: entry.handle,
            sessionId: entry.sessionId,
            snapshotRef: entry.snapshotRef
        )
        NotificationCenter.default.post(name: .openSubagentTranscript, object: nil, userInfo: intent.asUserInfo)
    }

    private func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private enum ResumeInputError: LocalizedError {
        case invalidJSON

        var errorDescription: String? {
            String(localized: "Input must be valid JSON.")
        }
    }
}
