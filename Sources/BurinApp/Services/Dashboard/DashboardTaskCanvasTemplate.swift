import Foundation
import CanvasCore
import CollaborationEngine
import BurinCore

enum DashboardTaskCanvasTemplate {
    static func apply(
        to document: inout CanvasDocumentData,
        task: TaskCard,
        cardID: String,
        sourceLinks: [DashboardExternalRef] = [],
        relatedRefs: [DashboardRelatedRef] = []
    ) {
        document.viewportX = -48
        document.viewportY = -32
        document.viewportZoom = 0.85

        addText(
            to: &document,
            spec: TextSpec(
                text: task.title,
                frame: CanvasRect(x: 48, y: 36, width: 520, height: 34),
                color: "black",
                zIndex: 1
            )
        )
        addSticky(
            to: &document,
            spec: StickySpec(
                label: contextText(task: task, cardID: cardID),
                frame: CanvasRect(x: 48, y: 96, width: 520, height: 150),
                color: "blue",
                zIndex: 2
            )
        )
        addLane(
            to: &document,
            spec: LaneSpec(
                title: "Plan",
                body: "- Next step\n- In progress\n- Done",
                x: 48,
                y: 292,
                color: "green",
                zIndex: 3
            )
        )
        addLane(
            to: &document,
            spec: LaneSpec(
                title: "Open Questions",
                body: "- Decision needed\n- Blocked on",
                x: 404,
                y: 292,
                color: "orange",
                zIndex: 4
            )
        )
        addLane(
            to: &document,
            spec: LaneSpec(
                title: "Receipts & Links",
                body: receiptsText(task: task, sourceLinks: sourceLinks, relatedRefs: relatedRefs),
                x: 760,
                y: 292,
                color: "teal",
                zIndex: 5
            )
        )
    }

    private static func addLane(
        to document: inout CanvasDocumentData,
        spec: LaneSpec
    ) {
        addSticky(
            to: &document,
            spec: StickySpec(
                label: "\(spec.title)\n\n\(spec.body)",
                frame: CanvasRect(x: spec.x, y: spec.y, width: 300, height: 260),
                color: spec.color,
                zIndex: spec.zIndex
            )
        )
    }

    private static func addSticky(
        to document: inout CanvasDocumentData,
        spec: StickySpec
    ) {
        let id = document.nextElementID()
        let timestamp = document.clock.counter
        let site = document.siteId
        var element = CanvasElement.shape(
            id: id,
            kind: .stickyNote,
            frame: CanvasRect(
                x: spec.frame.minX,
                y: spec.frame.minY,
                width: spec.frame.width,
                height: spec.frame.height
            ),
            color: spec.color,
            timestamp: timestamp,
            site: site
        )
        element.label = .init(spec.label, timestamp: timestamp, site: site)
        element.zIndex = .init(spec.zIndex, timestamp: timestamp, site: site)
        document.elements[id.stringKey] = element
    }

    private static func addText(
        to document: inout CanvasDocumentData,
        spec: TextSpec
    ) {
        let id = document.nextElementID()
        let timestamp = document.clock.counter
        let site = document.siteId
        var element = CanvasElement.text(
            id: id,
            position: CanvasPoint(x: spec.frame.minX, y: spec.frame.minY),
            text: spec.text,
            color: spec.color,
            timestamp: timestamp,
            site: site
        )
        element.width = .init(spec.frame.width, timestamp: timestamp, site: site)
        element.height = .init(spec.frame.height, timestamp: timestamp, site: site)
        element.zIndex = .init(spec.zIndex, timestamp: timestamp, site: site)
        document.elements[id.stringKey] = element
    }

    private static func contextText(task: TaskCard, cardID: String) -> String {
        var lines = ["Context", "Task card: \(cardID)"]
        if let summary = task.summary, !summary.isEmpty {
            lines.append("")
            lines.append(summary)
        }
        if let conversationID = task.conversationID {
            lines.append("")
            lines.append("Conversation: \(conversationID)")
        }
        return lines.joined(separator: "\n")
    }

    private static func receiptsText(
        task: TaskCard,
        sourceLinks: [DashboardExternalRef],
        relatedRefs: [DashboardRelatedRef]
    ) -> String {
        var lines: [String] = []
        if let canvasID = task.canvasID {
            lines.append("Canvas: \(canvasID)")
        }
        if let workflowID = task.workflowID {
            lines.append("Workflow: \(workflowID)")
        }
        if !task.runIDs.isEmpty {
            lines.append("Runs: \(task.runIDs.joined(separator: ", "))")
        }
        appendRefs(task.githubRefs, title: "GitHub", to: &lines)
        appendRefs(task.slackRefs, title: "Slack", to: &lines)
        appendRefs(sourceLinks, title: "Source", to: &lines)
        if !relatedRefs.isEmpty {
            lines.append("Related: \(relatedRefs.map(Self.relatedRefLabel).joined(separator: ", "))")
        }
        if !task.widgetRefs.isEmpty {
            lines.append("Widgets: \(task.widgetRefs.map(\.title).joined(separator: ", "))")
        }
        return lines.isEmpty ? "- Drop receipts here" : lines.joined(separator: "\n")
    }

    private static func appendRefs(
        _ refs: [DashboardExternalRef],
        title: String,
        to lines: inout [String]
    ) {
        guard !refs.isEmpty else { return }
        let labels = refs.map { $0.label ?? $0.externalID ?? $0.url ?? $0.id }
        lines.append("\(title): \(labels.joined(separator: ", "))")
    }

    private static func relatedRefLabel(_ ref: DashboardRelatedRef) -> String {
        ref.label ?? ref.externalID ?? ref.url ?? ref.id
    }

    private struct LaneSpec {
        var title: String
        var body: String
        var x: CanvasFloat
        var y: CanvasFloat
        var color: String
        var zIndex: Double
    }

    private struct StickySpec {
        var label: String
        var frame: CanvasRect
        var color: String
        var zIndex: Double
    }

    private struct TextSpec {
        var text: String
        var frame: CanvasRect
        var color: String
        var zIndex: Double
    }
}
