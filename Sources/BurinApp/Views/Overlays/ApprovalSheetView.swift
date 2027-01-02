//
//  ApprovalSheetView.swift
//  burin
//
//  Modal sheet that surfaces the cross-surface `ApprovalQueue`. Replaces
//  the prior text-input prompt jammed into `manager.agentQuestion` —
//  shows queue depth, risk badges, scope details, and lets the user
//  bulk-approve/deny + persist a "remember" rule in one stroke.
//

import BurinCore
import SwiftUI

extension View {
    /// Attach a tool-approval sheet to a view. The sheet auto-opens when
    /// the queue has any pending request and closes again as the queue
    /// drains. Dismissal without an explicit decision cancels every
    /// outstanding request — surfaces should not silently auto-approve.
    func approvalSheet(observer: ApprovalQueueObserver, isEnabled: Bool = true) -> some View {
        modifier(ApprovalSheetModifier(observer: observer, isEnabled: isEnabled))
    }
}

private struct ApprovalSheetModifier: ViewModifier {
    @ObservedObject var observer: ApprovalQueueObserver
    let isEnabled: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: binding) {
            ApprovalSheetView(observer: observer)
        }
    }

    private var binding: Binding<Bool> {
        Binding(
            get: { isEnabled && !observer.pending.isEmpty },
            set: { isPresented in
                guard isEnabled, !isPresented, !observer.pending.isEmpty else { return }
                observer.clearAll(reason: "Cancelled by user")
            }
        )
    }
}

struct ApprovalSheetView: View {
    @ObservedObject var observer: ApprovalQueueObserver

    @State private var selection: Set<String> = []
    @State private var scope: ApprovalQueue.Scope = .oneShot
    @FocusState private var allowButtonFocused: Bool

    var body: some View {
        // The folder question comes first: answering it decides every call
        // waiting on it, and it reads as a question about the folder rather
        // than as one more tool approval.
        if let trustAsk = observer.pending.first(where: { $0.request.isWorkspaceTrustAsk }) {
            WorkspaceTrustAskView(item: trustAsk, observer: observer)
        } else {
            approvalList
        }
    }

