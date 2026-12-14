//
//  PipelineTraceView.swift
//  BurinApp
//
//  Execution timeline view for Harn pipelines.
//  Shows phases with nested spans (LLM calls, tool calls, builtins),
//  timing bars, color coding, and expandable detail.
//

import SwiftUI
import AppKit
import BurinCore

struct PipelineTraceView: View {
    let trace: PipelineTrace
    /// The run's tokens and cost, shown in the header instead of a chat bubble.
    let runUsage: String?
    @ObservedObject private var transcriptStore: TranscriptStore
    private let includesTranscriptSpans: Bool
    @State private var isExpanded: Bool
    @State private var isHovering = false
    /// Runtime notes, the quick-read pills, status pills, and context provenance
    /// are harness diagnostics. They stay behind Debug mode; the reader sees
    /// what the agent did and how long it took.
    @AppStorage(ConversationManager.debugModeDefaultsKey) private var debugMode = false

    init(
        trace: PipelineTrace,
        transcriptStore: TranscriptStore? = nil,
        runUsage: String? = nil,
        isExpanded: Bool = false,
        debugModeDefaults: UserDefaults = .standard
    ) {
        _debugMode = AppStorage(
            wrappedValue: false,
            ConversationManager.debugModeDefaultsKey,
            store: debugModeDefaults
        )
        self.trace = trace
        self.runUsage = runUsage
        self.includesTranscriptSpans = transcriptStore != nil
        self._transcriptStore = ObservedObject(wrappedValue: transcriptStore ?? TranscriptStore())
        self._isExpanded = State(initialValue: isExpanded)
    }

