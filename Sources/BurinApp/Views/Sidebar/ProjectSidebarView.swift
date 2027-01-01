//
//  ProjectSidebarView.swift
//  burin
//
//  Tabbed project sidebar host for files + local Harn orchestrator views.
//

import SwiftUI
import BurinCore

/// What the sidebar shows: one of its tabs, or a page opened from the Workflows tab.
enum ProjectSidebarTab: String, CaseIterable, Identifiable {
    case files = "Files"
    case tasks = "Tasks"
    case inbox = "Inbox"
    case workflows = "Workflows"
    case slices = "Recorded changes"
    case triggers = "Triggers"
    case runs = "Runs"
    case dlq = "Failed work"
    case suggestions = "Learned from your sessions"
    case replay = "Replay"
    case trust = "Trust"

    static let tabs: [Self] = [.files, .tasks, .inbox, .workflows, .slices]
    static let workflowPages: [Self] = [.triggers, .runs, .dlq, .suggestions, .replay, .trust]

    /// Finds a tab by name. Names of tabs that were merged lead to the tab that
    /// took them over, and an unknown name leads to the files.
    init(savedName: String) {
        switch savedName {
        case "Requests": self = .inbox
        case "Slices": self = .slices
        case "Workflow Center": self = .workflows
        default: self = Self(rawValue: savedName) ?? .files
        }
    }

    var id: String { rawValue }

    var isWorkflowPage: Bool { Self.workflowPages.contains(self) }

    /// The tab to highlight while this is showing.
    var tab: Self { isWorkflowPage ? .workflows : self }

    var title: String {
        switch self {
        case .files: String(localized: "Files")
        case .tasks: String(localized: "Tasks")
        case .inbox: String(localized: "Inbox")
        case .workflows: String(localized: "Workflows")
        case .slices: String(localized: "Recorded changes")
        case .triggers: String(localized: "Triggers")
        case .runs: String(localized: "Runs")
        case .dlq: String(localized: "Failed work")
        case .suggestions: String(localized: "Learned from your sessions")
        case .replay: String(localized: "Replay")
        case .trust: String(localized: "Trust")
        }
    }

    var requiresOrchestratorRefresh: Bool {
        switch self {
        case .inbox, .trust, .triggers, .runs, .dlq, .workflows: true
        case .files, .tasks, .slices, .replay, .suggestions: false
        }
    }

    var help: String {
        switch self {
        case .files: "Browse and open project files"
        case .tasks: "Follow background tasks and their results"
        case .inbox: "Answer requests and review workflow notifications"
        case .workflows: "Inspect workflow health and recover interrupted work"
        case .slices: "Inspect recorded changes and their context"
        case .triggers: "Inspect workflow triggers and delivery progress"
        case .runs: "Inspect workflow execution history"
        case .dlq: "Inspect failed work and choose a recovery action"
        case .suggestions: "Review suggested workflows learned from your sessions"
        case .replay: "Replay a recorded run to inspect its behavior"
        case .trust: "Inspect agent permissions and trust decisions"
        }
    }

    var iconName: String {
        switch self {
        case .files: "folder"
        case .tasks: "checklist"
        case .inbox: "tray.full"
        case .workflows: "rectangle.stack.badge.play"
        case .slices: "square.stack.3d.up"
        case .triggers: "bolt.horizontal.circle"
        case .runs: "clock.arrow.circlepath"
        case .dlq: "exclamationmark.triangle"
        case .suggestions: "checkmark.rectangle.stack"
        case .replay: "play.rectangle.on.rectangle"
        case .trust: "point.3.connected.trianglepath.dotted"
        }
    }
}

extension Notification.Name {
    /// Opens the record of what agents were allowed to do.
    static let openTrustRecords = Notification.Name("burin.openTrustRecords")
}

struct ProjectSidebarView: View {
    @ObservedObject var fileSystem: FileSystemModel
    let selection: SelectedFile
    @Binding var highlightedDirectoryPath: String?
    @ObservedObject var orchestratorStore: HarnOrchestratorSidebarStore
    @ObservedObject var proposalStore: WorkflowProposalSidebarStore
    @ObservedObject var taskStore: BackgroundTaskStore
    @ObservedObject var crystallizationStore: CrystallizationInboxStore
    @ObservedObject var sliceService: FlowSliceService
    @Binding var selectedTab: ProjectSidebarTab
    @StateObject private var testbenchReplayStore = TestbenchReplayStore()

