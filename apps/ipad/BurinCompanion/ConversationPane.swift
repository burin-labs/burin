import BurinCompanionKit
import SwiftUI

/// The live tail of the IDE conversation, the agent's open question, and
/// steer/stop controls.
struct ConversationPane: View {
    @Environment(CompanionSession.self) private var session
    @Environment(Dictation.self) private var dictation
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var answerDraft = ""
    @State private var showingHistory = false
    private enum Delivery: Hashable { case correct, later, replaceGoal }
    @State private var delivery: Delivery = .correct
    @State private var retainingText = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        RepositoryEvidenceView()
                        let thumbnails = sketchThumbnails
                        ForEach(session.transcript.entries) { entry in
                            EntryRow(entry: entry, thumbnail: thumbnails[entry.id]).id(entry.id)
                        }
                    }
                    .padding(Theme.gutter)
                }
                .onChange(of: session.transcript.entries.last?.id) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
            if let notice = session.notice {
                Label(notice, systemImage: "info.circle")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.gutter)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let question = session.question {
                questionCard(question)
            }
            composer
        }
        .background(Color(.secondarySystemBackground))
        .onChange(of: session.transcript.isRunning) { _, running in
            if !running { delivery = .correct }
        }
        .sheet(isPresented: $showingHistory) { SavedConversationView() }
    }

    private var hostName: String? {
        if case .connected(let host, _) = session.link { return host }
        return nil
    }

    private func statusText(at now: Date) -> String {
        guard session.isConnected else { return session.connectionSummary }
        guard session.transcript.isRunning else {
            return [hostName, session.connectionSummary].compactMap { $0 }.joined(separator: " · ")
        }
        var parts = [session.transcript.status ?? L10n.Conversation.working]
        if let started = session.transcript.startedAt {
            parts.append(Self.elapsed(now.timeIntervalSince(started)))
        }
        return parts.joined(separator: " · ")
    }

    private var sketchThumbnails: [String: UIImage] {
        var result: [String: UIImage] = [:]
        for card in session.transcript.entries {
            guard let submissionID = card.submissionID,
                  let image = session.sentThumbnails["\(session.transcript.projectID ?? ""):\(submissionID)"] else { continue }
            result[card.id] = image
        }
        return result
    }

    private static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        if seconds < 60 { return L10n.Conversation.seconds(seconds) }
        if seconds < 3600 { return L10n.Conversation.minutes(seconds / 60, seconds % 60) }
        return L10n.Conversation.hours(seconds / 3600, (seconds % 3600) / 60)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.transcript.conversationTitle ?? L10n.Conversation.title)
                    .font(Theme.titleFont)
                    .lineLimit(1)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(statusText(at: context.date))
                }
                    .font(Theme.captionFont)
                    .lineLimit(1)
                    .foregroundStyle(session.transcript.isRunning ? Theme.accent : .secondary)
            }
            Spacer()
            if case .session? = session.followedTarget?.conversation {
                HeaderIconButton(symbol: "clock.arrow.circlepath", label: "Saved history") { showingHistory = true }
            }
            if session.transcript.isRunning {
                HeaderIconButton(symbol: "stop.circle.fill", label: L10n.Conversation.stop, role: .destructive) {
                    session.control(.stop)
                }
            }
            Button(L10n.Common.done) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .frame(minHeight: Theme.controlSize)
        }
        .padding(.horizontal, Theme.gutter)
        .frame(minHeight: Theme.headerHeight)
    }

    private func questionCard(_ question: Question) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L10n.Conversation.agentIsAsking, systemImage: "questionmark.bubble.fill")
                .font(Theme.captionFont.weight(.semibold))
                .foregroundStyle(.orange)
            Text(question.text)
                .font(Theme.controlFont)
            if !question.options.isEmpty {
                ForEach(question.options, id: \.self) { option in
                    Button(option) { session.answer(option) }
                        .font(Theme.controlFont)
                        .buttonStyle(.bordered)
                }
            }
            inputRow(field: "answer", placeholder: L10n.Conversation.answerPlaceholder, text: $answerDraft, label: L10n.Conversation.sendAnswer, send: sendAnswer)
        }
        .padding(Theme.gutter)
        .background(Color.orange.opacity(0.12))
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.transcript.isRunning {
                Picker("Send this message", selection: $delivery) {
                    Text("Correct now").tag(Delivery.correct)
                    Text("After this turn").tag(Delivery.later)
                    Text("Replace goal").tag(Delivery.replaceGoal)
                }.pickerStyle(.segmented)
                if delivery == .replaceGoal {
                    Text("This replaces the task's objective and retires its previous acceptance criteria.")
                        .font(Theme.captionFont).foregroundStyle(.secondary)
                }
            }
            inputRow(field: "steer", placeholder: session.transcript.isRunning && delivery == .correct ? L10n.Conversation.steerPlaceholder : L10n.Conversation.messagePlaceholder, text: $draft, label: delivery == .later ? "Save for after this turn" : L10n.Conversation.sendMessage, send: sendDraft)
        }.padding(Theme.gutter)
    }

    /// A text field with its send button, on the same scale as the canvas
    /// note field and the pane header.
    private func inputRow(field: String, placeholder: String, text: Binding<String>, label: String, send: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            // Single-line, so Return sends instead of adding a line.
            TextField(placeholder, text: text)
                .themedField(fill: Color(.systemBackground))
                .onSubmit(send)
            DictationButton(field: field, text: text)
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .frame(width: Theme.controlSize, height: Theme.controlSize)
            }
            .disabled(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (field == "steer" && retainingText))
            .accessibilityLabel(label)
        }
    }

    private func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !retainingText else { return }
        retainingText = true
        guard session.sendText(text, afterCurrentTurn: session.transcript.isRunning && delivery == .later, replaceGoal: session.transcript.isRunning && delivery == .replaceGoal, onRetained: { saved in
            retainingText = false
            if saved, draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
        }) else { retainingText = false; return }
        dictation.cancel(field: "steer")
    }

    private func sendAnswer() {
        let text = answerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard session.answer(text) else { return }
        dictation.cancel(field: "answer")
        answerDraft = ""
    }
}

