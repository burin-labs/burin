//
//  ProjectSidebarView.swift
//  burin
//
//  Tabbed project sidebar host for files + local Harn orchestrator views.
//

import SwiftUI
import BurinCore

enum ProjectSidebarTab: String, CaseIterable, Identifiable {
    case files = "Files"
    case tasks = "Tasks"
    case inbox = "Inbox"
    case slices = "Slices"
    case trust = "Trust"
    case triggers = "Triggers"
    case runs = "Runs"
    case replay = "Replay"
    case dlq = "Failed work"
    case hitl = "Requests"
    case workflowCenter = "Workflow Center"
    case workflows = "Workflows"

    var id: String { rawValue }

    var isPrimary: Bool { self == .files || self == .tasks || self == .inbox }

    var requiresOrchestratorRefresh: Bool {
        switch self {
        case .inbox, .trust, .triggers, .runs, .dlq, .workflowCenter: true
        case .files, .tasks, .slices, .replay, .hitl, .workflows: false
        }
    }

    var help: String {
        switch self {
        case .files: "Browse and open project files"
        case .tasks: "Follow background tasks and their results"
        case .inbox: "Review workflow notifications and next actions"
        case .slices: "Inspect recorded changes and their context"
        case .trust: "Inspect agent permissions and trust decisions"
        case .triggers: "Inspect workflow triggers and delivery progress"
        case .runs: "Inspect workflow execution history"
        case .replay: "Replay a recorded run to inspect its behavior"
        case .dlq: "Inspect failed work and choose a recovery action"
        case .hitl: "Review pending approvals and handoff requests"
        case .workflowCenter: "Inspect workflow health and recover interrupted work"
        case .workflows: "Review suggested workflows learned from your sessions"
        }
    }

    var iconName: String {
        switch self {
        case .files: return "folder"
        case .tasks: return "checklist"
        case .inbox: return "tray.full"
        case .slices: return "square.stack.3d.up"
        case .trust: return "point.3.connected.trianglepath.dotted"
        case .triggers: return "bolt.horizontal.circle"
        case .runs: return "clock.arrow.circlepath"
        case .replay: return "play.rectangle.on.rectangle"
        case .dlq: return "exclamationmark.triangle"
        case .hitl: return "person.badge.key"
        case .workflowCenter: return "rectangle.stack.badge.play"
        case .workflows: return "checkmark.rectangle.stack"
        }
    }
}

struct ProjectSidebarView: View {
    @ObservedObject var fileSystem: FileSystemModel
    @Binding var selectedFilePath: String?
    @Binding var highlightedDirectoryPath: String?
    @ObservedObject var orchestratorStore: HarnOrchestratorSidebarStore
    @ObservedObject var proposalStore: WorkflowProposalSidebarStore
    @ObservedObject var taskStore: BackgroundTaskStore
    @ObservedObject var crystallizationStore: CrystallizationInboxStore
    @ObservedObject var sliceService: FlowSliceService
    @Binding var selectedTab: ProjectSidebarTab
    @StateObject private var testbenchReplayStore = TestbenchReplayStore()

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()

