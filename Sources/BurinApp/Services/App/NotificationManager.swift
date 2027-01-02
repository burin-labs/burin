//
//  NotificationManager.swift
//  burin
//
//  Manages app-level notifications (startup errors, LSP failures, plugin issues, etc.)
//  with a collapsible notification center UI.
//

import Foundation
import BurinCore
import AppKit
import Combine
import SwiftUI
import UserNotifications

// MARK: - App Notification

struct AppNotification: Identifiable {
    let id = UUID()
    let kind: Kind
    let message: String
    let detail: String?
    let workflowPayload: WorkflowNotificationPayload?
    let timestamp: Date
    var isRead: Bool = false

    enum Kind {
        case error
        case warning
        case info
        case success

        var icon: String {
            switch self {
            case .error: return "xmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .info: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            }
        }

        var color: Color {
            switch self {
            case .error: return .red
            case .warning: return .orange
            case .info: return BurinColors.info
            case .success: return .green
            }
        }

        var label: String {
            switch self {
            case .error: return String(localized: "Error")
            case .warning: return String(localized: "Warning")
            case .info: return String(localized: "Info")
            case .success: return String(localized: "Success")
            }
        }
    }

    static func error(
        _ message: String,
        detail: String? = nil,
        workflowPayload: WorkflowNotificationPayload? = nil
    ) -> AppNotification {
        AppNotification(
            kind: .error,
            message: message,
            detail: detail,
            workflowPayload: workflowPayload,
            timestamp: Date()
        )
    }

    static func warning(
        _ message: String,
        detail: String? = nil,
        workflowPayload: WorkflowNotificationPayload? = nil
    ) -> AppNotification {
        AppNotification(
            kind: .warning,
            message: message,
            detail: detail,
            workflowPayload: workflowPayload,
            timestamp: Date()
        )
    }

    static func info(
        _ message: String,
        detail: String? = nil,
        workflowPayload: WorkflowNotificationPayload? = nil
    ) -> AppNotification {
        AppNotification(
            kind: .info,
            message: message,
            detail: detail,
            workflowPayload: workflowPayload,
            timestamp: Date()
        )
    }

    static func success(
        _ message: String,
        detail: String? = nil,
        workflowPayload: WorkflowNotificationPayload? = nil
    ) -> AppNotification {
        AppNotification(
            kind: .success,
            message: message,
            detail: detail,
            workflowPayload: workflowPayload,
            timestamp: Date()
        )
    }
}

/// How prominent a delivered notification should be. `attention` maps onto a
/// more salient sound + interruption level; `normal` is the default toast.
/// Sourced from the summary pipeline's `urgency` field, with needs-input pinned
/// to `attention` regardless (the user must act).
enum NotificationUrgency: Sendable, Equatable {
    case normal
    case attention

    /// Decode the pipeline's coarse urgency string, defaulting to `normal`.
    static func from(_ raw: String?) -> NotificationUrgency {
        raw == "attention" ? .attention : .normal
    }

    /// The more prominent of two urgencies (`attention` wins), so a baseline
    /// (e.g. needs-input) is never quieted by a `normal` summary result.
    func escalated(by other: NotificationUrgency) -> NotificationUrgency {
        (self == .attention || other == .attention) ? .attention : .normal
    }
}

/// One desktop toast. `playsSound` carries the user's `channels.sound`
/// preference, which is independent of whether the toast itself is shown — a
/// silent banner is a supported combination. `categoryIdentifier` names a
/// category registered at launch, which supplies the toast's action buttons.
struct LocalNotification: Equatable {
    var title: String
    var subtitle: String?
    var body: String
    var urgency: NotificationUrgency
    var playsSound: Bool
    var categoryIdentifier: String?
    var userInfo: [String: String]
}

protocol LocalNotificationDelivering {
    func deliver(_ notification: LocalNotification)
    func deliver(_ notification: LocalNotification, completion: @escaping @Sendable (LocalNotificationReceipt) -> Void)
}

enum LocalNotificationReceipt: Sendable, Equatable {
    case delivered, suppressed, unavailable, failed
    case permissionDenied
    case authorizationFailed(domain: String, code: Int)
    case journalReadFailed(domain: String, code: Int)
    case settingsUnavailable(NotificationSettings.Reading)
    case settingsSuppressed(NotificationSettings.Eligibility)
    case desktopDisabled

