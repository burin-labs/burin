//
//  RunCallInspector.swift
//  burin
//
//  The selected call of a recorded run: the request it sent fragment by
//  fragment, its response, and the tool results that followed.
//

import AppKit
import BurinCore
import Foundation
import SwiftUI

struct RunCallInspector: View {
    @ObservedObject var store: TestbenchReplayStore
    let timeline: RunTimeline

    /// Held, not observed: a caret move redraws only the detail line under its field.
    @State private var caret = RunCaretDetail()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let status = store.sourceStatus {
                    Text(status)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .accessibilityIdentifier("studio.inspector.sourceStatus")
                }
                switch store.selectedEntry {
                case .model(let call)?:
                    modelCall(call)
                case .tool(let call)?:
                    toolCall(call)
                case nil:
                    Text("Select a call.").foregroundColor(.secondary)
                }
            }
            .padding(BurinSpacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("studio.inspector")
    }

    // MARK: Model call

    @ViewBuilder
    private func modelCall(_ summary: RunModelCallSummary) -> some View {
        let detail = store.selectedCall?.id == summary.id ? store.selectedCall : nil
        header(summary, detail: detail)
        if let detail {
            request(detail)
        } else if let error = store.callError, error.id == summary.id {
            Text(error.message)
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("studio.inspector.damaged")
        } else {
            ProgressView("Loading the request…")
                .controlSize(.small)
                .accessibilityIdentifier("studio.inspector.loading")
        }
        response(summary)
        followingTools(summary)
    }

    private func header(_ call: RunModelCallSummary, detail: RunModelCall?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.md) {
                Text("Model call \(call.index)")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                if let detail, store.isEdited(detail) {
                    Text("Edited")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(.orange)
                        .help("This call's prompts have staged edits. The recording itself is unchanged.")
                }
            }
            // Model, effort, tokens and the request fingerprint are for checking a call, not for editing it.
            DisclosureGroup("Call details") {
                VStack(alignment: .leading, spacing: BurinSpacing.xs) {
                    fact(String(localized: "Model"), [detail?.provider ?? call.provider, detail?.model ?? call.model]
                        .compactMap { $0 }.joined(separator: " / "))
                    fact(String(localized: "Effort"), detail.map { $0.effort ?? "default" } ?? "…")
                    fact(String(localized: "Tokens"), "\(call.inputTokens.map(String.init) ?? "–") in, \(call.outputTokens.map(String.init) ?? "–") out")
                    if let words = RunStopReason.words(call.stopReason) {
                        fact(String(localized: "Stopped"), words).help("The provider's reason: \(call.stopReason ?? "")")
                    }
                    RunRequestIDChip(store: store, call: call)
                }
                .padding(.top, BurinSpacing.xs)
            }
            .font(.burin(BurinFontSize.body))
            .accessibilityIdentifier("studio.inspector.details")
        }
    }

    @ViewBuilder
    private func request(_ call: RunModelCall) -> some View {
        switch call.request {
        case .recorded: EmptyView()
        case .notRecorded: muted(String(localized: "This recording kept only a fingerprint of the request, not the request itself."))
        case .fileMissing: muted(String(localized: "The request's stored file is missing from the recording."))
        case .unreadable: muted(String(localized: "The request's stored file couldn't be read."))
        }
        if let system = call.system {
            section(String(localized: "System prompt")) { sourced(field: "system", text: system, call: call) }
        }
        section(String(localized: "Messages")) {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(Array(call.messages.enumerated()), id: \.offset) { index, message in
                    switch message {
                    case .recorded(let value): messageView(index: index, message: value, call: call)
                    case .fileMissing: muted(String(localized: "Message \(index + 1): stored file missing."))
                    case .notRecorded, .unreadable: muted(String(localized: "Message \(index + 1): not readable from the recording."))
                    }
                }
            }
        }
        if !call.toolNames.isEmpty {
            section(String(localized: "Tools offered")) {
                Text(call.toolNames.map(RunToolTitle.title(for:)).joined(separator: ", "))
                    .font(.burin(BurinFontSize.label))
                    .help(call.toolNames.joined(separator: ", "))
            }
        }
        if !call.otherRequestFields.isEmpty {
            DisclosureGroup("Request settings") {
                codeBlock(Self.pretty(.dict(call.otherRequestFields)))
            }
            .font(.burin(BurinFontSize.label))
        }
    }

    @ViewBuilder
    private func messageView(index: Int, message: HarnValue, call: RunModelCall) -> some View {
        let dict = message.asDict ?? [:]
        if case .string(let text)? = dict["content"], timeline.isHarnDirective(text) {
            // Burin's own context for the model, not something the person said.
            DisclosureGroup {
                sourced(field: RunCallFragments.fieldName(message: index), text: text, call: call)
            } label: {
                Text("Burin's context")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .help(String(localized: "Instructions Burin added for the model: the workspace, the goal and checks. You didn't type this."))
            .accessibilityIdentifier("studio.inspector.directive")
        } else {
            plainMessage(index: index, dict: dict, message: message, call: call)
        }
    }

    @ViewBuilder
    private func plainMessage(index: Int, dict: [String: HarnValue], message: HarnValue, call: RunModelCall) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text((dict["role"].map(\.asString) ?? "message").capitalized)
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(.secondary)
            switch dict["content"] {
            case .string(let text)?:
                sourced(field: RunCallFragments.fieldName(message: index), text: text, call: call)
            case .list(let blocks)?:
                ForEach(Array(blocks.enumerated()), id: \.offset) { blockIndex, block in
                    if let text = RunCallFragments.blockText(block) {
                        sourced(field: RunCallFragments.fieldName(message: index, block: blockIndex), text: text, call: call)
                    } else {
                        codeBlock(Self.pretty(block))
                    }
                }
            default:
                codeBlock(Self.pretty(message))
            }
        }
    }

    /// Request text, fragment by fragment, with the files it came from named above it.
    /// Reads the fragments built with the call; only the staged wording is looked up per render.
    @ViewBuilder
    private func sourced(field: String, text: String, call: RunModelCall) -> some View {
        if let built = store.selectedFragments?.callID == call.id ? store.selectedFragments?.fields[field] : nil {
            sourced(field: field, built: built, call: call)
        } else {
            codeBlock(text)
        }
    }

    private func sourced(field: String, built: RunCallFragments.Field, call: RunModelCall) -> some View {
        let fragments = built.fragments.map { fragment in
            RunTextFragment(
                run: fragment.run,
                provenance: fragment.provenance,
                staged: fragment.run.renderID.flatMap { id in
                    fragment.run.span.flatMap { store.changeSet.edit(renderID: id, outputStart: $0.outputStart)?.replacement }
                }
            )
        }
        let files = built.files
        return VStack(alignment: .leading, spacing: 4) {
            if built.fragments.contains(where: { $0.provenance.kind == .ambiguous }) {
                Text("Multiple prompt sources match some text. Select a file to inspect it; ambiguous text cannot be edited here.")
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(.secondary)
            }
            // One file is a link; several are one menu, never a row of columns too narrow to read.
            if let file = files.first, files.count == 1 {
                Button(file.name) { store.openSource(renderID: file.renderID, span: nil) }
                    .buttonStyle(.plain)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                    .foregroundColor(BurinColors.accent)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("Open \(file.name)")
                    .accessibilityLabel("Prompt sources and possible matches")
            } else if !files.isEmpty {
                Menu {
                    ForEach(files, id: \.uri) { file in
                        Button(URL(fileURLWithPath: file.name).lastPathComponent) {
                            store.openSource(renderID: file.renderID, span: nil)
                        }
                        .help(file.name)
                    }
                } label: {
                    Text("\(files.count) prompt files")
                        .font(.burin(BurinFontSize.body))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .foregroundColor(BurinColors.accent)
                .help(files.map(\.name).joined(separator: "\n"))
                .accessibilityLabel("Prompt sources and possible matches")
            }
            // Editable text first; text the runtime added folds to one line beneath it,
            // but only beside prompt-file text, so a plain message still reads in full.
            let segments = RunFragmentSegment.split(
                fragments.map { ($0.provenance.runtimeAdded, $0.run.text.allSatisfy(\.isWhitespace)) },
                foldRuntime: !files.isEmpty
            )
            VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                ForEach(segments.filter { !$0.runtimeAdded }, id: \.range.lowerBound) { segment in
                    sourcedText(fragments, segment.range, field: field, call: call)
                }
                ForEach(segments.filter(\.runtimeAdded), id: \.range.lowerBound) { segment in
                    DisclosureGroup {
                        sourcedText(fragments, segment.range, field: field, call: call)
                    } label: {
                        Text("Added by the runtime, not editable")
                            .font(.burin(BurinFontSize.body))
                            .foregroundStyle(.secondary)
                    }
                    .help(fragments[segment.range.lowerBound].provenance.detail)
                    .accessibilityIdentifier("studio.inspector.runtime.\(field).\(segment.range.lowerBound)")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("studio.inspector.text.\(field)")
            RunCaretDetailLine(caret: caret, field: field)
        }
    }

    /// One stretch of a field's fragments in its own text view; indexes map back to the whole field.
    private func sourcedText(_ fragments: [RunTextFragment], _ range: Range<Int>, field: String, call: RunModelCall) -> some View {
        let offset = range.lowerBound
        return RunSourcedTextView(
            fragments: Array(fragments[range]),
            contentKey: "\(call.id)/\(field)/\(offset)/\(store.changeSetGeneration)",
            onEdit: { index, newText in store.stage(fragments[offset + index], text: newText, in: call) },
            onOpenSource: { index in
                let fragment = fragments[offset + index]
                if let id = fragment.run.renderID { store.openSource(renderID: id, span: fragment.run.span) }
            },
            onCaret: { [caret] index in caret.show(field: field, detail: index.map { fragments[offset + $0].provenance.detail }) }
        )
        .background(fragments[range].contains { $0.staged != nil } ? Color.yellow.opacity(0.14) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                .strokeBorder(BurinColors.border)
        )
    }

    // MARK: Response and tools

    private func response(_ call: RunModelCallSummary) -> some View {
        section(String(localized: "Response")) {
            VStack(alignment: .leading, spacing: 6) {
                switch call.response {
                case .recorded:
                    if let text = call.responseText, !text.isEmpty { codeBlock(text) }
                    ForEach(Array(call.responseToolCalls.enumerated()), id: \.offset) { _, toolCall in
                        let name = toolCall.asDict?["name"].flatMap(RunText.text) ?? "tool"
                        Text("Asked to \(RunToolTitle.title(for: name).lowercased())")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                            .help(name)
                        if let arguments = toolCall.asDict?["arguments"], arguments.asDict?.isEmpty == false {
                            codeBlock(Self.pretty(arguments))
                        }
                    }
                    if call.responseText?.isEmpty ?? true, call.responseToolCalls.isEmpty {
                        muted(String(localized: "No response text or tool calls."))
                    }
                case .notRecorded: muted(String(localized: "The response wasn't recorded."))
                case .fileMissing: muted(String(localized: "The response's stored file is missing from the recording."))
                case .unreadable: muted(String(localized: "The response's stored file couldn't be read."))
                }
            }
        }
    }

    @ViewBuilder
    private func followingTools(_ call: RunModelCallSummary) -> some View {
        let results = timeline.toolCalls(after: call.index)
        if !results.isEmpty {
            section(String(localized: "Tool results that followed")) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(results) { toolResult($0) }
                }
            }
        }
    }

    @ViewBuilder
    private func toolCall(_ call: RunToolCall) -> some View {
        Text(RunToolTitle.title(for: call.tool))
            .font(.burin(BurinFontSize.headline, weight: .semibold))
            .help(call.tool)
        toolResult(call)
        if let requester = timeline.modelCall(index: call.afterCalls) {
            Button("Show model call \(requester.index)") { store.selectedSeq = requester.seq }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
        }
    }

    private func toolResult(_ call: RunToolCall) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(RunToolTitle.title(for: call.tool))
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .help(call.tool)
                Text(call.outcomeKind)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            if !call.effectPaths.isEmpty {
                Text("Changed " + call.effectPaths.joined(separator: ", "))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.green)
            }
            if let unservable = call.unservable {
                Text("Can't be replayed: \(unservable)")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.orange)
            }
            codeBlock(call.outcomeText)
        }
    }

    // MARK: Building blocks

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
            Text(label)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(value.isEmpty ? "–" : value)
                .font(.burin(BurinFontSize.body))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundColor(.secondary)
            content()
        }
    }

    private func codeBlock(_ text: String) -> some View {
        Text(text.isEmpty ? "(empty)" : text)
            .font(.burin(BurinFontSize.label, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(BurinColors.surfaceSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func muted(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.secondary)
    }

    private static func pretty(_ value: HarnValue) -> String {
        (try? value.jsonString(prettyPrinted: true)) ?? value.description
    }
}

/// Where the text at the insertion point came from, for the field holding it.
@MainActor
final class RunCaretDetail: ObservableObject {
    @Published private(set) var field: String?
    @Published private(set) var detail: String?

    func show(field: String, detail: String?) {
        guard self.field != field || self.detail != detail else { return }
        self.field = detail == nil ? nil : field
        self.detail = detail
    }
}

private struct RunCaretDetailLine: View {
    @ObservedObject var caret: RunCaretDetail
    let field: String

    var body: some View {
        if caret.field == field, let detail = caret.detail {
            Text(detail)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

/// The request's fingerprint as a small chip; click copies it.
struct RunRequestIDChip: View {
    @ObservedObject var store: TestbenchReplayStore
    let call: RunModelCallSummary
    @State private var copied = false

    var body: some View {
        if !call.requestID.isEmpty {
            Button {
                store.copyRequestID(call)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            } label: {
                HStack(spacing: 4) {
                    Text(copied ? "Copied" : "Request ID")
                        .foregroundColor(.secondary)
                    Text(String(call.requestID.prefix(8)))
                        .font(.burin(BurinFontSize.label, design: .monospaced))
                }
                .font(.burin(BurinFontSize.label))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(BurinColors.surfaceSubtle))
                .overlay(Capsule().stroke(Color.secondary.opacity(0.25)))
            }
            .buttonStyle(.plain)
            .help("Fingerprint of the exact request. A replayed call must match it. Click to copy.")
            .accessibilityLabel(copied ? "Request ID copied" : "Copy request ID \(call.requestID.prefix(8))")
            .accessibilityIdentifier("studio.inspector.requestID")
        }
    }
}