    var body: some View {
        let _: Void = BodyCounts.note(Self.self)
        VStack(spacing: 0) {
            tabBar
            Divider()
            if selectedTab.isWorkflowPage { backToWorkflows }

            switch selectedTab {
            case .files:
                FileTreeView(
                    fileSystem: fileSystem,
                    selection: selection,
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
            case .workflows:
                HarnSidebarSectionView(
                    store: orchestratorStore,
                    proposalStore: proposalStore,
                    section: .workflowCenter,
                    openPage: { selectedTab = $0 }
                )
            case .suggestions:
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

    private var backToWorkflows: some View {
        Button { selectedTab = .workflows } label: {
            Label(ProjectSidebarTab.workflows.title, systemImage: "chevron.left")
        }
        .buttonStyle(BurinCompactButtonStyle())
        .accessibilityLabel("Back to Workflows")
        .accessibilityIdentifier("sidebar.backToWorkflows")
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, BurinSpacing.sm)
        .padding(.top, BurinSpacing.xs)
    }

    private enum TabBarDensity {
        case labels, icons
        /// Icons only, with Home in the menu.
        case iconsWithoutHome
        /// As above, with Tasks or Workflows in the menu too, whichever is not showing.
        case threeIcons
        /// The current tab, with everything else in the menu.
        case currentOnly

        func tabs(showing current: ProjectSidebarTab) -> [ProjectSidebarTab] {
            switch self {
            case .labels, .icons, .iconsWithoutHome: [.files, .tasks, .inbox, .workflows]
            case .threeIcons: current == .workflows ? [.files, .inbox, .workflows] : [.files, .tasks, .inbox]
            case .currentOnly: [current == .slices ? .files : current]
            }
        }
    }

    /// The most that fits, so a narrow sidebar never clips a tab behind the
    /// divider or slides one under the window's buttons.
    private var tabBar: some View {
        ViewThatFits(in: .horizontal) {
            tabBarRow(.labels)
            tabBarRow(.icons)
            tabBarRow(.iconsWithoutHome)
            tabBarRow(.threeIcons)
            tabBarRow(.currentOnly)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workbenchHeader()
    }

    private func openHome() {
        NotificationCenter.default.post(name: .openHomeDashboard, object: nil)
    }

    private func tabBarRow(_ density: TabBarDensity) -> some View {
        let shown = density.tabs(showing: selectedTab.tab)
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
                ForEach(ProjectSidebarTab.tabs.filter { !shown.contains($0) }) { tab in
                    Button { selectedTab = tab } label: { Label(menuTitle(for: tab), systemImage: tab.iconName) }
                        .help(tab.help)
                        .accessibilityLabel(accessibilityLabel(for: tab))
                }
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "ellipsis")
                    let waiting = waitingCount(for: .slices) + (shown.contains(.inbox) ? 0 : waitingCount(for: .inbox))
                    if waiting > 0 {
                        badgePill(text: sidebarBadgeText(waiting), tint: BurinColors.accent)
                    }
                }
            }
            .menuStyle(.button)
            .buttonStyle(BurinCompactButtonStyle(isSelected: !shown.contains(selectedTab.tab)))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More tabs. Current view: \(selectedTab.title)")
            .accessibilityLabel("More project tools")
            .accessibilityValue(
                ProjectSidebarTab.tabs.filter { !shown.contains($0) && waitingCount(for: $0) > 0 }
                    .map(menuTitle).joined(separator: ", "))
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
                    Text(tab.title)
                        .fixedSize(horizontal: true, vertical: false)
                }
                tabBadge(for: tab)
            }
            .foregroundColor(selectedTab.tab == tab ? BurinColors.accent : .primary)
        })
        .buttonStyle(BurinCompactButtonStyle(isSelected: selectedTab.tab == tab))
        .help(tab.help)
        .accessibilityLabel(accessibilityLabel(for: tab))
        .disabled(tab != .files && fileSystem.rootPath == nil)
    }

    private func accessibilityLabel(for tab: ProjectSidebarTab) -> String {
        guard tab == .inbox else { return menuTitle(for: tab) }
        return orchestratorStore.inboxAccessibilityLabel
    }

    /// Menu items cannot draw a badge, so the count goes in the title.
    private func menuTitle(for tab: ProjectSidebarTab) -> String {
        let count = waitingCount(for: tab)
        return count > 0 ? "\(tab.title) (\(count))" : tab.title
    }

    /// What the "..." button must not hide when the tab itself is not in the row.
    private func waitingCount(for tab: ProjectSidebarTab) -> Int {
        switch tab {
        case .inbox: orchestratorStore.inboxCount
        case .slices: sliceService.pendingProposals.count
        default: 0
        }
    }

    @ViewBuilder
    private func tabBadge(for tab: ProjectSidebarTab) -> some View {
        switch tab {
        case .tasks:
            if let badge = tasksBadgeText {
                badgePill(text: badge, tint: tasksBadgeColor)
            }
        case .inbox:
            if orchestratorStore.inboxCount > 0 {
                badgePill(text: sidebarBadgeText(orchestratorStore.inboxCount), tint: inboxBadgeColor)
            }
        case .workflows:
            let count = orchestratorStore.dlqEntries.count + orchestratorStore.strandedEnvelopes.count
            if count > 0 {
                badgePill(text: sidebarBadgeText(count), tint: .orange)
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

    private var inboxBadgeColor: Color {
        orchestratorStore.waitingRequestCount > 0
            || orchestratorStore.workflowNotifications.contains(where: { $0.kind.requiresAttention })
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
    case workflowCenter

    var title: String {
        switch self {
        case .inbox: return String(localized: "Inbox")
        case .trust: return String(localized: "Trust")
        case .triggers: return String(localized: "Triggers")
        case .runs: return String(localized: "Runs")
        case .dlq: return ProjectSidebarTab.dlq.title
        case .workflowCenter: return ProjectSidebarTab.workflows.title
        }
    }
}

struct HarnSidebarSectionView: View {
    @ObservedObject var store: HarnOrchestratorSidebarStore
    @ObservedObject var proposalStore: WorkflowProposalSidebarStore
    let section: HarnSidebarSection
    let openPage: (ProjectSidebarTab) -> Void
    /// Starts at the most it can be, so the first frame never cuts a request off.
    @State private var requestsHeight = CGFloat.infinity

    init(
        store: HarnOrchestratorSidebarStore,
        proposalStore: WorkflowProposalSidebarStore,
        section: HarnSidebarSection,
        openPage: @escaping (ProjectSidebarTab) -> Void = { _ in }
    ) {
        self.store = store
        self.proposalStore = proposalStore
        self.section = section
        self.openPage = openPage
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            if section == .inbox {
                inbox
            } else if section == .workflowCenter {
                workflowOverview
            } else if case .unavailable(let message) = store.runtimeState {
                unavailableState(message: message)
            } else {
                statusBanner
                connectorRecoveryDashboard
                if section == .trust {
                    TrustGraphSidebarView(store: store)
                } else if section == .dlq {
                    DlqBrowserView(store: store)
                } else {
                    SidebarListDetail(page: section == .runs ? "runs" : "triggers") {
                        listColumn
                    } detail: {
                        detailColumn
                    }
                }
            }
        }
    }

    /// Requests keep their own space above the notifications, so nothing that
    /// arrives or gets scrolled can move them out of sight. The space fits them,
    /// up to half of the page.
    @ViewBuilder
    private var inbox: some View {
        if store.hitlRequests.isEmpty && store.handoffRequests.isEmpty {
            workflowInbox
        } else {
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    requestList
                        .frame(height: min(requestsHeight, geometry.size.height / 2))
                    Divider()
                    workflowInbox
                        .frame(maxHeight: .infinity)
                }
            }
        }
    }

    private var requestList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BurinSpacing.lg) {
                if !store.handoffRequests.isEmpty {
                    HandoffInboxView(requests: store.handoffRequests, onAction: handleHandoffAction)
                }
                HitlInboxView(
                    requests: store.hitlRequests,
                    respondingIDs: store.respondingHitlRequestIDs,
                    onSubmit: { request, action in
                        Task { await store.submitHitlResponse(request: request, action: action) }
                    }
                )
            }
            .padding(BurinSpacing.md)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { requestsHeight = $0 }
        }
    }

    /// The links stay available when the local orchestrator is not, since some
    /// of the pages do not need it.
    private var workflowOverview: some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    ForEach(ProjectSidebarTab.workflowPages) { page in
                        pageLink(page)
                    }
                }
                .padding(BurinSpacing.sm)
                .borderBottom()

                if case .unavailable(let message) = store.runtimeState {
                    unavailableState(message: message)
                } else {
                    statusBanner
                    connectorRecoveryDashboard
                    WorkflowCenterSidebarView(store: store, proposalStore: proposalStore)
                }
            }
        }
    }

    private func pageLink(_ page: ProjectSidebarTab) -> some View {
        Button { openPage(page) } label: {
            HStack(spacing: BurinSpacing.sm) {
                Image(systemName: page.iconName)
                    .frame(width: 18)
                    .foregroundColor(.secondary)
                Text(page.title)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if page == .dlq, !store.dlqEntries.isEmpty {
                    Text(sidebarBadgeText(store.dlqEntries.count))
                        .foregroundColor(.secondary)
                }
                Image(systemName: "chevron.right")
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
            }
            .font(.burin(BurinFontSize.body))
            .padding(.horizontal, BurinSpacing.sm)
            .padding(.vertical, BurinSpacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(page.help)
        .accessibilityIdentifier("sidebar.workflows.\(page.rawValue)")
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
            notifications: store.inboxNotifications,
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
            Button(action: refresh, label: {
                Image(systemName: "arrow.clockwise")
                    .font(.burin(BurinFontSize.body))
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(store.isRefreshing)
            .accessibilityLabel("Refresh \(section.title)")
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
        .borderBottom()
    }

    private func refresh() {
        if section == .workflowCenter { proposalStore.refresh() }
        Task { await store.refresh() }
    }

    /// Speaks up only when the local server needs attention.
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
        case .notRunning(let bind):
            banner(
                icon: "play.circle.fill",
                tint: .orange,
                message: bind.map { "Orchestrator not running (\($0))." } ?? "Orchestrator not running.",
                actionTitle: "Start orchestrator",
                action: { Task { await store.startOrchestrator() } }
            )
        case .running, .unresolved, .unavailable:
            EmptyView()
        }
    }

    @ViewBuilder
    private var connectorRecoveryDashboard: some View {
        let rows = store.connectorRecoveryRows.filter { section != .workflowCenter || !$0.isUsable }
        if !rows.isEmpty || store.connectorRecoveryError != nil {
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
                ForEach(rows) { row in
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