    var body: some View {
        let presentation = PipelineTracePresentation.Snapshot(
            trace: trace,
            transcriptStore: projectedTranscriptStore,
            includeDetails: isExpanded
        )
        if presentation.hasReportableContent {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isExpanded.toggle()
                        }
                    }, label: {
                        traceHeader(presentation)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()

                    if let runRecord = trace.runRecord, let absolutePath = runRecord.absolutePath {
                        Menu(content: {
                            Button("Open run log") {
                                NSWorkspace.shared.open(URL(fileURLWithPath: absolutePath))
                            }
                            Button("Reveal run log") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absolutePath)])
                            }
                        }, label: {
                            Image(systemName: "ellipsis.circle")
                                .chromeIcon(font: .burin(BurinFontSize.subheadline))
                        })
                        .chromeIconMenu()
                        .help("Debug files")
                        .accessibilityLabel("Pipeline trace actions")
                        .accessibilityHint("Open or reveal the run log for this trace")
                    }
                }

                if isExpanded {
                    Divider()
                        .padding(.top, 12)
                        .padding(.bottom, 14)

                    VStack(alignment: .leading, spacing: 10) {
                        if debugMode, !trace.warnings.isEmpty {
                            warningsSummary
                        }
                        if debugMode, let spotlight = spotlightSummary(events: presentation.events) {
                            spotlight
                        }
                        if !trace.workerUpdates.isEmpty {
                            helperSummary
                        }
                        if debugMode, !presentation.statusPills.isEmpty {
                            statusSummary(pills: presentation.statusPills)
                        }
                        if debugMode, let readiness = trace.contextReadiness {
                            contextProvenanceSummary(readiness)
                        }
                        SimpleTraceEventsView(groups: presentation.groups)
                            .padding(.top, trace.workerUpdates.isEmpty ? 0 : 2)
                        if presentation.groups.isEmpty {
                            Text("No activity yet")
                                .font(AgentTypography.font(10, minimum: 9))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.24))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(BurinColors.surfaceTint, lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(isHovering ? 0.12 : 0.0), radius: 12, y: 5)
            .onHover { isHovering = $0 }
        }
    }

    private static let headerRowHeight: CGFloat = 24

    private func traceHeader(_ presentation: PipelineTracePresentation.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(.secondary)
                Image(systemName: "list.bullet.rectangle")
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                Text("How the agent worked")
                    .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                Spacer()
                Text(formatDuration(presentation.totalDuration))
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
            }
            // The title row is as tall as the 24pt actions menu beside it, so the
            // title, the duration and the menu share one centre line.
            .frame(minHeight: Self.headerRowHeight)
            Text([presentation.headerSummary, runUsage ?? ""].metadataJoined())
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .foregroundColor(.secondary)
    }

    private var projectedTranscriptStore: TranscriptStore? {
        includesTranscriptSpans ? transcriptStore : nil
    }

    private func spotlightSummary(events: [PipelineTrace.SpanEvent]) -> AnyView? {
        guard !events.isEmpty else { return nil }

        let slowest = PipelineTracePresentation.slowestReportableStep(in: events)

        let latest = events.last
        let tokenHeavy = events
            .compactMap { event -> (PipelineTrace.SpanEvent, Int)? in
                let total = (event.inputTokens ?? 0) + (event.outputTokens ?? 0)
                return total > 0 ? (event, total) : nil
            }
            .max(by: { $0.1 < $1.1 })?.0

        return AnyView(
            VStack(alignment: .leading, spacing: 6) {
                Text("Quick read")
                    .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                    .foregroundColor(.secondary)

                HStack(spacing: 6) {
                    if let slowest {
                        insightPill(
                            icon: "tortoise",
                            title: String(localized: "Slowest step"),
                            value: "\(spanLabel(slowest)), \(formatDuration(Double(slowest.durationMs ?? 0) / 1000.0))"
                        )
                    }
                    if let tokenHeavy {
                        insightPill(
                            icon: "bolt.horizontal.circle",
                            title: String(localized: "Most context"),
                            value: "\(spanLabel(tokenHeavy)), \(formatCompactTokenCount((tokenHeavy.inputTokens ?? 0) + (tokenHeavy.outputTokens ?? 0)))"
                        )
                    }
                    if let latest {
                        insightPill(
                            icon: latest.status == .running ? "play.circle" : "clock",
                            title: latest.status == .running ? "Working on" : "Latest finished",
                            value: spanLabel(latest)
                        )
                    }
                }
            }
        )
    }

    private var helperSummary: some View {
        HStack(spacing: 6) {
            Image(systemName: "person.2")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
            Text("Helper tasks run: \(trace.workerUpdates.count)")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
        }
        .padding(.bottom, 2)
    }

    private func statusSummary(pills: [PipelineTraceStatusPill]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(pills) { pill in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(pill.tint.opacity(0.9))
                            .frame(width: 6, height: 6)
                        Text(pill.label)
                            .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(pill.tint.opacity(0.10))
                    .clipShape(Capsule())
                }
            }
        }
    }

    private func contextProvenanceSummary(_ readiness: ProjectContextReadiness) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "shippingbox")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Text("Context loaded")
                    .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                    .foregroundColor(.secondary)
                Spacer()
                Text(readiness.personStateLabel)
                    .font(AgentTypography.font(9, minimum: 8))
                    .foregroundColor(.secondary)
            }
            Text(readiness.personSummary)
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(readiness.personArtifacts.prefix(6)) { artifact in
                HStack(spacing: 6) {
                    Text(artifact.title.isEmpty ? artifact.id : artifact.title)
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(artifact.personFreshness)
                        .font(AgentTypography.font(9, minimum: 8))
                        .foregroundColor(.secondary.opacity(0.75))
                }
            }
        }
        .padding(10)
        .background(BurinColors.surfaceTint)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var warningsSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Notes")
                .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                .foregroundColor(.secondary)
            ForEach(trace.warnings.prefix(3)) { warning in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: warningIcon(for: warning.source))
                        .font(.burin(BurinFontSize.caption, weight: .medium))
                        .foregroundColor(.orange.opacity(0.8))
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(warningTitle(for: warning.source))
                            .font(AgentTypography.font(9, weight: .semibold, minimum: 8))
                            .foregroundColor(.secondary)
                        Text(warning.text)
                            .font(AgentTypography.font(10, minimum: 9))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func insightPill(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(AgentTypography.font(8, weight: .semibold, minimum: 8))
                    .foregroundColor(.secondary.opacity(0.7))
                Text(value)
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(BurinColors.surfaceTint)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct SimpleTraceEventsView: View {
    let groups: [PipelineTraceEventGroup]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(groups) { group in
                if group.isLLMGroup {
                    LLMGroupRow(events: group.events)
                } else if group.isHostCallGroup {
                    HostCallGroupRow(events: group.events)
                } else if let event = group.events.first {
                    SpanRow(event: event, phaseScript: nil)
                }
            }
        }
    }
}

