//
//  HarnTranscriptRenderer.swift
//  burin
//
//  Coding-agent aware renderer for a Harn session's transcript. Two modes:
//  markdown (role-tagged message bubbles via ChatMarkdownView) and raw
//  (JSON dump of the session summary / live buffer).
//

import SwiftUI
import BurinCore

struct HarnTranscriptRenderer: View {
    let entry: HarnSessionEntry
    let mode: AgentSessionsPane.RenderMode
    let debugMode: Bool

    /// Roles surfaced only when the session pane's Debug toggle is on.
    /// Thought chunks, system notes, and tool traces are intermediate
    /// reasoning — valuable for debugging but noisy for end-user review.
    private static let debugOnlyRoles: Set<String> = ["thought", "system", "tool"]

    var body: some View {
        switch mode {
        case .markdown:
            markdownView
        case .raw:
            rawView
        }
    }

    private var visibleMessages: [[String: String]] {
        if debugMode { return entry.transcriptSnapshot }
        return entry.transcriptSnapshot.filter { msg in
            let role = (msg["role"] ?? "").lowercased()
            return !Self.debugOnlyRoles.contains(role)
        }
    }

    private var markdownView: some View {
        VStack(alignment: .leading, spacing: 6) {
            let messages = visibleMessages
            if messages.isEmpty, entry.runRecordPath == nil {
                if entry.transcriptSnapshot.isEmpty {
                    Text(L10n.AgentSessions.noTranscript)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Text(L10n.AgentSessions.onlyIntermediateSteps)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(messages.enumerated()), id: \.offset) { _, msg in
                messageBubble(msg)
            }
            if let path = entry.runRecordPath, entry.state == .finished || entry.state == .failed {
                Text(L10n.AgentSessions.runRecord(path))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 6)
            }
        }
    }

    private var rawView: some View {
        ScrollView(.horizontal) {
            Text(rawJSONText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5),
                            in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private var rawJSONText: String {
        let payload: [String: Any] = [
            "id": entry.id.uuidString,
            "kind": entry.kind.rawValue,
            "label": entry.label,
            "state": entry.state.rawValue,
            "model": entry.model ?? "",
            "provider": entry.provider ?? "",
            "task": entry.task,
            "pipelinePath": entry.pipelinePath ?? "",
            "runRecordPath": entry.runRecordPath ?? "",
            "parentId": entry.parentId ?? "",
            "childIds": entry.childIds,
            "branchedAtEventIndex": entry.branchedAtEventIndex ?? NSNull(),
            "messages": entry.transcriptSnapshot
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys]
        ),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    @ViewBuilder
    private func messageBubble(_ msg: [String: String]) -> some View {
        let role = msg["role"] ?? "message"
        let content = msg["content"] ?? ""
        // Prompt-provenance linkage (#95). When the message carries a
        // `prompt_id` key (populated by pipelines that call
        // `render_with_provenance` and forward the id into llm_call
        // metadata), the bubble becomes a jump-to-template affordance.
        // No chrome is added when the key is absent — graceful empty
        // state for pre-provenance transcripts.
        let promptId = msg["prompt_id"]
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(role.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(roleColor(role))
                if promptId != nil {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .help("Open prompt template")
                }
            }
            Text(content)
                .font(.system(size: 11))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(roleColor(role).opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .onTapGesture {
            guard let promptId = promptId else { return }
            NotificationCenter.default.post(
                name: .openPromptTemplateSpan,
                object: nil,
                userInfo: [
                    "promptId": promptId,
                    "outputOffset": 0
                ]
            )
        }
        .accessibilityLabel(
            promptId != nil
                ? "\(role) message — click to open prompt template"
                : "\(role) message"
        )
    }

    private func roleColor(_ role: String) -> Color {
        switch role.lowercased() {
        case "user": return BurinColors.info
        case "assistant": return BurinColors.accent
        case "thought": return BurinColors.reasoning
        case "system": return .gray
        case "tool": return .orange
        default: return .secondary
        }
    }
}
