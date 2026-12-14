//
//  NotificationPresentationPolicy.swift
//  burin
//
//  One owner for "what does a delivered notification show while Burin is the
//  foreground app". `willPresent` is the only place macOS asks, and it sees a
//  bare `UNNotification` with no view of the settings the poster applied, so the
//  answer is re-derived from the same `NotificationSettings` predicate rather
//  than hard-coded there.
//

import BurinCore
import Foundation
import UserNotifications

/// `userInfo` key carrying the turn-lifecycle event a delivered notification was
/// gated by. `NotificationManager` stamps it on every toast it posts so the
/// foreground presentation callback can apply the same per-event policy.
let notificationEventUserInfoKey = "notification_event"

/// The banner / sound decision for a notification arriving while Burin is
/// frontmost.
struct NotificationPresentation: Equatable {
    var banner: Bool
    var sound: Bool

    static let suppressed = NotificationPresentation(banner: false, sound: false)

    /// Whether to banner and/or sound a foreground notification.
    ///
    /// Gates, in order: the master switch, the desktop channel, then the
    /// per-event and focus policy owned by `shouldNotify` (which exempts
    /// `.needsInput` from focus-gating). Sound is decided separately by
    /// `channels.sound`, so a user who wants silent banners gets them.
    ///
    /// `event` is `nil` for a notification posted outside `NotificationManager`
    /// and therefore carrying no event tag. Those keep the master and channel
    /// gates but skip the per-event and focus gates — missing data must not
    /// silently invent a suppression the user never asked for.
    ///
    /// Suppressing presentation silences only the banner and its sound. macOS
    /// still delivers the notification, so Notification Center history and the
    /// click-through action in `didReceive` survive a user who turned banners
    /// off.
    static func decide(
        settings: NotificationSettings,
        event: NotificationEvent?,
        isActive: Bool
    ) -> NotificationPresentation {
        guard settings.enabled, settings.channels.desktop else { return .suppressed }
        if let event, !settings.shouldNotify(event: event, isActive: isActive) {
            return .suppressed
        }
        return NotificationPresentation(banner: true, sound: settings.channels.sound)
    }

    /// Convenience over the raw `UNNotification` payload, reading the event tag
    /// stamped by `NotificationManager`.
    static func decide(
        settings: NotificationSettings,
        userInfo: [AnyHashable: Any],
        isActive: Bool
    ) -> NotificationPresentation {
        let raw = userInfo[notificationEventUserInfoKey] as? String
        return decide(
            settings: settings,
            event: raw.flatMap(NotificationEvent.init(rawValue:)),
            isActive: isActive
        )
    }

    var presentationOptions: UNNotificationPresentationOptions {
        var options: UNNotificationPresentationOptions = []
        if banner { options.insert(.banner) }
        if sound { options.insert(.sound) }
        return options
    }
}
