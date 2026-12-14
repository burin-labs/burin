//
//  Contribution.swift
//  burin
//
//  The unified extension contribution model. An extension is a signed Harn
//  `.harnpack`; its `[[contributes]]` block + package identity ride in the
//  bundle metadata and surface in the harn workflow-preview JSON. Burin decodes
//  them here into a generic `Contribution` envelope (a namespaced `kind` plus a
//  host-interpreted `config`) and per-kind typed views. This replaces the
//  legacy `extension.json` / `CapabilityDeclaration` model — see
//  docs/EXTENSIONS.md.
//

import Foundation

// MARK: - Host-owned contribution kind vocabulary

/// Namespaced contribution kinds Burin's host layer interprets. Harn carries
/// `kind` as an opaque namespaced string and never enumerates these, so adding
/// a kind here needs no Harn release.
public enum ContributionKind {
    public static let language = "editor.language"
    public static let preview = "editor.preview"
    public static let command = "editor.command"
    public static let slashCommand = "editor.slashCommand"
    public static let theme = "editor.theme"
    public static let buildProfile = "build.profile"
    public static let diagnosticsProvider = "diagnostics.provider"
    public static let formatter = "editor.formatter"
    public static let skill = "harn.skill"
    public static let canon = "harn.canon"
    public static let workflow = "harn.workflow"
}

// MARK: - Contribution

/// A single host-surface contribution, mirroring the Harn `ContributionEntry`.
/// `config` captures the kind-specific keys the host interprets per `kind`.
public struct Contribution: Sendable, Equatable, Identifiable {
    /// Host-owned, dot-namespaced kind (e.g. `editor.language`).
    public let kind: String
    /// Stable id, unique within the owning extension.
    public let id: String
    public let title: String?
    /// Activation predicate (a glob, a languageId, or a host expression).
    /// Absent means always available. (`when` in the manifest.)
    public let activation: String?
    /// Capability scopes this contribution exercises — a subset of the
    /// package's declared permissions (Harn enforces the subset relation).
    public let scopes: [String]
    /// Support/parity matrix (e.g. `macos`, `linux`, `ide`, `tui`). Empty = all.
    public let platforms: [String]
    /// Kind-specific, host-interpreted payload.
    public let config: [String: JSONValue]

    public init(
        kind: String,
        id: String,
        title: String? = nil,
        activation: String? = nil,
        scopes: [String] = [],
        platforms: [String] = [],
        config: [String: JSONValue] = [:]
    ) {
        self.kind = kind
        self.id = id
        self.title = title
        self.activation = activation
        self.scopes = scopes
        self.platforms = platforms
        self.config = config
    }

    private static let reservedKeys: Set<String> = [
        "kind", "id", "title", "when", "scopes", "platforms"
    ]

    /// Decode from a single `JSONValue` object as emitted in the bundle
    /// metadata's `contributes` array. Returns nil when the envelope is
    /// malformed (missing `kind`/`id`); unknown keys flow into `config`.
    public init?(json: JSONValue) {
        guard case let .object(object) = json,
            let kind = object["kind"]?.stringValue,
            let id = object["id"]?.stringValue
        else {
            return nil
        }
        self.kind = kind
        self.id = id
        self.title = object["title"]?.stringValue
        self.activation = object["when"]?.stringValue
        self.scopes = object["scopes"]?.stringArray ?? []
        self.platforms = object["platforms"]?.stringArray ?? []
        var config = object
        for key in Self.reservedKeys {
            config.removeValue(forKey: key)
        }
        self.config = config
    }

    /// Whether this contribution targets the given surface/platform token.
    /// An empty platform list means "all surfaces".
    public func appliesTo(platform token: String) -> Bool {
        platforms.isEmpty || platforms.contains(token)
    }
}

// MARK: - Typed contribution views

/// A command contribution (`editor.command`) resolved against its owning
/// extension. `handler` is a pack-relative `.harn` module the host runs;
/// `extensionId` scopes the permission check.
public struct ContributionCommand: Identifiable, Sendable, Equatable {
    public let id: String
    public let extensionId: String
    public let title: String
    public let keybinding: String?
    public let handler: String?
    public let basePath: String

    public init(extensionId: String, basePath: String, contribution: Contribution) {
        self.id = "\(extensionId).\(contribution.id)"
        self.extensionId = extensionId
        self.title = contribution.title ?? contribution.id
        self.keybinding = contribution.config["keybinding"]?.stringValue
        self.handler = contribution.config["handler"]?.stringValue
        self.basePath = basePath
    }
}

// MARK: - Extension identity

/// Publisher-facing identity + declared permission set for an installed
/// extension, decoded from the bundle metadata's `extension` object.
public struct ExtensionIdentity: Sendable, Equatable {
    public let name: String
    public let version: String?
    public let publisher: String?
    public let contact: String?
    public let created: String?
    public let description: String?
    public let license: String?
    /// Full requested-scope set, enumerable for install-time consent.
    public let permissions: [String]
    public let hostRequirements: [String]

    public init(
        name: String,
        version: String? = nil,
        publisher: String? = nil,
        contact: String? = nil,
        created: String? = nil,
        description: String? = nil,
        license: String? = nil,
        permissions: [String] = [],
        hostRequirements: [String] = []
    ) {
        self.name = name
        self.version = version
        self.publisher = publisher
        self.contact = contact
        self.created = created
        self.description = description
        self.license = license
        self.permissions = permissions
        self.hostRequirements = hostRequirements
    }

    public init?(json: JSONValue) {
        guard case let .object(object) = json,
            let name = object["name"]?.stringValue
        else {
            return nil
        }
        self.name = name
        self.version = object["version"]?.stringValue
        self.publisher = object["publisher"]?.stringValue
        self.contact = object["contact"]?.stringValue
        self.created = object["created"]?.stringValue
        self.description = object["description"]?.stringValue
        self.license = object["license"]?.stringValue
        self.permissions = object["permissions"]?.stringArray ?? []
        self.hostRequirements = object["host_requirements"]?.stringArray ?? []
    }
}
