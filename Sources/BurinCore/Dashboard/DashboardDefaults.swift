import Foundation

public struct DashboardDefaultSection: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public enum DashboardDefaults {
    public static let documentID = "home"
    public static let startSectionID = "start-my-day"
    public static let tasksSectionID = "tasks"
    public static let jobsSectionID = "jobs"
    public static let bulletinsSectionID = "profile-bulletins"
    public static let infoSectionID = "info"
    public static let widgetsSectionID = "widgets"

    public static let sections: [DashboardDefaultSection] = [
        DashboardDefaultSection(id: startSectionID, title: "Start My Day"),
        DashboardDefaultSection(id: tasksSectionID, title: "Tasks"),
        DashboardDefaultSection(id: jobsSectionID, title: "Jobs"),
        DashboardDefaultSection(id: bulletinsSectionID, title: "Profile Bulletins"),
        DashboardDefaultSection(id: infoSectionID, title: "Info"),
        DashboardDefaultSection(id: widgetsSectionID, title: "Widgets / Pinned Artifacts")
    ]

    public static func sectionTitle(for id: String) -> String? {
        sections.first { $0.id == id }?.title
    }

    public static func defaultDocument(now: Date) -> DashboardDocument {
        DashboardDocument(
            id: documentID,
            sections: sections.map {
                DashboardSection(id: $0.id, title: $0.title, createdAt: now, updatedAt: now)
            },
            createdAt: now,
            updatedAt: now
        )
    }
}

public enum DashboardNotifications {
    public static let didChange = Notification.Name("burin.dashboard.didChange")
    public static let projectRootKey = "projectRoot"
}