    var reason: String {
        switch self {
        case .delivered: "delivered"
        case .suppressed: "suppressed"
        case .unavailable: "unavailable"
        case .failed: "failed"
        case .permissionDenied: "permission_denied"
        case .authorizationFailed: "authorization_failed"
        case .journalReadFailed: "journal_read_failed"
        case .settingsUnavailable: "settings_unavailable"
        case .settingsSuppressed(let eligibility): "settings_\(eligibility.rawValue)"
        case .desktopDisabled: "desktop_disabled"
        }
    }

    var status: String {
        switch self {
        case .permissionDenied: "suppressed"
        case .authorizationFailed, .journalReadFailed: "failed"
        case .settingsUnavailable: "unavailable"
        case .settingsSuppressed, .desktopDisabled: "suppressed"
        default: reason
        }
    }

    var message: String? {
        switch self {
        case .permissionDenied: SettingsL10n.Notifications.permissionDenied
        case .authorizationFailed: SettingsL10n.Notifications.authorizationFailed
        default: nil
        }
    }
}

extension LocalNotificationDelivering {
    func deliver(_ notification: LocalNotification, completion: @escaping @Sendable (LocalNotificationReceipt) -> Void) {
        completion(.unavailable)
    }

    func deliver(
        title: String,
        body: String,
        urgency: NotificationUrgency,
        playsSound: Bool,
        userInfo: [String: String]
    ) {
        deliver(LocalNotification(
            title: title,
            body: body,
            urgency: urgency,
            playsSound: playsSound,
            userInfo: userInfo
        ))
    }
}

struct UserNotificationDeliverer: LocalNotificationDelivering {
    func deliver(_ notification: LocalNotification) {
        deliver(notification, completion: { _ in })
    }

    func deliver(_ notification: LocalNotification, completion: @escaping @Sendable (LocalNotificationReceipt) -> Void) {
        guard SystemNotificationSupport.canUseUserNotifications() else {
            completion(.unavailable)
            return
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus != .denied else {
                completion(.permissionDenied)
                return
            }
            Self.authorizeAndSubmit(notification, completion: completion)
        }
    }

    private static func authorizeAndSubmit(
        _ notification: LocalNotification,
        completion: @escaping @Sendable (LocalNotificationReceipt) -> Void
    ) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error = error as NSError? {
                completion(.authorizationFailed(domain: error.domain, code: error.code))
                return
            }
            guard granted else { completion(.permissionDenied); return }
            let content = UNMutableNotificationContent()
            content.title = notification.title
            if let subtitle = notification.subtitle {
                content.subtitle = subtitle
            }
            content.body = notification.body
            // `attention` gets a more insistent sound and a time-sensitive
            // interruption level so a needs-input / flagged turn cuts through;
            // `normal` keeps the default toast. `.timeSensitive` degrades to
            // `.active` without the entitlement, so this is always safe. A
            // `channels.sound` opt-out leaves `content.sound` nil — the toast
            // still shows and still escalates, it just arrives silently.
            switch notification.urgency {
            case .attention:
                content.sound = notification.playsSound ? .defaultCritical : nil
                content.interruptionLevel = .timeSensitive
            case .normal:
                content.sound = notification.playsSound ? .default : nil
                content.interruptionLevel = .active
            }
            content.userInfo = notification.userInfo
            if let categoryIdentifier = notification.categoryIdentifier {
                content.categoryIdentifier = categoryIdentifier
            }
            let request = UNNotificationRequest(
                identifier: notification.userInfo["workflow_notification_id"] ?? UUID().uuidString,
                content: content,
                trigger: nil
            )
            // Re-fetch the shared center inside the @Sendable completion
            // instead of capturing the non-Sendable outer `center`.
            UNUserNotificationCenter.current().add(request) { error in
                completion(error == nil ? .delivered : .failed)
            }
        }
    }
}