            switch selectedTab {
            case .files:
                FileTreeView(
                    fileSystem: fileSystem,
                    selectedFilePath: $selectedFilePath,
                    highlightedDirectoryPath: $highlightedDirectoryPath
                )
            case .tasks:
                BackgroundTaskSidebarView(store: taskStore)
            case .inbox:
                HarnSidebarSectionView(store: orchestratorStore, proposalStore: proposalStore, section: .inbox)
            case .slices:
                FlowSliceView(service: sliceService)
            case .trust:
                HarnSidebarSectionView(store: orchestratorStore, proposalStore: proposalStore, section: .trust)
            case .triggers:
                HarnSidebarSectionView(store: orchestratorStore, proposalStore: proposalStore, section: .triggers)
            case .runs:
                HarnSidebarSectionView(store: orchestratorStore, proposalStore: proposalStore, section: .runs)
            case .replay:
                TestbenchReplaySidebarView(store: testbenchReplayStore, fileSystem: fileSystem)
            case .dlq:
                HarnSidebarSectionView(store: orchestratorStore, proposalStore: proposalStore, section: .dlq)
            case .hitl:
                HarnSidebarSectionView(store: orchestratorStore, proposalStore: proposalStore, section: .hitl)
            case .workflowCenter:
                HarnSidebarSectionView(
                    store: orchestratorStore,
                    proposalStore: proposalStore,
                    section: .workflowCenter
                )
            case .workflows:
                CrystallizationInboxSidebarView(store: crystallizationStore)
            }
        }
        .onAppear {
            orchestratorStore.configure(projectRoot: fileSystem.rootPath)
            crystallizationStore.configure(projectRoot: fileSystem.rootPath)
            sliceService.configure(projectRoot: fileSystem.rootPath)
            testbenchReplayStore.configure(projectRoot: fileSystem.rootPath)
            if let rootPath = fileSystem.rootPath {
                proposalStore.bind(projectRoot: rootPath)
            }
        }
        .onChange(of: fileSystem.rootPath) { _, newValue in
            orchestratorStore.configure(projectRoot: newValue)
            crystallizationStore.configure(projectRoot: newValue)
            sliceService.configure(projectRoot: newValue)
            testbenchReplayStore.configure(projectRoot: newValue)
            if let newValue {
                proposalStore.bind(projectRoot: newValue)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openWorkflowNotification)) { _ in
            selectedTab = .inbox
        }
        .task(id: pollKey) {
            guard selectedTab.requiresOrchestratorRefresh,
                  fileSystem.rootPath != nil else { return }
            while !Task.isCancelled {
                await orchestratorStore.refresh()
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    return
                }
            }
        }
    }

    private var pollKey: String {
        "\(selectedTab.rawValue)::\(fileSystem.rootPath ?? "")"
    }

    private enum TabBarDensity {
        case labels, icons
        /// Icons only, with Home in the menu.
        case iconsWithoutHome
        /// The current tab, with everything else in the menu.
        case currentOnly
    }

    /// The most that fits, so a narrow sidebar never clips a tab behind the
    /// divider or slides one under the window's buttons.
    private var tabBar: some View {
        ViewThatFits(in: .horizontal) {
            tabBarRow(.labels)
            tabBarRow(.icons)
            tabBarRow(.iconsWithoutHome)
            tabBarRow(.currentOnly)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workbenchHeader()
    }

    private func openHome() {
        NotificationCenter.default.post(name: .openHomeDashboard, object: nil)
    }

    private func tabBarRow(_ density: TabBarDensity) -> some View {
        let primary = ProjectSidebarTab.allCases.filter(\.isPrimary)
        let shown = density == .currentOnly ? [selectedTab.isPrimary ? selectedTab : .files] : primary
        let showsHome = density == .labels || density == .icons
        return HStack(spacing: 4) {
            if showsHome {
                BurinIconButton(title: "Open Burin Home", systemImage: "house.fill",
                                help: "Open your workbench dashboard", action: openHome)
                    .disabled(fileSystem.rootPath == nil)

                Divider()
                    .frame(height: 18)
            }

            ForEach(shown) { tab in
                tabButton(for: tab, showsLabel: density == .labels)
            }
            Menu {
                if !showsHome {
                    Button(action: openHome) { Label("Open Burin Home", systemImage: "house.fill") }
                    Divider()
                }
                ForEach(ProjectSidebarTab.allCases.filter { !shown.contains($0) }) { tab in
                    Button { selectedTab = tab } label: { Label(tab.rawValue, systemImage: tab.iconName) }
                        .help(tab.help)
                }
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "ellipsis")
                    tabBadge(for: .hitl)
                }
            }
            .menuStyle(.button)
            .buttonStyle(BurinCompactButtonStyle(isSelected: !selectedTab.isPrimary))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Approvals, permissions, workflow history, and recovery tools. Current view: \(selectedTab.rawValue)")
            .accessibilityLabel("More project tools")
            .disabled(fileSystem.rootPath == nil)
        }
        .padding(.horizontal, BurinSpacing.sm)
        .padding(.vertical, BurinSpacing.xs)
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func tabButton(for tab: ProjectSidebarTab, showsLabel: Bool) -> some View {
        Button(action: { selectedTab = tab }, label: {
            HStack(spacing: 5) {
                Image(systemName: tab.iconName)
                if showsLabel {
                    Text(tab.rawValue)
                        .fixedSize(horizontal: true, vertical: false)
                }
                tabBadge(for: tab)
            }
            .foregroundColor(selectedTab == tab ? BurinColors.accent : .primary)
        })
        .buttonStyle(BurinCompactButtonStyle(isSelected: selectedTab == tab))
        .help(tab.help)
        .accessibilityLabel(tab.rawValue)
        .disabled(tab != .files && fileSystem.rootPath == nil)
    }

    @ViewBuilder
    private func tabBadge(for tab: ProjectSidebarTab) -> some View {
        switch tab {
        case .tasks:
            if let badge = tasksBadgeText {
                badgePill(text: badge, tint: tasksBadgeColor)
            }
        case .inbox:
            if !orchestratorStore.workflowNotifications.isEmpty {
                badgePill(
                    text: sidebarBadgeText(orchestratorStore.workflowNotifications.count),
                    tint: workflowInboxBadgeColor
                )
            }
        case .hitl:
            let count = orchestratorStore.hitlRequests.count + orchestratorStore.pendingHandoffCount
            if count > 0 {
                badgePill(
                    text: sidebarBadgeText(count),
                    tint: BurinColors.accent
                )
            }
        case .workflowCenter:
            let count = orchestratorStore.dlqEntries.count
                + orchestratorStore.strandedEnvelopes.count
                + orchestratorStore.hitlRequests.count
                + orchestratorStore.pendingHandoffCount
            if count > 0 {
                badgePill(text: sidebarBadgeText(count), tint: .orange)
            }
        case .slices:
            if !sliceService.pendingProposals.isEmpty {
                badgePill(
                    text: sidebarBadgeText(sliceService.pendingProposals.count),
                    tint: BurinColors.accent
                )
            }
        case .replay:
            if !testbenchReplayStore.tapes.isEmpty {
                badgePill(
                    text: sidebarBadgeText(testbenchReplayStore.tapes.count),
                    tint: BurinColors.accent
                )
            }
        default:
            EmptyView()
        }
    }

    private func badgePill(text: String, tint: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.micro, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(tint)
            .continuousCornerRadius(BurinCornerRadius.md)
    }

    private var tasksBadgeText: String? {
        if taskStore.activeTaskCount > 0 {
            return sidebarBadgeText(taskStore.activeTaskCount)
        }
        if taskStore.terminalFailureCount > 0 {
            return "!"
        }
        return nil
    }

    private var tasksBadgeColor: Color {
        if taskStore.terminalFailureCount > 0 {
            return .red
        }
        return BurinColors.accent
    }

    private var workflowInboxBadgeColor: Color {
        orchestratorStore.workflowNotifications.contains(where: { $0.kind.requiresAttention })
            ? .red
            : BurinColors.accent
    }
}

