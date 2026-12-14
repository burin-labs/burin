import Foundation

public enum DashboardWidgetSource: Codable, Equatable, Sendable {
    case inlineHTML(String)
    case bundle(entry: String)

    private enum Kind: String, Codable {
        case inlineHTML = "inline_html"
        case bundle
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case html
        case entry
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .inlineHTML:
            self = .inlineHTML(try container.decode(String.self, forKey: .html))
        case .bundle:
            self = .bundle(entry: try container.decode(String.self, forKey: .entry))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .inlineHTML(let html):
            try container.encode(Kind.inlineHTML, forKey: .kind)
            try container.encode(html, forKey: .html)
        case .bundle(let entry):
            try container.encode(Kind.bundle, forKey: .kind)
            try container.encode(entry, forKey: .entry)
        }
    }
}

public enum DashboardWidgetAssetKind: String, Codable, Sendable {
    case html
    case javascript
    case css
    case image
    case font
    case json
    case other
}

public struct DashboardWidgetAsset: Codable, Equatable, Sendable {
    public let path: String
    public let kind: DashboardWidgetAssetKind
    public let integrity: String?

    public init(path: String, kind: DashboardWidgetAssetKind, integrity: String? = nil) {
        self.path = path
        self.kind = kind
        self.integrity = integrity
    }
}

public enum DashboardWidgetCapability: String, Codable, Sendable, CaseIterable {
    case hostBridge = "host_bridge"
    case persistedState = "persisted_state"
    case clipboardWrite = "clipboard_write"
}

public struct DashboardWidgetNetworkPolicy: Codable, Equatable, Sendable {
    public let allowedHosts: [String]
    public let allowDataURIs: Bool
    public let allowBlobURIs: Bool

    public static let denyAll = DashboardWidgetNetworkPolicy(
        allowedHosts: [],
        allowDataURIs: false,
        allowBlobURIs: false
    )

    public init(allowedHosts: [String], allowDataURIs: Bool = false, allowBlobURIs: Bool = false) {
        self.allowedHosts = allowedHosts
        self.allowDataURIs = allowDataURIs
        self.allowBlobURIs = allowBlobURIs
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case allowedHosts, allowDataURIs, allowBlobURIs }
}

public struct DashboardWidgetHostAction: Codable, Equatable, Sendable {
    public let name: String
    public let summary: String
    public let argumentSchema: JSONValue?
    public let resultSchema: JSONValue?

    public init(
        name: String,
        summary: String,
        argumentSchema: JSONValue? = nil,
        resultSchema: JSONValue? = nil
    ) {
        self.name = name
        self.summary = summary
        self.argumentSchema = argumentSchema
        self.resultSchema = resultSchema
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case name, summary, argumentSchema, resultSchema }
}

public struct DashboardWidgetFallback: Codable, Equatable, Sendable {
    public let plainText: String
    public let markdown: String?
    public let structured: JSONValue?

    public init(plainText: String, markdown: String? = nil, structured: JSONValue? = nil) {
        self.plainText = plainText
        self.markdown = markdown
        self.structured = structured
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case plainText, markdown, structured }
}

public struct DashboardWidgetManifest: Codable, Equatable, Sendable {
    public static let schemaIdentifier = "burin.home.widget"
    public static let supportedSchemaVersion = 1

    public static let widgetIDPattern = #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$"#
    public static let actionNamePattern = #"^[a-z][a-z0-9_.]{0,63}$"#
    public static let hostPattern = #"^[A-Za-z0-9.-]{1,253}$"#

    public var schema: String
    public var schemaVersion: Int

    public let widgetID: String
    public let version: String
    public let title: String
    public let summary: String
    public let fallback: DashboardWidgetFallback
    public let provenance: DashboardProvenance
    public let createdAt: Date
    public let source: DashboardWidgetSource
    public let assets: [DashboardWidgetAsset]
    public let capabilities: [DashboardWidgetCapability]
    public let networkPolicy: DashboardWidgetNetworkPolicy
    public let hostActions: [DashboardWidgetHostAction]
    public let contentHash: String

    public init(
        widgetID: String,
        version: String,
        title: String,
        summary: String,
        fallback: DashboardWidgetFallback,
        provenance: DashboardProvenance,
        createdAt: Date,
        source: DashboardWidgetSource,
        assets: [DashboardWidgetAsset] = [],
        capabilities: [DashboardWidgetCapability] = [],
        networkPolicy: DashboardWidgetNetworkPolicy = .denyAll,
        hostActions: [DashboardWidgetHostAction] = [],
        contentHash: String,
        schema: String = DashboardWidgetManifest.schemaIdentifier,
        schemaVersion: Int = DashboardWidgetManifest.supportedSchemaVersion
    ) {
        self.schema = schema
        self.schemaVersion = schemaVersion
        self.widgetID = widgetID
        self.version = version
        self.title = title
        self.summary = summary
        self.fallback = fallback
        self.provenance = provenance
        self.createdAt = createdAt
        self.source = source
        self.assets = assets
        self.capabilities = capabilities
        self.networkPolicy = networkPolicy
        self.hostActions = hostActions
        self.contentHash = contentHash
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, schemaVersion, widgetID, version, title, summary, fallback, provenance, createdAt,
            source, assets, capabilities, networkPolicy, hostActions, contentHash
    }
}
