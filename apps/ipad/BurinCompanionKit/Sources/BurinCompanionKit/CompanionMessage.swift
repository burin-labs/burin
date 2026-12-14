import Foundation

/// Constants both ends of the companion link agree on.
public enum CompanionWire {
    /// Bonjour service type the IDE advertises while the companion link is on.
    public static let bonjourType = "_burin-companion._tcp"
    /// Bumped on any incompatible change to the handshake or `CompanionMessage`.
    /// Version 2 encrypts every message frame (see `CompanionHandshake`).
    /// Version 3 sends typed submissions and adds projects and the atlas.
    /// Version 4 adds prototypes.
    /// Version 5 scopes every conversation-state frame to its project.
    /// Version 6 targets every mutation at an explicit draft or canonical session.
    public static let protocolVersion = 6
    /// Upper bound for one frame. Two rendered pages fit well under it.
    public static let maxFrameBytes = 24 * 1024 * 1024
}

/// One frame on the companion link, encoded as `{"type": ..., "body": ...}`.
public enum CompanionMessage: Sendable, Equatable {
    // iPad -> IDE
    case hello(Hello)
    case submit(Submission)
    case withdraw(SubmissionWithdrawal)
    case interpret(Submission)
    case searchGallery(CompanionGalleryQuery)
    case openWorkItem(CompanionOpenWorkItem)
    case requestHistory(CompanionHistoryRequest)
    case requestRepositoryStatus(CompanionRepositoryRequest)
    case selectProject(ProjectSelection)
    case requestAtlas(AtlasRequest)
    case control(CompanionControl)
    case selectSession(CompanionTarget)

    // IDE -> iPad
    case welcome(Welcome)
    case rejected(Rejection)
    case transcript(TranscriptSnapshot)
    case question(Question)
    case questionCleared(QuestionCleared)
    case submissionAccepted(SubmissionReceipt)
    case withdrawalReceipt(WithdrawalReceipt)
    case stopReceipt(CompanionStopReceipt)
    case notice(Notice)
    case projects(ProjectList)
    case sessions(CompanionSessionList)
    case illustration(CompanionIllustration)
    case gallery(CompanionGallery)
    case taskBound(CompanionTaskBinding)
    case historyPage(CompanionHistoryPage)
    case repositoryStatus(CompanionRepositoryStatus)
    case atlas(AtlasSnapshot)
    /// The followed project's prototypes; sent before any `prototype` it lists.
    case prototypes(PrototypeList)
    /// One new or changed prototype.
    case prototype(PrototypeArtifact)

    // iPad -> IDE, once, after a pairing welcome
    case pairingStored(PairingStored)
}

/// The device's answer to a pairing welcome: whether it kept the secret.
/// The IDE completes the pairing only on `stored == true`.
public struct PairingStored: Codable, Sendable, Equatable {
    public var stored: Bool
    public init(stored: Bool) { self.stored = stored }
}

/// The device's first encrypted frame. Opening it proves the device derived
/// the same session keys, so the IDE answers only after it arrives.
public struct Hello: Codable, Sendable, Equatable {
    public var deviceName: String

    public init(deviceName: String) {
        self.deviceName = deviceName
    }
}

public struct Welcome: Codable, Sendable, Equatable {
    public var hostName: String
    public var workspaceName: String?
    /// Issued once, when the user approves a pairing. The device keeps it in
    /// its Keychain and mixes it into every later session's keys; it never
    /// travels outside an encrypted frame.
    public var issuedSecret: Data?

    public init(hostName: String, workspaceName: String?, issuedSecret: Data?) {
        self.hostName = hostName
        self.workspaceName = workspaceName
        self.issuedSecret = issuedSecret
    }
}

public struct Rejection: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        case unsupportedVersion
        case unknownDevice
        case pairingClosed
        case pairingDenied
        case noWorkspace
    }
    public var reason: Reason
    public var detail: String

    public init(reason: Reason, detail: String) {
        self.reason = reason
        self.detail = detail
    }
}

public struct SketchPage: Codable, Sendable, Equatable {
    public var index: Int
    public var width: Double
    public var height: Double
    /// PNG render of the page. Encoded as base64 by `JSONEncoder`.
    public var png: Data
    public var strokes: [StrokeSummary]
    public var recognizedText: [TextRegion]

    public init(index: Int, width: Double, height: Double, png: Data, strokes: [StrokeSummary], recognizedText: [TextRegion]) {
        self.index = index
        self.width = width
        self.height = height
        self.png = png
        self.strokes = strokes
        self.recognizedText = recognizedText
    }
}

