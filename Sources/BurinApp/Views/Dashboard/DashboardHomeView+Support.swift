//
//  DashboardHomeView+Support.swift
//  burin
//

import SwiftUI
import BurinCore

extension DashboardPriority {
    static let dashboardCases: [DashboardPriority] = [.low, .normal, .high, .urgent]

    var dashboardLabel: String {
        switch self {
        case .low: return "Low"
        case .normal: return "Normal"
        case .high: return "High"
        case .urgent: return "Urgent"
        }
    }

    var dashboardTint: Color {
        switch self {
        case .low: return .secondary
        case .normal: return BurinColors.info
        case .high: return .orange
        case .urgent: return .red
        }
    }
}

extension DashboardTaskStatus {
    static let dashboardCases: [DashboardTaskStatus] = [.todo, .inProgress, .blocked, .done, .canceled]

    var dashboardLabel: String {
        switch self {
        case .todo: return "Todo"
        case .inProgress: return "In Progress"
        case .blocked: return "Blocked"
        case .done: return "Done"
        case .canceled: return "Canceled"
        }
    }
}

extension DashboardJobStatus {
    static let dashboardCases: [DashboardJobStatus] = [
        .queued, .running, .blocked, .succeeded, .failed, .canceled, .unknown
    ]

    var dashboardLabel: String {
        switch self {
        case .queued: return "Queued"
        case .running: return "Running"
        case .blocked: return "Blocked"
        case .succeeded: return "Succeeded"
        case .failed: return "Failed"
        case .canceled: return "Canceled"
        case .unknown: return "Unknown"
        }
    }
}

extension DashboardInboxState {
    static let dashboardCases: [DashboardInboxState] = [.new, .snoozed, .dismissed, .convertedToTask]

    var dashboardLabel: String {
        switch self {
        case .new: return "New"
        case .snoozed: return "Snoozed"
        case .dismissed: return "Dismissed"
        case .convertedToTask: return "Task"
        }
    }
}

extension DashboardInboxSource {
    static let dashboardCases: [DashboardInboxSource] = [
        .local, .system, .github, .linear, .slack, .harn
    ]

    var dashboardLabel: String {
        switch self {
        case .github: return "GitHub"
        case .linear: return "Linear"
        case .slack: return "Slack"
        case .harn: return "Harn"
        case .local: return "Local"
        case .system: return "System"
        }
    }
}

extension DashboardInboxFeedOrigin {
    static let dashboardCases: [DashboardInboxFeedOrigin] = [.localFixture, .localHarn]

    var dashboardLabel: String {
        switch self {
        case .localFixture: return "Local Fixture"
        case .localHarn: return "Local Harn"
        }
    }
}

extension DashboardBulletinState {
    var dashboardLabel: String {
        switch self {
        case .pendingReview: return "Review"
        case .accepted: return "Accepted"
        case .rejected: return "Rejected"
        }
    }
}

extension DashboardTriageItemKind {
    var dashboardLabel: String {
        switch self {
        case .generic: return "Triage"
        case .pullRequest: return "PR triage"
        case .issue: return "Issue triage"
        }
    }
}

extension Double {
    var dashboardPercent: String {
        "\(Int((self * 100).rounded()))%"
    }

    var dashboardUSD: String {
        if self < 0.01 {
            return String(format: "$%.4f", self)
        }
        return String(format: "$%.2f", self)
    }
}

extension DashboardExternalRefKind {
    var dashboardLabel: String {
        switch self {
        case .github: return "GitHub"
        case .linear: return "Linear"
        case .slack: return "Slack"
        case .harn: return "Harn"
        case .url: return "URL"
        case .file: return "File"
        }
    }

    var dashboardTint: Color {
        switch self {
        case .github: return ConnectorBrandColors.github
        case .linear: return ConnectorBrandColors.linear
        case .slack: return ConnectorBrandColors.slack
        case .harn: return BurinColors.accent
        case .url, .file: return .secondary
        }
    }
}

extension DashboardExternalRef {
    var openURL: URL? {
        if kind == .file, let path = url ?? externalID {
            return URL(fileURLWithPath: path)
        }
        guard let url else { return nil }
        return URL(string: url)
    }
}

extension DashboardRelatedRefKind {
    var dashboardLabel: String {
        switch self {
        case .source: return "Source"
        case .repository: return "Repository"
        case .task: return "Task"
        case .job: return "Job"
        case .person: return "Person"
        case .profile: return "Profile"
        case .workflow: return "Workflow"
        case .run: return "Run"
        case .issue: return "Issue"
        case .pullRequest: return "Pull Request"
        case .commit: return "Commit"
        case .receipt: return "Receipt"
        }
    }
}

extension DashboardRelatedRef {
    var openURL: URL? {
        guard let url else { return nil }
        return URL(string: url)
    }
}

struct DashboardWidgetPreview: Identifiable {
    var id: String { manifest.widgetID + "@" + manifest.contentHash }
    let manifest: DashboardWidgetManifest
}

@MainActor
private final class DashboardWidgetSheetState: ObservableObject {
    @Published var notifications: [String] = []
    private(set) lazy var controller: DashboardWidgetController = {
        DashboardWidgetController(
            manifest: manifest,
            bundleRoot: nil,
            bridge: EchoDashboardWidgetHostBridge { [weak self] text, _ in
                Task { @MainActor in
                    self?.notifications.append(text)
                }
            }
        )
    }()

    let manifest: DashboardWidgetManifest

    init(manifest: DashboardWidgetManifest) {
        self.manifest = manifest
    }
}

struct DashboardWidgetSheet: View {
    let manifest: DashboardWidgetManifest
    let onClose: () -> Void

    @StateObject private var state: DashboardWidgetSheetState

    init(manifest: DashboardWidgetManifest, onClose: @escaping () -> Void) {
        self.manifest = manifest
        self.onClose = onClose
        _state = StateObject(wrappedValue: DashboardWidgetSheetState(manifest: manifest))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(manifest.title)
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                Spacer()
                Button("Close", action: onClose)
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(BurinSpacing.lg)
            Divider()
            ScrollView {
                DashboardWidgetCardView(controller: state.controller)
                    .padding(BurinSpacing.lg)
                if !state.notifications.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Notifications")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                        ForEach(state.notifications.indices, id: \.self) { index in
                            Text(state.notifications[index])
                                .font(.burin(BurinFontSize.body))
                        }
                    }
                    .padding(.horizontal, BurinSpacing.lg)
                    .padding(.bottom, BurinSpacing.lg)
                }
            }
        }
        .frame(width: 720, height: 600)
        .onAppear {
            DashboardWidgetRuntime.shared.setWidgetPanelVisible(true)
        }
        .onDisappear {
            state.controller.snapshotForBackground()
            DashboardWidgetRuntime.shared.setWidgetPanelVisible(false)
        }
    }
}