// MARK: - Notification Manager

/// Resolves the optional one-line summary for a turn-lifecycle notification.
/// Injected so tests can assert the enriched context (`detail`) actually
/// reaches the summarizer; the default calls the shared Harn-backed service.
typealias NotificationSummarizing = @MainActor (
    _ event: NotificationEvent,
    _ projectRoot: String,
    _ sessionTitle: String,
    _ detail: String,
    _ model: String,
    _ sessionRoute: SessionTitleService.SessionRoute?
) async -> NotificationSummaryOutcome?

@MainActor
class NotificationManager: ObservableObject {
    static let shared = NotificationManager()

    /// The UserDefaults instance used for persistence. Tests inject an
    /// isolated suite so parallel runs don't stomp on each other.
    private let userDefaults: UserDefaults
    private let localNotificationDeliverer: LocalNotificationDelivering
    private let summarize: NotificationSummarizing

    /// Path to the shared machine-global config file. Injected in tests so a
    /// temp document can drive gating without touching `~/.burin/config.json`.
    private let settingsPath: String

    @Published var notifications: [AppNotification] = []

    private var linkedFolders: AnyCancellable?

    /// Max notifications to keep
    private let maxNotifications = 100

    enum AgentRunOutcome {
        case completed
        case failed
        case cancelled

        /// The turn-lifecycle event this outcome maps onto, or `nil` when the
        /// outcome should never raise a notification (cancel — the user is
        /// present, having just pressed stop).
        var notificationEvent: NotificationEvent? {
            switch self {
            case .completed: return .turnComplete
            case .failed: return .failed
            case .cancelled: return nil
            }
        }
    }

    init(
        defaults: UserDefaults = .standard,
        localNotificationDeliverer: LocalNotificationDelivering = UserNotificationDeliverer(),
        settingsPath: String = NotificationSettings.configPath(),
        summarize: @escaping NotificationSummarizing = { event, projectRoot, sessionTitle, detail, model, sessionRoute in
            await NotificationSummaryService.summarize(
                event: event,
                projectRoot: projectRoot,
                sessionTitle: sessionTitle,
                detail: detail,
                model: model,
                sessionRoute: sessionRoute
            )
        }
    ) {
        self.userDefaults = defaults
        self.localNotificationDeliverer = localNotificationDeliverer
        self.settingsPath = settingsPath
        self.summarize = summarize
    }

    /// The current shared notification preferences. Loaded fresh on every read
    /// so a toggle flipped in Settings (or by the TUI) takes effect without a
    /// restart.
    var notificationSettings: NotificationSettings {
        NotificationSettings.load(path: settingsPath)
    }

    var shouldPlayAgentFinishSound: Bool {
        let settings = notificationSettings
        return settings.enabled && settings.channels.sound
    }

    var unreadCount: Int {
        notifications.filter { !$0.isRead }.count
    }

    var hasErrors: Bool {
        notifications.contains { $0.kind == .error && !$0.isRead }
    }

    func addNotification(_ notification: AppNotification) {
        notifications.insert(notification, at: 0)
        if notifications.count > maxNotifications {
            notifications = Array(notifications.prefix(maxNotifications))
        }
    }