/// Geometry of one Pencil stroke, in page points, with a stable identity.
public struct StrokeSummary: Codable, Sendable, Equatable {
    public var id: String
    public var bounds: Rect
    public var start: Point
    public var end: Point
    /// Start and end lie close together relative to the stroke's size.
    public var isClosed: Bool
    public var pointCount: Int
    public var colorHex: String

    public init(id: String, bounds: Rect, start: Point, end: Point, isClosed: Bool, pointCount: Int, colorHex: String) {
        self.id = id
        self.bounds = bounds
        self.start = start
        self.end = end
        self.isClosed = isClosed
        self.pointCount = pointCount
        self.colorHex = colorHex
    }
}

public struct TextRegion: Codable, Sendable, Equatable {
    public var text: String
    public var bounds: Rect
    public var confidence: Double

    public init(text: String, bounds: Rect, confidence: Double) {
        self.text = text
        self.bounds = bounds
        self.confidence = confidence
    }
}

public struct Point: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct Rect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

public struct SubmissionReceipt: Codable, Sendable, Equatable {
    public var submissionID: String
    public var target: CompanionTarget?
    /// False when the IDE could not start a turn; the device keeps the sketch.
    public var accepted: Bool

    public init(submissionID: String, accepted: Bool = true, target: CompanionTarget? = nil) {
        self.submissionID = submissionID
        self.accepted = accepted
        self.target = target
    }
}

/// A short host message for the iPad to surface, such as a refused submit.
public struct Notice: Codable, Sendable, Equatable {
    public var text: String
    public init(text: String) { self.text = text }
}

public struct Question: Codable, Sendable, Equatable {
    public var target: CompanionTarget?
    public var multiple: Bool
    public var projectID: String?
    public var id: String
    public var text: String
    public var options: [String]
    public init(projectID: String?, id: String, text: String, options: [String], target: CompanionTarget? = nil, multiple: Bool = false) {
        self.target = target
        self.multiple = multiple
        self.projectID = projectID
        self.id = id
        self.text = text
        self.options = options
    }
}

public struct QuestionCleared: Codable, Sendable, Equatable {
    public var target: CompanionTarget?
    public var projectID: String?
    public init(projectID: String?, target: CompanionTarget? = nil) { self.projectID = projectID; self.target = target }
}

/// The visible tail of the conversation the companion is bound to.
public struct TranscriptSnapshot: Codable, Sendable, Equatable {
    public var target: CompanionTarget?
    public var projectID: String?
    public var conversationTitle: String?
    public var isRunning: Bool
    public var entries: [CompanionEntry]
    /// What the agent is doing right now, in the IDE's own words
    /// ("Preparing modules", "Thinking…"). Nil when idle.
    public var status: String?
    /// When the running turn started, for a live elapsed timer.
    public var startedAt: Date?
    public var executionID: UUID?

    public init(projectID: String?, conversationTitle: String?, isRunning: Bool, entries: [CompanionEntry], status: String? = nil, startedAt: Date? = nil, target: CompanionTarget? = nil, executionID: UUID? = nil) {
        self.target = target
        self.projectID = projectID
        self.conversationTitle = conversationTitle
        self.isRunning = isRunning
        self.entries = entries
        self.status = status
        self.startedAt = startedAt
        self.executionID = executionID
    }
}

public struct CompanionEntry: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case user, assistant, tool, thinking, question, plan, notice
    }
    public var id: String
    public var kind: Kind
    public var text: String
    public var toolName: String?
    /// Human label for a tool row, from the IDE's tool presentation table.
    public var label: String?
    /// SF Symbol name for a tool row, from the same table.
    public var symbol: String?
    public var isStreaming: Bool
    public var isError: Bool
    public var delivery: String?
    public var submissionID: String?

    public init(id: String, kind: Kind, text: String, toolName: String? = nil, label: String? = nil, symbol: String? = nil, isStreaming: Bool = false, isError: Bool = false, delivery: String? = nil, submissionID: String? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.toolName = toolName
        self.label = label
        self.symbol = symbol
        self.isStreaming = isStreaming
        self.isError = isError
        self.delivery = delivery
        self.submissionID = submissionID
    }
}

// MARK: - Project scope

/// Which project a frame's content belongs to.
public enum CompanionProjectScope: Sendable, Equatable {
    /// Not tied to a project: the link and submission receipts.
    case unscoped
    /// Belongs to this project; nil means "no project open on the Mac".
    case project(String?)
}

