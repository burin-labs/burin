// Generated from spec/launch-surface-visibility.json. Do not edit.
import Foundation

public enum LaunchSurface: String, Sendable, CaseIterable {
    case ipadCompanion
    case workbenchPortal
    case debugMenu
    case mergeCaptain
    case flagConsole
    case dashboardFixtureImporter

    public var flagKey: String {
        switch self {
        case .ipadCompanion: return "launch.ipadCompanion"
        case .workbenchPortal: return "launch.workbenchPortal"
        case .debugMenu: return "launch.debugMenu"
        case .mergeCaptain: return "launch.mergeCaptain"
        case .flagConsole: return "launch.flagConsole"
        case .dashboardFixtureImporter: return "launch.dashboardFixtureImporter"
        }
    }

    public static func owningCommand(_ name: String) -> LaunchSurface? {
        switch name {
        case "/portal": return .workbenchPortal
        case "/merge-captain": return .mergeCaptain
        case "/flags": return .flagConsole
        default: return nil
        }
    }

    public static func owningNotification(_ name: String) -> LaunchSurface? {
        switch name {
        case "burin.openHarnNotebook": return .debugMenu
        case "burin.showEngineVersion": return .debugMenu
        default: return nil
        }
    }
}

public enum LaunchSurfaceWindow: String, Sendable {
    case ipadCompanion = "burin.companion"
}

public extension FeatureFlags {
    func isVisible(_ surface: LaunchSurface) -> Bool { isEnabled(surface.flagKey) }

    func isCommandVisible(_ name: String) -> Bool {
        LaunchSurface.owningCommand(name).map { isVisible($0) } ?? true
    }

    func isNotificationVisible(_ name: Notification.Name) -> Bool {
        LaunchSurface.owningNotification(name.rawValue).map { isVisible($0) } ?? true
    }
}