    /// Says so when a link keeps Burin from its folder in a project.
    func reportLinkedFolders() {
        linkedFolders = NotificationCenter.default.publisher(for: ProjectHousekeeping.isRefused)
            .compactMap { ($0.object as? ProjectHousekeeping.LinkedFolder)?.path }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] path in
                self?.addNotification(.warning(
                    String(localized: "Burin can't save its data for this project"),
                    detail: String(localized: "\(path) is a link. Replace it with a real folder.")
                ))
            }
    }

    /// Record a workflow event and, when the user's settings allow it, raise the
    /// matching desktop toast.
    ///
    /// The in-app notification-center row is added unconditionally: it is the
    /// IDE's own history surface, not a system notification, and turning
    /// desktop toasts off must not erase the record of what happened. Only the
    /// OS toast is gated, through the same owner `notifyAgentOutcome` uses —
    /// the master switch, `channels.desktop`, and `shouldNotify` for the event
    /// this workflow kind maps onto (see
    /// `WorkflowNotificationKind.notificationEvent`).
    func addWorkflowNotification(
        _ payload: WorkflowNotificationPayload,
        isActive: Bool,
        deliverLocally: Bool = true
    ) {
        let notification = AppNotification(
            kind: payload.appNotificationKind,
            message: payload.title,
            detail: payload.appDetail,
            workflowPayload: payload,
            timestamp: payload.occurredAt ?? Date()
        )
        addNotification(notification)

        guard deliverLocally else { return }
        let event = payload.kind.notificationEvent
        let settings = notificationSettings
        guard settings.channels.desktop else { return }
        guard settings.shouldNotify(event: event, isActive: isActive) else { return }
        var userInfo = Self.localUserInfo(for: payload)
        userInfo[notificationEventUserInfoKey] = event.rawValue
        localNotificationDeliverer.deliver(
            title: payload.title,
            body: payload.requiredAction ?? payload.detail ?? payload.kind.label,
            urgency: event == .needsInput ? .attention : .normal,
            playsSound: settings.channels.sound,
            userInfo: userInfo
        )
    }

    func markAllRead() {
        for i in notifications.indices {
            notifications[i].isRead = true
        }
    }

    func markRead(id: UUID) {
        if let index = notifications.firstIndex(where: { $0.id == id }) {
            notifications[index].isRead = true
        }
    }

    func dismiss(id: UUID) {
        notifications.removeAll { $0.id == id }
    }

    func clearAll() {
        notifications.removeAll()
    }

    func clearRead() {
        notifications.removeAll { $0.isRead }
    }

    func playAgentFinishSoundIfEnabled(outcome: AgentRunOutcome) {
        guard shouldPlayAgentFinishSound else { return }
        let soundName: NSSound.Name = switch outcome {
        case .completed:
            .init("Glass")
        case .failed:
            .init("Basso")
        case .cancelled:
            .init("Pop")
        }
        NSSound(named: soundName)?.play()
    }

    // MARK: - Turn-lifecycle system notifications

    /// Post a desktop notification for a completed / failed agent turn,
    /// honoring the shared config (master `enabled`, per-event flag, and
    /// focus-gating via `isActive`). Cancelled runs never notify.
    ///
    /// Delivery goes through the `LocalNotificationDelivering` seam; the real
    /// deliverer applies the app-bundle guard (`canUseUserNotifications`) and
    /// permission request, so callers do not re-check it here.
    ///
    /// `detail` is the last assistant message (already capped by the caller),
    /// used only to enrich the optional LLM summary. Delivery never depends on
    /// it — a missing `detail` just summarizes on event + title.
    ///
    /// `elapsedSeconds` is the turn's wall-clock duration in whole seconds,
    /// enforced against the `minTurnSeconds` floor (mirroring the TUI's
    /// `passes_min_turn`): a sub-threshold turn is suppressed. `nil` means the
    /// duration is unknown (e.g. a session whose end time was never stamped) —
    /// the floor is skipped rather than suppressing on missing data.
    ///
    /// `sessionRoute` is the model the turn ran on, which the picker may have
    /// left since. The summary goes to no other provider.
    func notifyAgentOutcome(
        outcome: AgentRunOutcome,
        isActive: Bool,
        title: String,
        body: String,
        detail: String? = nil,
        elapsedSeconds: Int? = nil,
        sessionRoute: SessionTitleService.SessionRoute? = nil,
        userInfo: [String: String]
    ) {
        guard let event = outcome.notificationEvent else { return }
        let settings = notificationSettings
        guard settings.channels.desktop else { return }
        guard settings.shouldNotify(event: event, isActive: isActive) else { return }
        if let elapsedSeconds, !settings.passesMinTurn(event: event, elapsedSeconds: elapsedSeconds) {
            return
        }
        deliverToast(
            event: event, title: title, body: body, detail: detail, sessionRoute: sessionRoute,
            userInfo: userInfo, settings: settings
        )
    }

    /// Post a desktop notification when a session is waiting for the user
    /// (approval request or an agent question). Gated by `events.needsInput`
    /// and never suppressed by focus — the user must act regardless.
    ///
    /// `detail` is the actual pending question (an `ask_user_question`) or a
    /// human-readable approval summary, threaded from the trigger site so the
    /// optional LLM headline can say *what* the agent is asking about. Delivery
    /// is never gated on it.
    func notifyNeedsInput(
        title: String,
        body: String,
        detail: String? = nil,
        sessionRoute: SessionTitleService.SessionRoute? = nil,
        userInfo: [String: String]
    ) {
        let settings = notificationSettings
        guard settings.channels.desktop else { return }
        guard settings.shouldNotify(event: .needsInput, isActive: NSApplication.shared.isActive) else { return }
        deliverToast(
            event: .needsInput, title: title, body: body, detail: detail, sessionRoute: sessionRoute,
            userInfo: userInfo, settings: settings
        )
    }

    /// Deliver a turn-lifecycle toast, optionally replacing the plain body with a
    /// one-line LLM headline when `summary.enabled` is set.
    ///
    /// Default (summary off): delivers synchronously — byte-identical to PR2, no
    /// LLM, no latency. Summary on: the headline is resolved OFF the main actor's
    /// critical path and delivered when ready; ANY failure (nil headline,
    /// pipeline error, timeout) falls back to the plain `body`. The toast is never
    /// suppressed by a summary failure and turn completion is never blocked.
    private func deliverToast(
        event: NotificationEvent,
        title: String,
        body: String,
        detail: String? = nil,
        sessionRoute: SessionTitleService.SessionRoute? = nil,
        userInfo: [String: String],
        settings: NotificationSettings
    ) {
        // Needs-input is inherently attention-worthy; a completed/failed turn is
        // normal unless the summary flags it. The summary can only raise the
        // baseline, never lower it.
        let baseUrgency: NotificationUrgency = event == .needsInput ? .attention : .normal
        let playsSound = settings.channels.sound
        var userInfo = userInfo
        userInfo[notificationEventUserInfoKey] = event.rawValue
        guard settings.summary.enabled else {
            localNotificationDeliverer.deliver(
                title: title,
                body: body,
                urgency: baseUrgency,
                playsSound: playsSound,
                userInfo: userInfo
            )
            return
        }
        let projectRoot = userInfo["project_root"] ?? ""
        let model = settings.summary.model
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.summarize(
                event,
                projectRoot,
                body,
                detail ?? "",
                model,
                sessionRoute
            )
            let urgency = baseUrgency.escalated(by: .from(outcome?.urgency))
            self.localNotificationDeliverer.deliver(
                title: title,
                body: outcome?.headline ?? body,
                urgency: urgency,
                playsSound: playsSound,
                userInfo: userInfo
            )
        }
    }

    private static func localUserInfo(for payload: WorkflowNotificationPayload) -> [String: String] {
        var info = [
            "workflow_notification_id": payload.id,
            "workflow_notification_kind": payload.kind.rawValue
        ]
        info["workflow_id"] = payload.workflowID
        info["trigger_id"] = payload.triggerID
        info["event_id"] = payload.eventID
        info["transcript_id"] = payload.transcriptID
        info["resource_url"] = payload.resourceURL
        info["required_action"] = payload.requiredAction
        return info
    }
}