enum HarnSidebarSection: Equatable {
    case inbox
    case trust
    case triggers
    case runs
    case dlq
    case hitl
    case workflowCenter

    var title: String {
        switch self {
        case .inbox: return String(localized: "Inbox")
        case .trust: return String(localized: "Trust")
        case .triggers: return String(localized: "Triggers")
        case .runs: return String(localized: "Runs")
        case .dlq: return ProjectSidebarTab.dlq.rawValue
        case .hitl: return String(localized: "Requests")
        case .workflowCenter: return String(localized: "Workflow Center")
        }
    }
}

struct HarnSidebarSectionView: View {
    @ObservedObject var store: HarnOrchestratorSidebarStore
    @ObservedObject var proposalStore: WorkflowProposalSidebarStore
    let section: HarnSidebarSection

    init(
        store: HarnOrchestratorSidebarStore,
        proposalStore: WorkflowProposalSidebarStore,
        section: HarnSidebarSection
    ) {
        self.store = store
        self.proposalStore = proposalStore
        self.section = section
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            if section == .hitl {
                hitlInbox
            } else if section == .inbox {
                workflowInbox
            } else if case .unavailable(let message) = store.runtimeState {
                unavailableState(message: message)
            } else {
                statusBanner
                connectorRecoveryDashboard
                if section == .workflowCenter {
                    WorkflowCenterSidebarView(store: store, proposalStore: proposalStore)
                } else if section == .trust {
                    TrustGraphSidebarView(store: store)
                } else if section == .dlq {
                    DlqBrowserView(store: store)
                } else {
                    SidebarListDetail {
                        listColumn
                    } detail: {
                        detailColumn
                    }
                }
            }
        }
    }

    private var hitlInbox: some View {
        Group {
            if store.handoffRequests.isEmpty {
                hitlInboxView(showsEmptyState: true, wrapsListInScroll: true)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: BurinSpacing.lg) {
                        HandoffInboxView(
                            requests: store.handoffRequests,
                            onAction: handleHandoffAction
                        )
                        hitlInboxView(showsEmptyState: false, wrapsListInScroll: false)
                    }
                    .padding(BurinSpacing.md)
                }
            }
        }
    }

    private func hitlInboxView(showsEmptyState: Bool, wrapsListInScroll: Bool) -> HitlInboxView {
        HitlInboxView(
            requests: store.hitlRequests,
            respondingIDs: store.respondingHitlRequestIDs,
            showsEmptyState: showsEmptyState,
            wrapsListInScroll: wrapsListInScroll,
            onSubmit: { request, action in
                Task { await store.submitHitlResponse(request: request, action: action) }
            }
        )
    }

    private func handleHandoffAction(
        request: HandoffRequestSummary,
        kind: PersonaHandoffActionKind,
        note: String?,
        reassignedTarget: String?,
        downstreamReceipt: AgentHandoffReceiptLink?
    ) {
        store.recordHandoffAction(
            request: request,
            kind: kind,
            note: note,
            reassignedTarget: reassignedTarget,
            downstreamReceipt: downstreamReceipt
        )
    }

    private var workflowInbox: some View {
        WorkflowNotificationInboxView(
            notifications: store.workflowNotifications,
            onReplay: { notification in
                Task { await store.replay(notification: notification) }
            },
            onDrop: { notification in
                Task { await store.drop(notification: notification) }
            },
            onDismiss: { notification in
                store.dismissWorkflowNotification(id: notification.id)
            }
        )
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(section.title)
                .font(.burin(BurinFontSize.headline, weight: .semibold))
                .lineLimit(1)
            Spacer()
            if section != .hitl {
                Button(action: { Task { await store.refresh() } }, label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.burin(BurinFontSize.body))
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .disabled(store.isRefreshing)
                .accessibilityLabel("Refresh \(section.title)")
            }
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .borderBottom()
    }

    @ViewBuilder
    private var statusBanner: some View {
        switch store.runtimeState {
        case .starting:
            banner(
                icon: "hourglass",
                tint: .orange,
                message: String(localized: "Starting local orchestrator…"),
                actionTitle: nil,
                action: nil
            )
        case .running(let bind):
            banner(
                icon: "checkmark.circle.fill",
                tint: .green,
                message: String(localized: "Orchestrator running on \(bind)"),
                actionTitle: nil,
                action: nil
            )
        case .notRunning(let bind):
            banner(
                icon: "play.circle.fill",
                tint: .orange,
                message: bind.map { "Orchestrator not running (\($0))." } ?? "Orchestrator not running.",
                actionTitle: "Start orchestrator",
                action: { Task { await store.startOrchestrator() } }
            )
        case .unresolved, .unavailable:
            EmptyView()
        }
    }

    @ViewBuilder
    private var connectorRecoveryDashboard: some View {
        if !store.connectorRecoveryRows.isEmpty || store.connectorRecoveryError != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Connector health")
                        .font(.burin(BurinFontSize.micro, weight: .semibold))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                if let error = store.connectorRecoveryError {
                    Text(error)
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }
                ForEach(store.connectorRecoveryRows) { row in
                    connectorRecoveryRow(row)
                }
            }
            .padding(.horizontal, BurinSpacing.md)
            .padding(.vertical, BurinSpacing.sm)
            .background(BurinColors.surfaceSubtle)
            .borderBottom()
        }
    }

    private func connectorRecoveryRow(_ row: ConnectorRecoveryRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(row.isUsable ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(row.name)
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .lineLimit(1)
            Text(row.statusLabel)
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            Spacer()
            Text(row.actionLabel)
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(row.isUsable ? .secondary : BurinColors.accent)
        }
        .help(row.detail)
    }

    private var listColumn: some View {
        Group {
            switch section {
            case .inbox:
                EmptyView()
            case .trust:
                EmptyView()
            case .triggers:
                if store.triggers.isEmpty {
                    emptyState(
                        title: String(localized: "No triggers"),
                        message: String(localized: "Start the orchestrator or load a workspace with registered manifest triggers.")
                    )
                } else {
                    List(store.triggers, selection: $store.selectedTriggerID) { trigger in
                        TriggerRow(trigger: trigger)
                            .tag(trigger.id)
                            .sidebarRow(isSelected: store.selectedTrigger?.id == trigger.id)
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                }
            case .runs:
                if store.runs.isEmpty {
                    emptyState(
                        title: String(localized: "No runs"),
                        message: String(localized: "Dispatches will appear here after the local orchestrator handles trigger events.")
                    )
                } else {
                    List(store.runs, selection: $store.selectedRunID) { run in
                        RunRow(run: run)
                            .tag(run.id)
                            .sidebarRow(isSelected: store.selectedRun?.id == run.id)
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                }
            case .dlq:
                EmptyView()
            case .workflowCenter:
                EmptyView()
            case .hitl:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        switch section {
        case .inbox:
            placeholder(text: String(localized: "Select a workflow notification"))
        case .trust:
            placeholder(text: String(localized: "Select a trust record"))
        case .triggers:
            if let trigger = store.selectedTrigger {
                TriggerDetail(trigger: trigger)
            } else {
                placeholder(text: String(localized: "Select a trigger"))
            }
        case .runs:
            if let run = store.selectedRun {
                ProjectSidebarRunDetailView(
                    run: run,
                    store: store,
                    onReplay: { Task { await store.replay(run: run) } }
                )
            } else {
                placeholder(text: String(localized: "Select a run"))
            }
        case .dlq:
            EmptyView()
        case .workflowCenter:
            EmptyView()
        case .hitl:
            EmptyView()
        }
    }

    private func banner(
        icon: String,
        tint: Color,
        message: String,
        actionTitle: String?,
        action: (() -> Void)?
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(tint)
            Text(message)
                .font(.burin(BurinFontSize.body))
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.burinPrimary)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .background(BurinColors.surfaceSubtle)
        .borderBottom()
    }

    private func emptyState(title: String, message: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 26))
                .foregroundColor(.secondary)
            Text(title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            Text(message)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func placeholder(text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.secondary)
            Spacer()
        }
    }

    private func unavailableState(message: String) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundColor(.orange)
            Text("Unavailable")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            Text(message)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Button("Refresh") {
                Task { await store.refresh() }
            }
            .buttonStyle(.burinPrimary)
            .controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TriggerRow: View {
    let trigger: HarnTriggerSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(trigger.id)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(trigger.id)
                Spacer()
                Text(trigger.provider)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }
            Text("\(trigger.kind), last fired \(trigger.lastReceivedText)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            Text("recv \(trigger.received), ok \(trigger.dispatched), dlq \(trigger.dlq)")
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch trigger.state {
        case "active": return .green
        case "draining": return .orange
        case "terminated": return .red
        default: return .gray
        }
    }
}

