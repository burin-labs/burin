import Foundation

/// A project's architecture as Burin's atlas pipeline wrote it to
/// `.burin/architecture/atlas.json` (schema `burin.atlas.v1`). Harn is the
/// only writer; this type only reads it.
public struct Atlas: Codable, Sendable, Equatable {
    public static let schema = "burin.atlas.v1"

    public var schema: String
    public var generatedAt: Date?
    public var source: AtlasSource?
    public var project: AtlasProject
    public var layers: [AtlasLayer]
    public var nodes: [AtlasNode]
    public var edges: [AtlasEdge]

    private enum CodingKeys: String, CodingKey {
        case schema, generatedAt = "generated_at", source, project, layers, nodes, edges
    }

    public init(schema: String = Atlas.schema, generatedAt: Date? = nil, source: AtlasSource? = nil, project: AtlasProject, layers: [AtlasLayer] = [], nodes: [AtlasNode], edges: [AtlasEdge]) {
        self.schema = schema
        self.generatedAt = generatedAt
        self.source = source
        self.project = project
        self.layers = layers
        self.nodes = nodes
        self.edges = edges
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        generatedAt = try container.decodeIfPresent(String.self, forKey: .generatedAt).flatMap(ISO8601DateFormatter().date(from:))
        source = try container.decodeIfPresent(AtlasSource.self, forKey: .source)
        project = try container.decode(AtlasProject.self, forKey: .project)
        layers = try container.decodeIfPresent([AtlasLayer].self, forKey: .layers) ?? []
        nodes = try container.decode([AtlasNode].self, forKey: .nodes)
        edges = try container.decodeIfPresent([AtlasEdge].self, forKey: .edges) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encodeIfPresent(generatedAt.map { ISO8601DateFormatter().string(from: $0) }, forKey: .generatedAt)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encode(project, forKey: .project)
        try container.encode(layers, forKey: .layers)
        try container.encode(nodes, forKey: .nodes)
        try container.encode(edges, forKey: .edges)
    }

    /// Decodes the pipeline's file. Throws on another schema version, so a
    /// stale reader refuses a newer atlas instead of misreading it.
    public static func decode(_ data: Data) throws -> Atlas {
        let atlas = try JSONDecoder().decode(Atlas.self, from: data)
        guard atlas.schema == Atlas.schema else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "unsupported atlas schema \(atlas.schema)"))
        }
        return atlas
    }
}

/// Which code the atlas was built from.
public struct AtlasSource: Codable, Sendable, Equatable {
    public var head: String?
    public var indexSeq: Int?
    private enum CodingKeys: String, CodingKey { case head, indexSeq = "index_seq" }
    public init(head: String?, indexSeq: Int?) { self.head = head; self.indexSeq = indexSeq }
}

public struct AtlasProject: Codable, Sendable, Equatable {
    public var name: String
    public init(name: String) { self.name = name }
}

/// A category the pipeline inferred, such as "Agent runtime" or "Native UI".
public struct AtlasLayer: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var summary: String?
    public init(id: String, label: String, summary: String? = nil) {
        self.id = id
        self.label = label
        self.summary = summary
    }
}

public struct AtlasNode: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// A folder that contains other nodes.
        case group
        /// A unit the import graph resolves to: a package, target, or folder.
        case module
    }
    /// The node's path from the project root ("." for the root).
    public var id: String
    public var parent: String?
    public var kind: Kind
    public var label: String
    public var files: Int
    public var languages: [String]
    /// What the folder does, written by the enrichment model. Inferred, not derived.
    public var summary: String?
    /// The code changed since the summary was written.
    public var summaryStale: Bool
    public var layer: String?

    private enum CodingKeys: String, CodingKey {
        case id, parent, kind, label, files, languages, summary, summaryStale = "summary_stale", layer
    }

    public init(id: String, parent: String?, kind: Kind, label: String, files: Int, languages: [String], summary: String? = nil, summaryStale: Bool = false, layer: String? = nil) {
        self.id = id
        self.parent = parent
        self.kind = kind
        self.label = label
        self.files = files
        self.languages = languages
        self.summary = summary
        self.summaryStale = summaryStale
        self.layer = layer
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        parent = try container.decodeIfPresent(String.self, forKey: .parent)
        kind = try container.decode(Kind.self, forKey: .kind)
        label = try container.decode(String.self, forKey: .label)
        files = try container.decodeIfPresent(Int.self, forKey: .files) ?? 0
        languages = try container.decodeIfPresent([String].self, forKey: .languages) ?? []
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        summaryStale = try container.decodeIfPresent(Bool.self, forKey: .summaryStale) ?? false
        layer = try container.decodeIfPresent(String.self, forKey: .layer)
    }
}

public struct AtlasEdge: Codable, Sendable, Equatable, Hashable {
    public var from: String
    public var to: String
    /// How many import statements the edge stands for.
    public var weight: Int
    public var kind: String

    public init(from: String, to: String, weight: Int, kind: String = "imports") {
        self.from = from
        self.to = to
        self.weight = weight
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey { case from, to, weight, kind }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        from = try container.decode(String.self, forKey: .from)
        to = try container.decode(String.self, forKey: .to)
        weight = try container.decodeIfPresent(Int.self, forKey: .weight) ?? 1
        kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "imports"
    }
}

/// The IDE's answer to `request_atlas` for the selected project.
public struct AtlasSnapshot: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case ready
        /// The atlas is being built; another snapshot follows.
        case building
        /// No atlas for this project; `detail` says why.
        case unavailable
    }
    public var projectID: String?
    public var state: State
    public var detail: String?
    public var atlas: Atlas?

    private enum CodingKeys: String, CodingKey { case projectID = "project_id", state, detail, atlas }

    public init(projectID: String?, state: State, detail: String? = nil, atlas: Atlas? = nil) {
        self.projectID = projectID
        self.state = state
        self.detail = detail
        self.atlas = atlas
    }
}

public struct AtlasRequest: Codable, Sendable, Equatable {
    /// Ask the IDE to rebuild even when its cached atlas looks current.
    public var refresh: Bool
    public init(refresh: Bool = false) { self.refresh = refresh }
}

/// A project open in a Burin Code window on the Mac.
public struct ProjectSummary: Codable, Sendable, Equatable, Identifiable {
    /// The project's folder path on the Mac; stable while the window is open.
    public var id: String
    public var name: String
    public var isBusy: Bool

    private enum CodingKeys: String, CodingKey { case id, name, isBusy = "is_busy" }

    public init(id: String, name: String, isBusy: Bool) {
        self.id = id
        self.name = name
        self.isBusy = isBusy
    }
}

public struct ProjectList: Codable, Sendable, Equatable {
    public var projects: [ProjectSummary]
    /// The project the companion follows now.
    public var selectedID: String?

    private enum CodingKeys: String, CodingKey { case projects, selectedID = "selected_id" }

    public init(projects: [ProjectSummary], selectedID: String?) {
        self.projects = projects
        self.selectedID = selectedID
    }
}

public struct ProjectSelection: Codable, Sendable, Equatable {
    public var projectID: String
    private enum CodingKeys: String, CodingKey { case projectID = "project_id" }
    public init(projectID: String) { self.projectID = projectID }
}