// MARK: - Notification Center View

struct NotificationCenterView: View {
    @ObservedObject var manager: NotificationManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Label(L10n.Notifications.title, systemImage: "bell.fill")
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))

                if manager.unreadCount > 0 {
                    Text("\(manager.unreadCount)")
                        .font(.burin(BurinFontSize.caption, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(BurinColors.accent)
                        .continuousCornerRadius(BurinCornerRadius.lg)
                }

                Spacer()

                if !manager.notifications.isEmpty {
                    Button(action: { manager.markAllRead() }, label: {
                        Text(L10n.Notifications.markAllRead)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .padding(.horizontal, BurinSpacing.sm)
                            .padding(.vertical, BurinSpacing.xs)
                            .background(BurinColors.accentSubtle)
                            .foregroundColor(BurinColors.accent)
                            .continuousCornerRadius(BurinCornerRadius.sm)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()

                    Button(action: { manager.clearAll() }, label: {
                        Text(L10n.Notifications.clear)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .padding(.horizontal, BurinSpacing.sm)
                            .padding(.vertical, BurinSpacing.xs)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .foregroundColor(.secondary)
                            .continuousCornerRadius(BurinCornerRadius.sm)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                }
            }
            .padding(.horizontal, BurinSpacing.md)
            .padding(.top, BurinSpacing.md)
            .padding(.bottom, BurinSpacing.sm)

            Divider()

            if manager.notifications.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "bell.slash")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary.opacity(0.4))
                    Text(L10n.Notifications.empty)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(manager.notifications) { notification in
                            NotificationRow(
                                notification: notification,
                                onDismiss: { manager.dismiss(id: notification.id) },
                                onMarkRead: { manager.markRead(id: notification.id) }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

// MARK: - Notification Row

private struct NotificationRow: View {
    let notification: AppNotification
    let onDismiss: () -> Void
    let onMarkRead: () -> Void

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: notification.kind.icon)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(notification.kind.color)

                VStack(alignment: .leading, spacing: 2) {
                    Text(notification.message)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(notification.isRead ? .secondary : .primary)
                        .lineLimit(isExpanded ? nil : 2)

                    Text(notification.timestamp.timeAgo())
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }

                Spacer()

                HStack(spacing: 2) {
                    if notification.detail != nil || notification.workflowPayload != nil {
                        Button(action: { isExpanded.toggle() }, label: {
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.burin(BurinFontSize.micro))
                                .foregroundColor(.secondary)
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .accessibilityLabel(isExpanded ? L10n.Notifications.hideDetails : L10n.Notifications.showDetails)
                    }

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.burin(BurinFontSize.micro))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityLabel(L10n.Notifications.dismiss)
                }
            }

            // Expanded detail
            if isExpanded, let detail = notification.detail {
                Text(detail)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .padding(BurinSpacing.xsm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                    .continuousCornerRadius(BurinCornerRadius.sm)
            }

            if isExpanded, let payload = notification.workflowPayload {
                workflowMetadata(payload)
            }

            // Unread indicator
            if !notification.isRead {
                Color.clear.frame(height: 0)
                    .onAppear { onMarkRead() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(notification.isRead ? Color.clear : notification.kind.color.opacity(0.04))
    }

    @ViewBuilder
    private func workflowMetadata(_ payload: WorkflowNotificationPayload) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Workflow \(payload.kind.label)")
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .foregroundColor(.secondary)
            if !payload.actionNames.isEmpty {
                Text("Actions: \(payload.actionNames.joined(separator: ", "))")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
        }
        .padding(BurinSpacing.xsm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}
