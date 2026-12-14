import Foundation

/// Reconciles the original immutable request and stops its owner without
/// admitting a new turn. Replayed withdrawals never replay submissions.
public struct SubmissionWithdrawal: Codable, Sendable, Equatable {
    public var submission: Submission
    public init(submission: Submission) { self.submission = submission }
}

public struct WithdrawalReceipt: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case notAdmitted, stopRequested, superseded, unresolved
    }
    public var submissionID: String
    public var status: Status
    public var target: CompanionTarget?
    public var detail: String?
    public init(submissionID: String, status: Status, target: CompanionTarget? = nil, detail: String? = nil) {
        self.submissionID = submissionID
        self.status = status
        self.target = target
        self.detail = detail
    }
}

/// Work handed from the device to the agent: an optional note plus typed
/// attachments. Each attachment kind owns its media type, its data, and how
/// it reads in the user's bubble; the IDE forwards any kind the same way and
/// Harn pairs each media type with its own reading brief.
public struct Submission: Codable, Sendable, Equatable {
    public var id: String
    public var note: String?
    public var attachments: [Attachment]
    /// The project it was made for (`ProjectSummary.id`). Queued work goes
    /// there even if the device has since switched projects; nil means
    /// whichever project the IDE follows.
    public var projectID: String?
    public var target: CompanionTarget?

    public init(id: String, note: String?, projectID: String? = nil, target: CompanionTarget? = nil, attachments: [Attachment]) {
        self.id = id
        self.note = note
        self.attachments = attachments
        self.projectID = projectID
        self.target = target
    }

    private enum CodingKeys: String, CodingKey { case id, note, attachments, target, projectID = "project_id" }

    /// What the user bubble shows: each attachment at a glance, then the note.
    public var summary: String {
        let lines = attachments.map(\.summary)
        guard let note, !note.isEmpty else { return lines.joined(separator: "\n") }
        return (lines + ["", note]).joined(separator: "\n")
    }

    /// Page renders and other pictures, sent as image content.
    public var images: [Data] {
        attachments.flatMap(\.images).filter { !$0.isEmpty }
    }

    public var workIntent: WorkIntent? {
        attachments.compactMap {
            if case .workIntent(let intent) = $0 { return intent }
            return nil
        }.first
    }
}

public enum Attachment: Sendable, Equatable {
    /// A drawing toward a target architecture.
    case sketch(Sketch)
    /// Parts of the codebase atlas the person pointed at, with what they want.
    case atlasFocus(AtlasFocus)
    /// A drawing to build as a working prototype, or corrections to one.
    case prototypeRequest(PrototypeRequest)
    case workIntent(WorkIntent)

    public var mediaType: String {
        switch self {
        case .sketch: Sketch.mediaType
        case .atlasFocus: AtlasFocus.mediaType
        case .prototypeRequest: PrototypeRequest.mediaType
        case .workIntent: WorkIntent.mediaType
        }
    }

    public var summary: String {
        switch self {
        case .sketch(let sketch): sketch.summary
        case .atlasFocus(let focus): focus.summary
        case .prototypeRequest(let request): request.summary
        case .workIntent(let intent): "Notebook \(intent.mode.rawValue) · revision \(intent.revision)"
        }
    }

    public var images: [Data] {
        switch self {
        case .sketch(let sketch): sketch.pages.map(\.png)
        case .prototypeRequest(let request): request.pages.map(\.png)
        case .atlasFocus: []
        case .workIntent: []
        }
    }

    /// Everything the agent reads as data, as sorted-key JSON. Page renders
    /// are excluded; they travel as images.
    public func manifestJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data?
        switch self {
        case .sketch(let sketch): data = try? encoder.encode(sketch.manifest)
        case .atlasFocus(let focus): data = try? encoder.encode(focus)
        case .prototypeRequest(let request): data = try? encoder.encode(request.manifest)
        case .workIntent(let intent): data = try? encoder.encode(intent)
        }
        return data.flatMap { String(bytes: $0, encoding: .utf8) } ?? "{}"
    }
}

extension Attachment: Codable {
    private enum Key: String, CodingKey { case kind, body }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .sketch(let body):
            try container.encode("sketch", forKey: .kind)
            try container.encode(body, forKey: .body)
        case .atlasFocus(let body):
            try container.encode("atlas_focus", forKey: .kind)
            try container.encode(body, forKey: .body)
        case .prototypeRequest(let body):
            try container.encode("prototype_request", forKey: .kind)
            try container.encode(body, forKey: .body)
        case .workIntent(let body):
            try container.encode("work_intent", forKey: .kind)
            try container.encode(body, forKey: .body)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "sketch": self = .sketch(try container.decode(Sketch.self, forKey: .body))
        case "atlas_focus": self = .atlasFocus(try container.decode(AtlasFocus.self, forKey: .body))
        case "prototype_request": self = .prototypeRequest(try container.decode(PrototypeRequest.self, forKey: .body))
        case "work_intent": self = .workIntent(try container.decode(WorkIntent.self, forKey: .body))
        case let kind:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "unknown attachment kind \(kind)")
        }
    }
}

public struct Sketch: Codable, Sendable, Equatable {
    public static let mediaType = "application/vnd.burin.sketch+json"
    public var pages: [SketchPage]

    public init(pages: [SketchPage]) { self.pages = pages }

    public var summary: String {
        let strokes = pages.reduce(0) { $0 + $1.strokes.count }
        return "✏️ Sketch from iPad · \(pages.count) page\(pages.count == 1 ? "" : "s") · \(strokes) stroke\(strokes == 1 ? "" : "s")"
    }

    var manifest: SketchManifest {
        SketchManifest(pages: pages.map {
            .init(index: $0.index, width: $0.width, height: $0.height, strokes: $0.strokes, recognizedText: $0.recognizedText)
        })
    }
}

/// A sketch as the agent reads it: every page without its render.
struct SketchManifest: Encodable {
    var pages: [SketchManifestPage]
}

struct SketchManifestPage: Encodable {
    var index: Int
    var width: Double
    var height: Double
    var strokes: [StrokeSummary]
    var recognizedText: [TextRegion]
}

/// Atlas nodes the person selected and what they asked for. The nodes are
/// copied as they were shown, so the agent reads exactly what the person saw,
/// including whether a summary was stale.
public struct AtlasFocus: Codable, Sendable, Equatable {
    public static let mediaType = "application/vnd.burin.atlas-focus+json"
    public var projectName: String?
    /// The request in the person's words, such as "rework this into one module".
    public var request: String?
    public var nodes: [AtlasNode]
    /// Imports among the focused nodes and to their direct neighbours.
    public var edges: [AtlasEdge]

    public init(projectName: String?, request: String?, nodes: [AtlasNode], edges: [AtlasEdge]) {
        self.projectName = projectName
        self.request = request
        self.nodes = nodes
        self.edges = edges
    }

    private enum CodingKeys: String, CodingKey {
        case projectName = "project_name", request, nodes, edges
    }

    public var summary: String {
        let names = nodes.prefix(3).map(\.label).joined(separator: ", ")
        let more = nodes.count > 3 ? " and \(nodes.count - 3) more" : ""
        return "🗺 From the atlas: \(names)\(more)"
    }
}