extension CompanionMessage {
    /// The project a device must be following to show this frame. Every
    /// case is listed, so a new message decides its scope where it is added.
    public var projectScope: CompanionProjectScope {
        switch self {
        case .atlas(let snapshot): .project(snapshot.projectID)
        case .prototypes(let list): .project(list.projectID)
        case .prototype(let page): .project(page.projectID)
        case .transcript(let snapshot): .project(snapshot.projectID)
        case .question(let question): .project(question.projectID)
        case .questionCleared(let cleared): .project(cleared.projectID)
        case .illustration(let reply): .project(reply.target.projectID)
        case .gallery(let gallery): .project(gallery.projectID)
        case .historyPage(let page): .project(page.target.projectID)
        case .repositoryStatus(let status): .project(status.target.projectID)
        // The project list is what defines the followed project.
        case .projects, .sessions, .taskBound: .unscoped
        case .welcome, .rejected, .submissionAccepted, .withdrawalReceipt, .stopReceipt, .notice: .unscoped
        // Device to Mac; the Mac routes these itself (a submission by its own project).
        case .hello, .submit, .withdraw, .interpret, .searchGallery, .openWorkItem, .requestHistory, .requestRepositoryStatus, .selectProject, .selectSession, .requestAtlas, .control, .pairingStored: .unscoped
        }
    }

    /// Whether a device following `followedProjectID` shows this frame. A
    /// late frame for a project it has left is dropped.
    public func admits(followedProjectID: String?) -> Bool {
        switch projectScope {
        case .unscoped: true
        case .project(let id): id == followedProjectID
        }
    }
}

// MARK: - Framing

extension CompanionMessage: Codable {
    private enum Key: String, CodingKey { case type, body }

    private var typeName: String {
        switch self {
        case .hello: "hello"
        case .submit: "submit"
        case .withdraw: "withdraw"
        case .withdrawalReceipt: "withdrawal_receipt"
        case .stopReceipt: "stop_receipt"
        case .interpret: "interpret"
        case .searchGallery: "search_gallery"
        case .openWorkItem: "open_work_item"
        case .requestHistory: "request_history"
        case .requestRepositoryStatus: "request_repository_status"
        case .repositoryStatus: "repository_status"
        case .historyPage: "history_page"
        case .selectProject: "select_project"
        case .requestAtlas: "request_atlas"
        case .projects: "projects"
        case .atlas: "atlas"
        case .prototypes: "prototypes"
        case .prototype: "prototype"
        case .control: "control"
        case .selectSession: "select_session"
        case .sessions: "sessions"
        case .illustration: "illustration"
        case .gallery: "gallery"
        case .taskBound: "task_bound"
        case .welcome: "welcome"
        case .rejected: "rejected"
        case .transcript: "transcript"
        case .question: "question"
        case .questionCleared: "question_cleared"
        case .submissionAccepted: "submission_accepted"
        case .notice: "notice"
        case .pairingStored: "pairing_stored"
        }
    }