// MARK: - Phase Row

// MARK: - LLM Group Row (collapsed view for consecutive model requests)

private struct LLMGroupRow: View {
    let events: [PipelineTrace.SpanEvent]
    @State private var isExpanded = false

    private var totalDurationMs: Int { events.compactMap(\.durationMs).reduce(0, +) }
    private var totalTokens: Int {
        events.compactMap { ($0.inputTokens ?? 0) + ($0.outputTokens ?? 0) }.reduce(0, +)
    }
    private var allFinished: Bool { events.allSatisfy { $0.durationMs != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.burin(BurinFontSize.micro)).foregroundColor(.gray).frame(width: 12)
                Image(systemName: "brain").font(.burin(BurinFontSize.micro)).foregroundColor(BurinColors.accent)
                Text("Model requests: \(events.count)")
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9)).foregroundColor(BurinColors.accent)
                if let iterationRange = iterationSummary(events) {
                    Text(iterationRange)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary.opacity(0.7))
                }
                if totalTokens > 0 {
                    Text("\(formatCompactTokenCount(totalTokens)) total")
                        .font(.burin(BurinFontSize.caption)).foregroundColor(.secondary.opacity(0.6))
                }
                Spacer()
                if allFinished && totalDurationMs > 0 {
                    Text(formatDuration(Double(totalDurationMs) / 1000.0))
                        .font(AgentTypography.font(10, minimum: 9)).foregroundColor(.secondary)
                } else if !allFinished {
                    ProgressView().scaleEffect(0.4).frame(width: 48)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(BurinColors.accent.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() } }

            if isExpanded {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(events) { event in
                        SpanRow(event: event, phaseScript: nil)
                    }
                }
                .padding(.leading, 20)
            }
        }
    }
}

private struct HostCallGroupRow: View {
    let events: [PipelineTrace.SpanEvent]
    @State private var isExpanded = false

    private var totalDurationMs: Int { events.compactMap(\.durationMs).reduce(0, +) }
    private var allFinished: Bool { events.allSatisfy { $0.durationMs != nil } }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.burin(BurinFontSize.micro)).foregroundColor(.gray).frame(width: 12)
                Image(systemName: "arrow.left.arrow.right")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.orange)
                Text(hostCallSummary)
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    .foregroundColor(.orange)
                    .lineLimit(1)
                Spacer()
                if allFinished && totalDurationMs > 0 {
                    Text(formatDuration(Double(totalDurationMs) / 1000.0))
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                } else if !allFinished {
                    ProgressView().scaleEffect(0.4).frame(width: 48)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() } }

            if isExpanded {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(events) { event in
                        SpanRow(event: event, phaseScript: nil)
                    }
                }
                .padding(.leading, 20)
            }
        }
    }

    private var hostCallSummary: String {
        PipelineTracePresentation.hostCallSummary(for: events)
    }
}

// MARK: - Span Row

