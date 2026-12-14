import Foundation
import BurinCore

public struct CrossSurfaceAcceptanceSpec: Decodable, Sendable {
    public let schemaVersion: Int
    public let name: String
    public let description: String
    public let launchGateCommand: String
    public let ownerIssue: String
    public let surfaces: [String]
    public let executionContract: CrossSurfaceExecutionContract
    public let launchPrimitives: [CrossSurfaceLaunchPrimitive]
    public let scenarios: [CrossSurfaceScenario]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case name
        case description
        case launchGateCommand = "launch_gate_command"
        case ownerIssue = "owner_issue"
        case surfaces
        case executionContract = "execution_contract"
        case launchPrimitives = "launch_primitives"
        case scenarios
    }

    public static func load(anchorFilePath: String = #filePath) throws -> CrossSurfaceAcceptanceSpec {
        let path = try specPath(anchorFilePath: anchorFilePath)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(CrossSurfaceAcceptanceSpec.self, from: data)
    }

    public func scenario(id: String) throws -> CrossSurfaceScenario {
        guard let scenario = scenarios.first(where: { $0.id == id }) else {
            throw CrossSurfaceAcceptanceSpecError.scenarioMissing(id)
        }
        return scenario
    }

    public func supportedScenarios(surface: String, behavior: String? = nil) -> [CrossSurfaceScenario] {
        scenarios.filter { scenario in
            guard scenario.support(surface: surface)?.status == .supported else { return false }
            guard let behavior else { return true }
            return scenario.behaviors.contains(behavior)
        }
    }

    private static func specPath(anchorFilePath: String) throws -> String {
        var directory = URL(fileURLWithPath: anchorFilePath).deletingLastPathComponent()
        for _ in 0..<12 {
            let candidate = directory
                .appendingPathComponent("spec", isDirectory: true)
                .appendingPathComponent("cross-surface-acceptance.json")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate.path
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        throw CrossSurfaceAcceptanceSpecError.specMissing
    }
}

public struct CrossSurfaceExecutionContract: Decodable, Sendable {
    public let eventOwner: CrossSurfaceEventOwner
    public let transcriptOwner: CrossSurfaceTranscriptOwner
    public let requiredEvidence: [String]
    public let terminalOutcomes: [String]
    public let dispatchTiming: [String: String]

    enum CodingKeys: String, CodingKey {
        case eventOwner = "event_owner"
        case transcriptOwner = "transcript_owner"
        case requiredEvidence = "required_evidence"
        case terminalOutcomes = "terminal_outcomes"
        case dispatchTiming = "dispatch_timing"
    }
}

public struct CrossSurfaceEventOwner: Decodable, Sendable {
    public let system: String
    public let path: String
}

public struct CrossSurfaceTranscriptOwner: Decodable, Sendable {
    public let type: String
    public let path: String
}

public struct CrossSurfaceLaunchPrimitive: Decodable, Sendable {
    public let id: String
    public let surface: String
    public let ownerPath: String
    public let userPath: String
    public let livenessSignal: String
    public let permissionBehavior: String
    public let demo: CrossSurfaceDemoContract
    public let nativeSmoke: CrossSurfaceNativeSmoke

    enum CodingKeys: String, CodingKey {
        case id
        case surface
        case ownerPath = "owner_path"
        case userPath = "user_path"
        case livenessSignal = "liveness_signal"
        case permissionBehavior = "permission_behavior"
        case demo
        case nativeSmoke = "native_smoke"
    }
}

public struct CrossSurfaceDemoContract: Decodable, Sendable {
    public let scenarioId: String
    public let maxSeconds: Int
    public let command: String

    enum CodingKeys: String, CodingKey {
        case scenarioId = "scenario_id"
        case maxSeconds = "max_seconds"
        case command
    }
}

public struct CrossSurfaceNativeSmoke: Decodable, Sendable {
    public let path: String
    public let test: String
}

public struct CrossSurfaceScenario: Decodable, Sendable {
    public let id: String
    public let title: String
    public let fixture: String
    public let behaviors: [String]
    public let events: [CrossSurfaceEvent]
    public let expected: [String: ACPValue]
    public let plan: [String: ACPValue]?
    public let agentEvent: [String: ACPValue]?
    public let supervisionEvent: [String: ACPValue]?
    public let surfaceSupport: [String: SurfaceSupportDecision]

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case fixture
        case behaviors
        case events
        case expected
        case plan
        case agentEvent = "agent_event"
        case supervisionEvent = "supervision_event"
        case surfaceSupport = "surface_support"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.fixture = try container.decode(String.self, forKey: .fixture)
        self.behaviors = try container.decode([String].self, forKey: .behaviors)
        self.events = try container.decodeIfPresent([CrossSurfaceEvent].self, forKey: .events) ?? []
        self.expected = try container.decode([String: ACPValue].self, forKey: .expected)
        self.plan = try container.decodeIfPresent([String: ACPValue].self, forKey: .plan)
        self.agentEvent = try container.decodeIfPresent([String: ACPValue].self, forKey: .agentEvent)
        self.supervisionEvent = try container.decodeIfPresent([String: ACPValue].self, forKey: .supervisionEvent)
        self.surfaceSupport = try container.decode(
            [String: SurfaceSupportDecision].self,
            forKey: .surfaceSupport
        )
    }

    public func support(surface: String) -> SurfaceSupportDecision? {
        surfaceSupport[surface]
    }
}

public struct CrossSurfaceEvent: Decodable, Sendable {
    public let type: String
    public let envelope: [String: ACPValue]?
    public let text: String?
}

public struct SurfaceSupportDecision: Decodable, Sendable {
    public enum Status: String, Decodable, Sendable {
        case supported
        case unsupported
        case nonGoal = "non_goal"
    }

    public let status: Status
    public let assertions: [String]
    public let reason: String?
    public let ownerIssue: String?

    enum CodingKeys: String, CodingKey {
        case status
        case assertions
        case reason
        case ownerIssue = "owner_issue"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.status = try container.decode(Status.self, forKey: .status)
        self.assertions = try container.decodeIfPresent([String].self, forKey: .assertions) ?? []
        self.reason = try container.decodeIfPresent(String.self, forKey: .reason)
        self.ownerIssue = try container.decodeIfPresent(String.self, forKey: .ownerIssue)
    }
}

public enum CrossSurfaceAcceptanceSpecError: Error, Equatable {
    case specMissing
    case scenarioMissing(String)
}
