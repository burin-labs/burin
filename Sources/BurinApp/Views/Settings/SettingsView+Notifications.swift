//
//  SettingsView+Notifications.swift
//  burin
//
//  Settings section for opt-in turn-end / needs-input notifications. Toggles
//  bind to the shared `~/.burin/config.json` `notifications` block via
//  `NotificationSettings` (NOT UserDefaults), so changes round-trip with the
//  Burin terminal app.
//

import SwiftUI
import BurinCore
import UserNotifications

extension SettingsView {
    var notificationsSection: some View {
        NotificationsSettingsView()
    }
}

struct NotificationsSettingsView: View {
    @State private var settings = NotificationSettings.load()
    @State private var desktopAvailability: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsL10n.Notifications.sectionTitle)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(SettingsL10n.Notifications.sectionHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)

            SettingsToggle(
                SettingsRegistry.notificationsEnabled,
                title: SettingsL10n.Notifications.enabled,
                subtitle: SettingsL10n.Notifications.enabledHelp,
                isOn: boolBinding(\.enabled)
            )

            Divider()

            Group {
                Text(SettingsRow.notifyTurnComplete.section)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    .foregroundColor(BurinColors.textMuted)

                SettingsToggle(.notifyTurnComplete, isOn: boolBinding(\.events.turnComplete))
                SettingsToggle(.notifyNeedsInput, isOn: boolBinding(\.events.needsInput))
                SettingsToggle(.notifyFailed, isOn: boolBinding(\.events.failed))

                Divider()

                Text(SettingsRow.notifyDesktop.section)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    .foregroundColor(BurinColors.textMuted)

                SettingsToggle(.notifyDesktop, isOn: boolBinding(\.channels.desktop))
                if let desktopAvailability {
                    Text(desktopAvailability)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
                SettingsToggle(.notifySound, isOn: boolBinding(\.channels.sound))

                Divider()

                SettingsToggle(
                    SettingsRegistry.notificationsOnlyWhenUnfocused,
                    title: SettingsL10n.Notifications.onlyWhenUnfocused,
                    subtitle: SettingsL10n.Notifications.onlyWhenUnfocusedHelp,
                    isOn: boolBinding(\.onlyWhenUnfocused)
                )
            }
            .disabled(!settings.enabled)
            .opacity(settings.enabled ? 1 : 0.5)
        }
        .settingsSectionCard()
        .onAppear { settings = NotificationSettings.load() }
        .task { await refreshDesktopAvailability() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshDesktopAvailability() }
        }
    }

    private func refreshDesktopAvailability() async {
        guard SystemNotificationSupport.canUseUserNotifications() else { return }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        desktopAvailability = status == .denied ? SettingsL10n.Notifications.permissionDenied : nil
    }

    /// Binds one shared-settings leaf to the local snapshot. Each write merges
    /// only that leaf into the latest block read under the cross-process lock,
    /// so another Burin process cannot lose a disjoint notification edit.
    private func boolBinding(_ keyPath: WritableKeyPath<NotificationSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { newValue in
                settings[keyPath: keyPath] = newValue
                do {
                    settings = try NotificationSettings.update {
                        $0[keyPath: keyPath] = newValue
                    }
                } catch {
                    settings = NotificationSettings.load()
                    let logger = BurinLogger(
                        subsystem: "com.burin.code",
                        category: "notification-settings"
                    )
                    logger.error("Failed to save notification settings: \(error.localizedDescription)")
                }
            }
        )
    }
}