    private var approvalList: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 540, idealWidth: 620, maxWidth: 720, minHeight: 360, idealHeight: 440)
        .onChange(of: observer.pending) { _, newValue in
            // Drop selections that no longer exist (resolved elsewhere
            // — e.g. from a programmatic clearAll or from harn auto-grant)
            // and seed a default selection so the action buttons aren't
            // permanently disabled.
            let live = Set(newValue.map(\.id))
            selection.formIntersection(live)
            if selection.isEmpty, let first = newValue.first {
                selection = [first.id]
            }
            focusPrimaryActionIfNeeded()
        }
        .onAppear {
            if let first = observer.pending.first {
                selection = [first.id]
            }
            focusPrimaryActionIfNeeded()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tool approval")
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(BurinColors.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Tool approval")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Text(headerSubtitle)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(.secondary)
            }
            Spacer()
            if observer.pending.count > 1 {
                Button(allSelected ? "Clear selection" : "Select all") {
                    if allSelected {
                        selection.removeAll()
                    } else {
                        selection = Set(observer.pending.map(\.id))
                    }
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(allSelected ? "Clear approval selection" : "Select all approval requests")
                .accessibilityHint("Choose which pending requests are included when allowing or denying")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var headerSubtitle: String {
        let count = observer.pending.count
        switch count {
        case 0: return "No pending requests"
        case 1: return "1 pending request"
        default: return "\(count) pending requests — selecting \(selection.count)"
        }
    }

    private var allSelected: Bool {
        !observer.pending.isEmpty && selection.count == observer.pending.count
    }

    // MARK: - Content

    private var content: some View {
        Group {
            if observer.pending.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(observer.pending) { item in
                            ApprovalRowView(
                                item: item,
                                isSelected: selection.contains(item.id),
                                onToggle: { toggleSelection(item.id) }
                            )
                            Divider()
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.4))
        .accessibilityLabel("Pending approval requests")
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Spacer()
            Text("All caught up")
                .font(.burin(BurinFontSize.title))
                .foregroundColor(.secondary)
            Text("New approval requests will appear here.")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toggleSelection(_ id: String) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if canRemember { scopePicker }
            HStack(spacing: 8) {
                Button(role: .destructive) {
                    decide(approved: false)
                } label: {
                    Label(buttonLabel(verb: "Deny"), systemImage: "xmark.circle")
                }
                .keyboardShortcut(.cancelAction)
                .disabled(selection.isEmpty)
                .accessibilityHint("Deny the selected approval requests")

                Button {
                    decide(approved: true)
                } label: {
                    Label(buttonLabel(verb: "Allow"), systemImage: "checkmark.circle")
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.burinPrimary)
                .disabled(selection.isEmpty)
                .focused($allowButtonFocused)
                .accessibilityHint("Allow the selected approval requests")

                Spacer()

                Button("Cancel all") {
                    observer.clearAll(reason: "Cancelled by user")
                }
                .buttonStyle(.borderless)
                .disabled(observer.pending.isEmpty)
                .accessibilityHint("Deny every pending request and close the approval sheet")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    /// Nothing to remember when every selected question comes back each time.
    private var canRemember: Bool {
        observer.pending.contains { selection.contains($0.id) && !$0.request.needsThePerson }
    }

    private var scopePicker: some View {
        Picker("Remember for", selection: $scope) {
            Text("Just this time").tag(ApprovalQueue.Scope.oneShot)
            Text("This session").tag(ApprovalQueue.Scope.session)
            Text("This workspace").tag(ApprovalQueue.Scope.alwaysWorkspace)
            Text("Always (user)").tag(ApprovalQueue.Scope.alwaysUser)
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: .infinity)
        .labelsHidden()
        .accessibilityLabel("Remember approval for")
    }

    private func buttonLabel(verb: String) -> String {
        if selection.count <= 1 { return verb }
        return "\(verb) \(selection.count)"
    }

    private func decide(approved: Bool) {
        let ids = Array(selection)
        guard !ids.isEmpty else { return }
        let reason = approved
            ? "Allowed by user"
            : "Denied by user"
        observer.bulkResolve(
            ids: ids,
            decision: AgentToolApprovalDecision(approved: approved, reason: reason),
            scope: scope
        )
        selection.removeAll()
    }

    private func focusPrimaryActionIfNeeded() {
        guard !observer.pending.isEmpty else { return }
        DispatchQueue.main.async {
            allowButtonFocused = true
        }
    }
}

/// "Let Burin edit files and run commands in this folder?" asked mid-turn, the
/// first time an Agent turn needs to change an untrusted folder. Trust records
/// the folder as trusted and the turn carries on; Not now keeps it read-only.
private struct WorkspaceTrustAskView: View {
    let item: ApprovalQueue.PendingApproval
    @ObservedObject var observer: ApprovalQueueObserver

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(BurinColors.accent)
                    .accessibilityHidden(true)
                Text("Let Burin edit files and run commands in this folder?")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Burin can read this folder either way. Trust it only if you trust where its files came from.")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(item.request.displaySummary)
                .font(.burin(BurinFontSize.bodyLarge))
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Spacer()
                Button("Not now") { answer(trust: false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Keep this folder read-only")
                Button("Trust") { answer(trust: true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.burinPrimary)
                    .accessibilityHint("Trust this folder and continue the turn")
            }
        }
        .padding(20)
        .frame(minWidth: 460, idealWidth: 520, maxWidth: 620)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Trust this folder")
    }

    private func answer(trust: Bool) {
        // One answer for the folder settles every call waiting on it.
        observer.bulkResolve(
            ids: observer.pending.filter(\.request.isWorkspaceTrustAsk).map(\.id),
            decision: AgentToolApprovalDecision(approved: trust, reason: trust ? "Folder trusted" : nil),
            scope: .oneShot
        )
    }
}

private struct ApprovalRowView: View {
    let item: ApprovalQueue.PendingApproval
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            checkbox
            VStack(alignment: .leading, spacing: 6) {
                topLine
                if !riskLabels.isEmpty {
                    riskRow
                }
                if let heldReason = item.request.heldReason {
                    Text(heldReason)
                        .font(.callout)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let summary = item.request.cardSummary {
                    Text(summary)
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(.primary)
                        .textSelection(.enabled)
                }
                if !details.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                            Text("• \(detail)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .background(isSelected ? BurinColors.accentSubtle : Color.clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ApprovalRequestAccessibility.label(for: item))
        .accessibilityValue(ApprovalRequestAccessibility.value(isSelected: isSelected))
        .accessibilityHint(ApprovalRequestAccessibility.hint)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text("Toggle selection"), onToggle)
    }

    private var topLine: some View {
        HStack(spacing: 6) {
            Image(systemName: "terminal")
                .font(.caption)
                .foregroundColor(.secondary)
            Text(item.request.toolName)
                .font(.subheadline.weight(.semibold))
                .textSelection(.enabled)
            if item.request.heldReason == nil, let reason = item.request.cardReason {
                Text("— \(reason)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var checkbox: some View {
        Image(systemName: isSelected ? "checkmark.square.fill" : "square")
            .font(.system(size: 16))
            .foregroundColor(isSelected ? BurinColors.accent : .secondary)
            .accessibilityHidden(true)
    }

    private var riskLabels: [String] { item.request.riskLabels }

    private var riskRow: some View {
        HStack(spacing: 4) {
            ForEach(riskLabels, id: \.self) { label in
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(BurinColors.warningMuted)
                    )
                    .foregroundColor(.orange)
            }
        }
    }

    private var details: [String] { item.request.scopeDetails }
}

private extension PermissionApprovalRequest {
    /// The one reason a card gives: why the call was held for the person when
    /// there is one, otherwise the policy's own reason. The visible row and its
    /// accessibility label both read this, so they never give different reasons.
    var cardReason: String? {
        heldReason ?? policyReason?.nilIfEmpty
    }

    /// What the call does. A call without a command, path or address falls back
    /// to the policy's reason, which a card with a held reason already gives.
    var cardSummary: String? {
        heldReason != nil && displaySummary == policyReason ? nil : displaySummary
    }
}

enum ApprovalRequestAccessibility {
    static let hint = String(localized: "Toggle whether this request is included when allowing or denying selected requests")

    static func label(for item: ApprovalQueue.PendingApproval) -> String {
        var pieces = [[item.request.toolName, item.request.cardSummary].compactMap(\.self).joined(separator: ": ")]
        if let reason = item.request.cardReason {
            pieces.append(reason)
        }
        pieces.append(contentsOf: item.request.riskLabels)
        pieces.append(contentsOf: item.request.scopeDetails)
        var seen = Set<String>()
        return pieces.compactMap { piece in
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else {
                return nil
            }
            return trimmed
        }
        .joined(separator: ", ")
    }

    static func value(isSelected: Bool) -> String {
        isSelected ? String(localized: "Selected") : String(localized: "Not selected")
    }
}
