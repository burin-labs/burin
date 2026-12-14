//
//  ArtifactEntry.swift
//  BurinCore
//
//  Agent-emitted rich artifact (chart / diagram / table / file reference) surfaced as a
//  first-class transcript row. Harn's artifact lifecycle (shipped
//  v0.8.54, harn#2729) streams these via the canonical ACP
//  `session/update` variant `sessionUpdate == "artifact"`. Every payload
//  field rides under `update._meta.harn` — a Harn test enforces the
//  fields never leak to the update root — so the decoder reads from there.
//
//  Cross-platform: Foundation only. No AppKit / SwiftUI / os. Renderers
//  (BurinApp GUI, Rust TUI) dispatch on `kind`; the `fallback` string is
//  a pre-degraded plain-text/ASCII form Harn supplies for surfaces that
//  cannot render the live spec.
//

import Foundation

/// The render family of an agent-emitted artifact. Unknown wire values
/// land on `.unknown(raw)` so a future Harn artifact kind degrades to its
/// `fallback` rather than being dropped.
public enum ArtifactKind: Sendable, Equatable {
    /// A Vega-Lite v5 chart spec (`application/vnd.vegalite.v5+json`).
    case vegaLite
    /// A Mermaid diagram (`text/vnd.mermaid`); spec is `{ code }`.
    case mermaid
    /// A tabular dataset (`application/vnd.harn.table+json`).
    case table
    /// A durable file/artifact reference. The spec contains metadata such
    /// as `{ uri, mime_type, name, path, size_bytes, sha256 }`; bytes stay
    /// out-of-band.
    case file
    /// Any kind this build doesn't recognize. Renderers fall back to the
    /// degraded `fallback` text.
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "vega-lite": self = .vegaLite
        case "mermaid": self = .mermaid
        case "table": self = .table
        case "file": self = .file
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .vegaLite: return "vega-lite"
        case .mermaid: return "mermaid"
        case .table: return "table"
        case .file: return "file"
        case .unknown(let raw): return raw
        }
    }
}

/// One agent-emitted artifact. Keyed by `artifactId` so a re-emit (Harn
/// may refine a chart spec mid-turn) updates in place rather than
/// stacking duplicate rows.
public struct ArtifactEntry: Identifiable, Sendable, Equatable {
    public let artifactId: String
    public var kind: ArtifactKind
    public var title: String?
    public var mimeType: String
    /// The live render spec as structured JSON. For `mermaid` this is
    /// `{ code }`; for `vega-lite` a full Vega-Lite spec; for `table` a
    /// `{ columns, rows }` shape.
    public var spec: ACPValue
    /// Harn-supplied degraded plain-text / ASCII form. Surfaces that
    /// cannot (or choose not to) render the live spec show this instead.
    public var fallback: String
    public var sizeBytes: Int?
    public var provenance: ACPValue?
    public var metadata: ACPValue?
    public let createdAt: Date

    public var id: String { artifactId }

    public init(
        artifactId: String,
        kind: ArtifactKind,
        title: String? = nil,
        mimeType: String,
        spec: ACPValue,
        fallback: String,
        sizeBytes: Int? = nil,
        provenance: ACPValue? = nil,
        metadata: ACPValue? = nil,
        createdAt: Date = Date()
    ) {
        self.artifactId = artifactId
        self.kind = kind
        self.title = title
        self.mimeType = mimeType
        self.spec = spec
        self.fallback = fallback
        self.sizeBytes = sizeBytes
        self.provenance = provenance
        self.metadata = metadata
        self.createdAt = createdAt
    }

    /// The Mermaid diagram source when this artifact is a `mermaid` kind.
    /// Harn ships the spec as `{ code: "..." }`; returns `nil` for other
    /// kinds or a malformed spec so callers fall back gracefully.
    public var mermaidCode: String? {
        guard case .mermaid = kind else { return nil }
        return spec["code"]?.stringValue
    }

    /// Canonical URI for a file artifact. Harn validates this as an
    /// explicit local/artifact/URN reference, never raw bytes or remote
    /// HTTP content.
    public var fileURI: String? {
        guard case .file = kind else { return nil }
        return Self.nonEmptyString(spec["uri"])
    }

    /// Best-effort local filesystem path for file artifacts. Prefer the
    /// explicit `path` field, then derive it from a `file://` URI.
    public var filePath: String? {
        guard case .file = kind else { return nil }
        if let path = Self.nonEmptyString(spec["path"]) {
            return path
        }
        guard let uri = fileURI,
              let url = URL(string: uri),
              url.isFileURL
        else {
            return nil
        }
        return url.path
    }

    /// Best-effort display name for file artifacts.
    public var fileName: String? {
        guard case .file = kind else { return nil }
        if let name = Self.nonEmptyString(spec["name"]) {
            return name
        }
        if let path = filePath {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        if let uri = fileURI {
            return URL(string: uri)?.lastPathComponent
        }
        return nil
    }

    public var fileDescription: String? {
        guard case .file = kind else { return nil }
        return Self.nonEmptyString(spec["description"])
    }

    public var fileSHA256: String? {
        guard case .file = kind else { return nil }
        return Self.nonEmptyString(spec["sha256"])
    }

    public var fileSizeBytes: Int? {
        guard case .file = kind else { return nil }
        return spec["size_bytes"]?.intValue ?? sizeBytes
    }

    /// Product presentation of an artifact admitted by Harn's generated
    /// contract. The optional kind still determines whether it can be shown.
    public init?(payload: HarnACPArtifactUpdateMetaHarn) {
        guard let kindRaw = payload.kind?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            return nil
        }
        self.init(
            artifactId: payload.artifactId,
            kind: ArtifactKind(rawValue: kindRaw),
            title: payload.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            mimeType: payload.mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? Self.defaultMimeType(forKind: kindRaw),
            spec: payload.spec,
            fallback: payload.fallback ?? "",
            sizeBytes: payload.sizeBytes,
            provenance: payload.provenance,
            metadata: payload.metadata
        )
    }

    private static func nonEmptyString(_ value: ACPValue?) -> String? {
        guard let raw = value?.stringValue else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Best-effort MIME default keyed off the artifact kind, used only
    /// when Harn omits `mimeType` (older binaries). Matches the canonical
    /// MIME the runtime stamps for each kind.
    private static func defaultMimeType(forKind kind: String) -> String {
        switch kind {
        case "vega-lite": return "application/vnd.vegalite.v5+json"
        case "mermaid": return "text/vnd.mermaid"
        case "table": return "application/vnd.harn.table+json"
        case "file": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }
}