    // One flat case per wire tag; splitting it would only scatter the table.
    // swiftlint:disable:next cyclomatic_complexity
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(typeName, forKey: .type)
        switch self {
        case .hello(let body): try container.encode(body, forKey: .body)
        case .submit(let body): try container.encode(body, forKey: .body)
        case .withdraw(let body): try container.encode(body, forKey: .body)
        case .withdrawalReceipt(let body): try container.encode(body, forKey: .body)
        case .stopReceipt(let body): try container.encode(body, forKey: .body)
        case .interpret(let body): try container.encode(body, forKey: .body)
        case .searchGallery(let body): try container.encode(body, forKey: .body)
        case .openWorkItem(let body): try container.encode(body, forKey: .body)
        case .requestHistory(let body): try container.encode(body, forKey: .body)
        case .historyPage(let body): try container.encode(body, forKey: .body)
        case .requestRepositoryStatus(let body): try container.encode(body, forKey: .body)
        case .repositoryStatus(let body): try container.encode(body, forKey: .body)
        case .selectProject(let body): try container.encode(body, forKey: .body)
        case .requestAtlas(let body): try container.encode(body, forKey: .body)
        case .projects(let body): try container.encode(body, forKey: .body)
        case .atlas(let body): try container.encode(body, forKey: .body)
        case .prototypes(let body): try container.encode(body, forKey: .body)
        case .prototype(let body): try container.encode(body, forKey: .body)
        case .control(let body): try container.encode(body, forKey: .body)
        case .selectSession(let body): try container.encode(body, forKey: .body)
        case .sessions(let body): try container.encode(body, forKey: .body)
        case .illustration(let body): try container.encode(body, forKey: .body)
        case .gallery(let body): try container.encode(body, forKey: .body)
        case .taskBound(let body): try container.encode(body, forKey: .body)
        case .welcome(let body): try container.encode(body, forKey: .body)
        case .rejected(let body): try container.encode(body, forKey: .body)
        case .transcript(let body): try container.encode(body, forKey: .body)
        case .question(let body): try container.encode(body, forKey: .body)
        case .questionCleared(let body): try container.encode(body, forKey: .body)
        case .submissionAccepted(let body): try container.encode(body, forKey: .body)
        case .notice(let body): try container.encode(body, forKey: .body)
        case .pairingStored(let body): try container.encode(body, forKey: .body)
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "hello": self = .hello(try container.decode(Hello.self, forKey: .body))
        case "submit": self = .submit(try container.decode(Submission.self, forKey: .body))
        case "withdraw": self = .withdraw(try container.decode(SubmissionWithdrawal.self, forKey: .body))
        case "withdrawal_receipt": self = .withdrawalReceipt(try container.decode(WithdrawalReceipt.self, forKey: .body))
        case "stop_receipt": self = .stopReceipt(try container.decode(CompanionStopReceipt.self, forKey: .body))
        case "interpret": self = .interpret(try container.decode(Submission.self, forKey: .body))
        case "search_gallery": self = .searchGallery(try container.decode(CompanionGalleryQuery.self, forKey: .body))
        case "open_work_item": self = .openWorkItem(try container.decode(CompanionOpenWorkItem.self, forKey: .body))
        case "request_history": self = .requestHistory(try container.decode(CompanionHistoryRequest.self, forKey: .body))
        case "history_page": self = .historyPage(try container.decode(CompanionHistoryPage.self, forKey: .body))
        case "request_repository_status": self = .requestRepositoryStatus(try container.decode(CompanionRepositoryRequest.self, forKey: .body))
        case "repository_status": self = .repositoryStatus(try container.decode(CompanionRepositoryStatus.self, forKey: .body))
        case "select_project": self = .selectProject(try container.decode(ProjectSelection.self, forKey: .body))
        case "request_atlas": self = .requestAtlas(try container.decode(AtlasRequest.self, forKey: .body))
        case "projects": self = .projects(try container.decode(ProjectList.self, forKey: .body))
        case "atlas": self = .atlas(try container.decode(AtlasSnapshot.self, forKey: .body))
        case "prototypes": self = .prototypes(try container.decode(PrototypeList.self, forKey: .body))
        case "prototype": self = .prototype(try container.decode(PrototypeArtifact.self, forKey: .body))
        case "control": self = .control(try container.decode(CompanionControl.self, forKey: .body))
        case "select_session": self = .selectSession(try container.decode(CompanionTarget.self, forKey: .body))
        case "sessions": self = .sessions(try container.decode(CompanionSessionList.self, forKey: .body))
        case "illustration": self = .illustration(try container.decode(CompanionIllustration.self, forKey: .body))
        case "gallery": self = .gallery(try container.decode(CompanionGallery.self, forKey: .body))
        case "task_bound": self = .taskBound(try container.decode(CompanionTaskBinding.self, forKey: .body))
        case "welcome": self = .welcome(try container.decode(Welcome.self, forKey: .body))
        case "rejected": self = .rejected(try container.decode(Rejection.self, forKey: .body))
        case "transcript": self = .transcript(try container.decode(TranscriptSnapshot.self, forKey: .body))
        case "question": self = .question(try container.decode(Question.self, forKey: .body))
        case "question_cleared": self = .questionCleared(try container.decode(QuestionCleared.self, forKey: .body))
        case "submission_accepted": self = .submissionAccepted(try container.decode(SubmissionReceipt.self, forKey: .body))
        case "notice": self = .notice(try container.decode(Notice.self, forKey: .body))
        case "pairing_stored": self = .pairingStored(try container.decode(PairingStored.self, forKey: .body))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "unknown companion message type \(type)")
        }
    }

    public func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public static func decode(_ data: Data) throws -> CompanionMessage {
        try JSONDecoder().decode(CompanionMessage.self, from: data)
    }
}