private struct EntryRow: View {
    let entry: CompanionEntry
    var thumbnail: UIImage?

    var body: some View {
        switch entry.kind {
        case .user:
            VStack(alignment: .leading, spacing: 8) {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 140)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(.separator), lineWidth: 0.5))
                }
                Text(entry.text)
                    .font(Theme.controlFont)
            }
            .padding(10)
            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.fieldRadius))
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant, .plan:
            Text(Self.markdown(entry.text))
                .font(Theme.controlFont)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .tool:
            // The symbol shares the label's font so the first-line baselines
            // line up, and a fixed width keeps every row's text column aligned.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: entry.isError ? "exclamationmark.circle.fill" : (entry.isStreaming ? "circle.dotted" : (entry.symbol ?? "checkmark.circle")))
                    .font(Theme.captionFont.weight(.medium))
                    .frame(width: 18)
                    .foregroundStyle(entry.isError ? Color.red : (entry.isStreaming ? Theme.accent : Color.secondary))
                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.toolLabel(entry))
                        .font(Theme.captionFont.weight(.medium))
                    if let detail = Self.toolDetail(entry) {
                        Text(detail).font(Theme.captionFont).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .thinking:
            Text(entry.text).font(Theme.captionFont).italic().foregroundStyle(.secondary).lineLimit(3)
        case .question:
            Label(entry.text, systemImage: "questionmark.bubble").font(Theme.controlFont).foregroundStyle(.orange)
        case .notice:
            Text(entry.text).font(Theme.captionFont).foregroundStyle(.secondary)
        }
    }

    /// The IDE's label for the tool ("Read files", "Searching…"), or a
    /// readable fallback from the raw tool name.
    private static func toolLabel(_ entry: CompanionEntry) -> String {
        let name = entry.label ?? {
            let raw = (entry.toolName ?? L10n.Conversation.tool).replacingOccurrences(of: "_", with: " ")
            return raw.prefix(1).uppercased() + raw.dropFirst()
        }()
        if entry.isError { return L10n.Conversation.toolFailed(name) }
        return entry.isStreaming ? L10n.Conversation.toolRunning(name) : name
    }

    private static func toolDetail(_ entry: CompanionEntry) -> String? {
        entry.text.isEmpty ? nil : entry.text
    }

    private static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
