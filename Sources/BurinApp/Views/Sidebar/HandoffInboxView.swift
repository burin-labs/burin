//
//  HandoffInboxView.swift
//  burin
//
//  Persona handoff inbox for typed Harn handoff artifacts.
//

import AppKit
import BurinCore
import SwiftUI

struct HandoffInboxView: View {
    let requests: [HandoffRequestSummary]
    let onAction: (
        HandoffRequestSummary,
        PersonaHandoffActionKind,
        String?,
        String?,
        AgentHandoffReceiptLink?
    ) -> Void

    var body: some View {
        Group {
            if requests.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text("No pending handoffs")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    Text("Persona-to-persona and persona-to-human handoffs will appear here.")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(BurinSpacing.lg)
            } else {
                LazyVStack(spacing: BurinSpacing.md) {
                    ForEach(requests) { request in
                        HandoffRequestRowView(request: request, onAction: onAction)
                    }
                }
            }
        }
    }
}

private struct HandoffRequestRowView: View {
    let request: HandoffRequestSummary
    let onAction: (
        HandoffRequestSummary,
        PersonaHandoffActionKind,
        String?,
        String?,
        AgentHandoffReceiptLink?
    ) -> Void

    @State private var reassignedTarget = ""
    @State private var downstreamReceipt = ""
    @State private var isShowingDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            header
            Text(request.task.isEmpty ? request.reason : request.task)
                .font(.burin(BurinFontSize.body))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            metadata
            controls
        }
        .padding(BurinSpacing.md)
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                .stroke(statusTint.opacity(0.35), lineWidth: 1)
        )
        .sheet(isPresented: $isShowingDetail) {
            HandoffDetailView(request: request)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: BurinSpacing.sm) {
            Image(systemName: "arrow.triangle.branch")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(statusTint)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(request.title)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .lineLimit(1)
                Text(request.handoff.kind)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Text(request.status.label)
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(statusTint)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(statusTint.opacity(0.12))
                .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    @ViewBuilder
    private var metadata: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !request.reason.isEmpty {
                Text(request.reason)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            if let deadline = request.deadlineText {
                Label(deadline, systemImage: "calendar.badge.clock")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(request.status == .stale ? .orange : .secondary)
            }
            if !request.openQuestionTexts.isEmpty {
                Text("Questions: \(request.openQuestionTexts.joined(separator: "; "))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            if !request.allowedSideEffectTexts.isEmpty {
                Text("Allowed: \(request.allowedSideEffectTexts.joined(separator: ", "))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            if let downstreamReceiptText = request.downstreamReceiptText {
                Text("Downstream: \(downstreamReceiptText)")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(spacing: BurinSpacing.sm) {
                compactButton(String(localized: "Accept"), primary: true) {
                    onAction(request, .accept, nil, nil, nil)
                }
                compactButton(String(localized: "Reject")) {
                    onAction(request, .reject, "Rejected from the IDE handoff inbox.", nil, nil)
                }
                compactButton(String(localized: "Clarify")) {
                    onAction(
                        request,
                        .askClarification,
                        "Clarification requested from the IDE handoff inbox.",
                        nil,
                        nil
                    )
                }
                compactButton(String(localized: "Issue")) {
                    onAction(request, .convertToIssue, "Converted to an issue from the IDE.", nil, nil)
                }
                Spacer()
                compactButton(String(localized: "Open")) {
                    isShowingDetail = true
                }
            }

            HStack(spacing: BurinSpacing.sm) {
                TextField("Reassign target", text: $reassignedTarget)
                    .textFieldStyle(.burin)
                compactButton(String(localized: "Reassign")) {
                    let target = reassignedTarget.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !target.isEmpty else { return }
                    onAction(request, .reassign, nil, target, nil)
                    reassignedTarget = ""
                }
                .disabled(reassignedTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack(spacing: BurinSpacing.sm) {
                TextField("Downstream receipt URL or path", text: $downstreamReceipt)
                    .textFieldStyle(.burin)
                compactButton(String(localized: "Resolve")) {
                    let receiptText = downstreamReceipt.trimmingCharacters(in: .whitespacesAndNewlines)
                    let receipt = AgentHandoffReceiptLink(
                        kind: "downstream_receipt",
                        path: receiptText.hasPrefix("/") ? receiptText : nil,
                        href: receiptText.hasPrefix("http") ? receiptText : nil
                    )
                    onAction(request, .resolve, nil, nil, receiptText.isEmpty ? nil : receipt)
                    downstreamReceipt = ""
                }
                .disabled(downstreamReceipt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    @ViewBuilder
    private func compactButton(
        _ title: String,
        primary: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        if primary {
            Button(title, action: action)
                .buttonStyle(.burinPrimary)
                .controlSize(.small)
        } else {
            Button(title, action: action)
                .buttonStyle(.burinStandard)
                .controlSize(.small)
        }
    }

    private var statusTint: Color {
        switch request.status {
        case .pending, .clarificationRequested, .reassigned, .convertedToIssue:
            return BurinColors.accent
        case .stale:
            return .orange
        case .accepted, .resolved:
            return .green
        case .rejected:
            return .red
        }
    }
}

private struct HandoffDetailView: View {
    let request: HandoffRequestSummary

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BurinSpacing.md) {
                Text(request.title)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                detailRow(String(localized: "Task"), request.task)
                detailRow(String(localized: "Reason"), request.reason)
                detailRow(String(localized: "Deadline"), request.deadlineText)
                detailRow(String(localized: "Parent run"), request.handoff.parentRunID)
                detailList(String(localized: "Evidence"), request.evidenceTexts)
                detailList(String(localized: "Open questions"), request.openQuestionTexts)
                detailList(String(localized: "Allowed side effects"), request.allowedSideEffectTexts)
                sourceReceiptsSection
                if let downstreamReceiptText = request.downstreamReceiptText {
                    detailRow(String(localized: "Downstream receipt"), downstreamReceiptText)
                }
            }
            .padding()
        }
        .frame(minWidth: 520, minHeight: 420)
    }

    @ViewBuilder
    private func detailRow(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                Text(value)
                    .font(.burin(BurinFontSize.body))
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func detailList(_ label: String, _ values: [String]) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(label)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                ForEach(values, id: \.self) { value in
                    HStack(alignment: .firstTextBaseline) {
                        Text(value)
                            .font(.burin(BurinFontSize.body))
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var sourceReceiptsSection: some View {
        if !request.sourceReceipts.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Source receipts")
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                ForEach(Array(request.sourceReceipts.enumerated()), id: \.offset) { _, receipt in
                    HStack(alignment: .firstTextBaseline) {
                        Text(receipt.displayText)
                            .font(.burin(BurinFontSize.body))
                            .textSelection(.enabled)
                        if let url = sourceReceiptURL(receipt) {
                            Button("Open") {
                                NSWorkspace.shared.open(url)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func sourceReceiptURL(_ receipt: AgentHandoffReceiptLink) -> URL? {
        if let href = receipt.href, let url = openURL(from: href) {
            return url
        }
        if let path = receipt.path, let url = openURL(from: path) {
            return url
        }
        return openURL(from: receipt.displayText)
    }

    private func openURL(from value: String) -> URL? {
        if let url = URL(string: value), url.scheme?.hasPrefix("http") == true {
            return url
        }
        if let urlText = firstHTTPURL(in: value), let url = URL(string: urlText) {
            return url
        }
        if value.hasPrefix("/") {
            // F25 mitigation: restrict file:// paths surfaced through
            // agent/pipeline receipts to the project workspace or the
            // user's ~/.burin/ tree. Without scoping, an attacker-
            // controlled receipt link could open /Applications/<any
            // installed app> (Calculator, …) — NSWorkspace.shared.open
            // launches it without any further confirmation.
            guard HandoffInboxFileScope.isAllowed(path: value) else {
                return nil
            }
            return URL(fileURLWithPath: value)
        }
        return nil
    }

    private func firstHTTPURL(in value: String) -> String? {
        let pattern = #"https?://[^\s"'<>]+"#
        let searchRange = NSRange(value.startIndex..<value.endIndex, in: value)
        guard
            let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: value, range: searchRange),
            let range = Range(match.range, in: value)
        else {
            return nil
        }
        return String(value[range])
    }
}

/// F25 mitigation. Decides whether a `file://` URL from a handoff receipt
/// is safe to hand to `NSWorkspace.shared.open`. Only paths inside the
/// currently-opened project workspace, or inside the user's Burin state
/// state directory, are considered safe. Everything else (anywhere in
/// /Applications, anywhere in the user's home that isn't that state dir, ...)
/// is refused to prevent agent-generated receipts from launching
/// arbitrary apps or files.
@MainActor
enum HandoffInboxFileScope {
    static func isAllowed(path: String) -> Bool {
        let normalized = (path as NSString).standardizingPath
        let candidate = URL(fileURLWithPath: normalized).standardizedFileURL.path
        for root in allowedRoots() {
            let rootPath = URL(fileURLWithPath: root).standardizedFileURL.path
            if candidate == rootPath || candidate.hasPrefix(rootPath + "/") {
                return true
            }
        }
        return false
    }

    private static func allowedRoots() -> [String] {
        var roots: [String] = []
        // Project workspace scope — same source the F5 assistive router
        // uses, so the two paths stay in sync.
        if let project = AssistiveCommandRouter.projectRootProvider(), !project.isEmpty {
            roots.append((project as NSString).standardizingPath)
        }
        // User-scope state dir.
        let burinDir = BurinPlatformPaths.burinDirectory
        roots.append((burinDir as NSString).standardizingPath)
        return roots
    }
}
