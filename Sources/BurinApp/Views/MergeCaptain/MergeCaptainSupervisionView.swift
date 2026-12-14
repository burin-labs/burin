//
//  MergeCaptainSupervisionView.swift
//  BurinApp
//
//  Operator-facing surface for the merge_captain persona. Renders the
//  Harn-emitted sweep summary plus persona lifecycle status, with repo
//  tabs, PR cards, pending-approval queue, repair workers, and final
//  receipts. All state comes from the Harn JSON contract via
//  `MergeCaptainSupervisionStore`; this view does not invent merge
//  state.
//

import SwiftUI
import BurinCore

struct MergeCaptainSupervisionView: View {
    @StateObject var store: MergeCaptainSupervisionStore
    @State private var selectedRepo: String?
    @State private var selectedTab: SupervisionTab = .pullRequests

    let onClose: () -> Void

    enum SupervisionTab: String, CaseIterable, Identifiable {
        case pullRequests
        case approvals
        case repairWorkers
        case receipts

        var id: String { rawValue }

        var label: String {
            switch self {
            case .pullRequests: return String(localized: "Pull requests")
            case .approvals: return String(localized: "Approvals")
            case .repairWorkers: return String(localized: "Repair workers")
            case .receipts: return String(localized: "Receipts")
            }
        }

        var systemImage: String {
            switch self {
            case .pullRequests: return "rectangle.stack"
            case .approvals: return "hand.raised"
            case .repairWorkers: return "wrench.and.screwdriver"
            case .receipts: return "doc.text"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 880, minHeight: 600)
        .task { await store.refresh() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox.and.arrow.backward")
                        .foregroundColor(BurinColors.accent)
                    Text("Merge Captain")
                        .font(.burin(BurinFontSize.title, weight: .semibold))
                }
                Text("Multi-repo PR queue captain. Harn owns orchestration; this surface mirrors the latest sweep + lifecycle JSON.")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
            Spacer()
            lifecyclePills
            controls
        }
        .padding(20)
    }