private struct RunRow: View {
    let run: HarnDispatchRun

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(run.triggerId)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(run.triggerId)
                Spacer()
                Text(run.status)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .fixedSize()
                    .foregroundColor(run.status == "failed" ? .red : .green)
            }
            Text(run.eventId)
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(run.timestampText)
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct TriggerDetail: View {
    let trigger: HarnTriggerSummary

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                projectSidebarTitleBlock(title: trigger.id, subtitle: "\(trigger.provider), \(trigger.kind)")

                projectSidebarMetricBlock(label: "State", value: trigger.state)
                projectSidebarMetricBlock(label: "Handler", value: trigger.handlerKind)
                projectSidebarMetricBlock(label: "Version", value: "\(trigger.version)")
                projectSidebarMetricBlock(label: "Last fired", value: trigger.lastReceivedText)
                projectSidebarMetricBlock(label: "Received", value: "\(trigger.received)")
                projectSidebarMetricBlock(label: "Dispatched", value: "\(trigger.dispatched)")
                projectSidebarMetricBlock(label: "Failed", value: "\(trigger.failed)")
                projectSidebarMetricBlock(label: "DLQ", value: "\(trigger.dlq)")
                projectSidebarMetricBlock(label: "In flight", value: "\(trigger.inFlight)")
                TriggerFlowControlCard(trigger: trigger)

                Text("Snapshot")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                projectSidebarJSONBlock(trigger.rawJSON)
            }
            .padding()
        }
    }
}