private struct SpanRow: View {
    let event: PipelineTrace.SpanEvent
    let phaseScript: String?
    @State private var showDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: spanIcon(event.kind))
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(spanColor(event))
                    .frame(width: 12)

                Text(spanLabel(event))
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    .foregroundColor(spanColor(event))
                    .lineLimit(1)

                if let input = event.inputTokens, let output = event.outputTokens {
                    Text("\(formatCompactTokenCount(input)) in, \(formatCompactTokenCount(output)) out")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary.opacity(0.6))
                } else if event.streamingTokens > 0 && event.status == .running {
                    Text("\(formatCompactTokenCount(event.streamingTokens)) streaming")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.reasoning.opacity(0.7))
                }

                if let executor = metadataString(event, key: "executor") {
                    Text(executor)
                        .font(AgentTypography.font(9, minimum: 8))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.08))
                        .continuousCornerRadius(3)
                }

                if let errorCategory = metadataString(event, key: "error_category") {
                    Text(errorCategory)
                        .font(AgentTypography.font(9, minimum: 8))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.85))
                        .continuousCornerRadius(3)
                }

                Spacer()

                if let durationMs = event.durationMs {
                    Text(formatDuration(Double(durationMs) / 1000.0))
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(durationColor(ms: durationMs, kind: event.kind))
                } else if event.status == .running {
                    Text(formatDuration(event.elapsed))
                        .font(AgentTypography.font(10, minimum: 9))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.22))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { showDetail.toggle() } }

            if showDetail {
                VStack(alignment: .leading, spacing: 6) {
                    spanMetaGrid(event)

                    if let declaredPaths = metadataStringArray(event, key: "declared_paths"), !declaredPaths.isEmpty {
                        traceTextSection(
                            title: declaredPaths.count == 1 ? "Declared path" : "Declared paths",
                            text: declaredPaths.joined(separator: "\n"),
                            tint: BurinColors.info.opacity(0.7)
                        )
                    }

                    if let error = metadataString(event, key: "error"), !error.isEmpty {
                        traceTextSection(title: String(localized: "Error"), text: error, tint: .red.opacity(0.8))
                    }

                    if let rawInput = metadataString(event, key: "raw_input"), !rawInput.isEmpty {
                        traceTextSection(title: String(localized: "Input"), text: rawInput, tint: BurinColors.info.opacity(0.65))
                    } else if let partial = metadataString(event, key: "raw_input_partial"), !partial.isEmpty {
                        traceTextSection(title: String(localized: "Partial input"), text: partial, tint: BurinColors.info.opacity(0.65))
                    }

                    if let rawOutput = metadataString(event, key: "raw_output"), !rawOutput.isEmpty {
                        traceTextSection(title: String(localized: "Output"), text: rawOutput, tint: .secondary)
                    }

                    if !event.streamingText.isEmpty {
                        let (thinkText, outputText) = extractThinkContent(event.streamingText)
                        let callDraft = extractCallDraft(from: outputText)
                        let cleanedOutput = stripCallDraft(from: outputText)
                        if !thinkText.isEmpty {
                            traceTextSection(
                                title: String(localized: "Thinking"),
                                text: String(thinkText.suffix(300)),
                                tint: BurinColors.reasoning.opacity(0.55)
                            )
                        }
                        if !cleanedOutput.isEmpty {
                            traceTextSection(title: String(localized: "Model draft"), text: String(cleanedOutput.suffix(600)), tint: .secondary)
                        }
                        if let callDraft, !callDraft.isEmpty {
                            traceTextSection(
                                title: String(localized: "Planned action"),
                                text: String(localized: "\(callDraft)\n\nThis was raw model output, not a confirmed tool execution."),
                                tint: .orange.opacity(0.8)
                            )
                        }
                    }
                }
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.38))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.leading, 16)
                .padding(.top, 6)
            }
        }
    }

    @ViewBuilder
    private func spanMetaGrid(_ event: PipelineTrace.SpanEvent) -> some View {
        let rows = spanMetaRows(event)
        let columns = [
            GridItem(.flexible(), alignment: .leading),
            GridItem(.flexible(), alignment: .leading)
        ]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 4) {
            ForEach(rows, id: \.label) { row in
                compactMeta(row.label, row.value)
            }
        }
    }

    private func compactMeta(_ label: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(AgentTypography.font(9, weight: .medium, minimum: 8))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Text(value)
                .font(AgentTypography.font(9, minimum: 8))
                .foregroundColor(.primary)
                .lineLimit(1)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(BurinColors.surfaceTint)
        .clipShape(Capsule())
    }

    private func traceTextSection(title: String, text: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(AgentTypography.font(8, weight: .semibold, minimum: 8))
                .foregroundColor(tint)
            ScrollView {
                Text(text)
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(tint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: title == "Output" ? 150 : 80)
        }
        .padding(6)
        .background(tint.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