    private var lifecyclePills: some View {
        HStack(spacing: 8) {
            if let lifecycle = store.lifecycle {
                PersonaPill(text: lifecycle.state.displayName, tone: tone(for: lifecycle.state))
                if lifecycle.queuedEvents > 0 {
                    PersonaPill(text: "Queued: \(lifecycle.queuedEvents)", tone: .warning)
                }
                if lifecycle.disabledEvents > 0 {
                    PersonaPill(text: "DLQ: \(lifecycle.disabledEvents)", tone: .warning)
                }
                if let budget = lifecycle.budget,
                   let remaining = budget.remainingTodayUsd {
                    PersonaPill(
                        text: String(format: "$%.2f left today", remaining),
                        tone: budget.exhausted ? .warning : .neutral
                    )
                }
            } else if store.isLoading {
                ProgressView().scaleEffect(0.6)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button {
                Task { await store.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r", modifiers: [.command])
            .disabled(store.isLoading)

            Button {
                Task { await store.pause() }
            } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .disabled(store.lifecycle?.state == .paused || store.lifecycle?.state == .disabled)

            Button {
                Task { await store.resume() }
            } label: {
                Label("Resume", systemImage: "play.fill")
            }
            .disabled(store.lifecycle?.state != .paused)

            Button(role: .destructive) {
                Task { await store.disable() }
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .disabled(store.lifecycle?.state == .disabled)

            Button("Close", action: onClose)
                .keyboardShortcut(.cancelAction)
        }
    }

    private func tone(for state: MergeCaptainLifecycle.State) -> PersonaPillTone {
        switch state {
        case .running: return .success
        case .starting, .draining, .paused: return .warning
        case .failed, .disabled: return .warning
        case .inactive, .idle: return .neutral
        case .unknown: return .muted
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let snapshot = store.snapshot {
            HSplitView {
                repoSidebar(snapshot: snapshot)
                    .frame(minWidth: 200, idealWidth: 230, maxWidth: 280)
                repoDetail(snapshot: snapshot)
                    .frame(minWidth: 540)
            }
        } else if store.isLoading {
            VStack(spacing: 8) {
                ProgressView().scaleEffect(1.1)
                Text("Running merge_captain sweep…")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = store.lastError {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundColor(.orange)
                Text("Sweep failed")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Text(error)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                Button("Retry") { Task { await store.refresh() } }
                    .keyboardShortcut(.defaultAction)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyView()
        }
    }

    // MARK: - Sidebar

    private func repoSidebar(snapshot: MergeCaptainSupervisionState) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sweepHeadline(snapshot: snapshot)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Repos")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(.secondary)
                        .padding(.bottom, 4)
                    ForEach(snapshot.repos, id: \.self) { repo in
                        repoRow(repo: repo, snapshot: snapshot)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .background(BurinColors.surfaceSubtle.opacity(0.4))
    }

    private func sweepHeadline(snapshot: MergeCaptainSupervisionState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Sweep")
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(.secondary)
            Text("\(snapshot.sweep.prCount) PRs across \(snapshot.repos.count) repos")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            Text("id: \(snapshot.sweep.sweepId)")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func repoRow(repo: String, snapshot: MergeCaptainSupervisionState) -> some View {
        let count = snapshot.sweep.byRepo[repo] ?? 0
        let isSelected = (selectedRepo ?? snapshot.repos.first) == repo
        return Button {
            selectedRepo = repo
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .foregroundColor(BurinColors.accent)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(repoShortName(repo))
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(.primary)
                    Text("\(count) PRs")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(isSelected ? BurinColors.accentSubtle : Color.clear)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .buttonStyle(.plain)
    }

    private func repoShortName(_ repo: String) -> String {
        repo.split(separator: "/").last.map(String.init) ?? repo
    }

    // MARK: - Detail

    private func repoDetail(snapshot: MergeCaptainSupervisionState) -> some View {
        let repo = selectedRepo ?? snapshot.repos.first ?? ""
        let receipts = snapshot.receipts(for: repo)
        let approvals = snapshot.pendingApprovals.filter { $0.receipt.repo == repo }
        let workers = snapshot.repairWorkers.filter { $0.repo == repo }
        let finals = snapshot.finalReceipts.filter { $0.repo == repo }
        return VStack(alignment: .leading, spacing: 0) {
            tabBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch selectedTab {
                    case .pullRequests:
                        ForEach(receipts) { receipt in
                            MergeCaptainPRCard(receipt: receipt)
                        }
                        if receipts.isEmpty {
                            emptyRepoMessage(String(localized: "No PRs in scope for this repo this sweep."))
                        }
                    case .approvals:
                        ForEach(approvals) { request in
                            MergeCaptainApprovalCard(request: request)
                        }
                        if approvals.isEmpty {
                            emptyRepoMessage(String(localized: "No PRs in this repo are blocked on human approval."))
                        }
                    case .repairWorkers:
                        ForEach(workers) { receipt in
                            MergeCaptainRepairWorkerCard(receipt: receipt)
                        }
                        if workers.isEmpty {
                            emptyRepoMessage(String(localized: "No repair workers dispatched for this repo this sweep."))
                        }
                    case .receipts:
                        ForEach(finals) { receipt in
                            MergeCaptainReceiptCard(receipt: receipt)
                        }
                        if finals.isEmpty {
                            emptyRepoMessage(String(localized: "No final merge / blocked receipts for this repo this sweep."))
                        }
                    }
                }
                .padding(20)
            }
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SupervisionTab.allCases) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 11))
                        Text(tab.label)
                            .font(.burin(BurinFontSize.body, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(selectedTab == tab ? BurinColors.accentSubtle : Color.clear)
                    .continuousCornerRadius(BurinCornerRadius.sm)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func emptyRepoMessage(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.body))
            .foregroundColor(.secondary)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if let snapshot = store.snapshot {
                Text("Sweep at \(formatTimestamp(snapshot.generatedAt))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                Spacer()
                Text(byStateSummary(snapshot.sweep.byState))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    private func byStateSummary(_ byState: [String: Int]) -> String {
        let ordered = byState.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
        return ordered.map { "\($0.value) \($0.key)" }.metadataJoined()
    }
}
