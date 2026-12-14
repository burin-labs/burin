import Foundation

/// A drawing to turn into a working prototype: the agent reads the pages as a
/// UI wireframe with behavioral notes and writes one self-contained HTML file
/// at `path`. A revision carries the prototype it changes; its pages show the
/// person's corrections drawn over that prototype.
public struct PrototypeRequest: Codable, Sendable, Equatable {
    public static let mediaType = "application/vnd.burin.prototype-request+json"
    /// Where the IDE looks for prototypes, relative to the project root.
    public static let directory = ".burin/prototypes"

    /// The file the agent writes, `<directory>/<prototypeID>.html`.
    public var prototypeID: String
    /// Set on a revision; the agent edits that prototype in place.
    public var previousPrototypeID: String?
    public var pages: [SketchPage]

    /// A new prototype gets a fresh id; a revision keeps the one it changes,
    /// so the device sees the same prototype update.
    public init(pages: [SketchPage], previousPrototypeID: String? = nil) {
        self.prototypeID = previousPrototypeID ?? UUID().uuidString.lowercased()
        self.previousPrototypeID = previousPrototypeID
        self.pages = pages
    }

    private enum CodingKeys: String, CodingKey {
        case prototypeID = "prototype_id", previousPrototypeID = "previous_prototype_id", pages
    }

    /// The id becomes a file name the agent is told to write, so a request
    /// whose id could name any other path is refused on decode.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        prototypeID = try container.decode(String.self, forKey: .prototypeID)
        previousPrototypeID = try container.decodeIfPresent(String.self, forKey: .previousPrototypeID)
        pages = try container.decode([SketchPage].self, forKey: .pages)
        for id in [prototypeID] + [previousPrototypeID].compactMap({ $0 }) where !Self.isValidID(id) {
            throw DecodingError.dataCorruptedError(forKey: .prototypeID, in: container, debugDescription: "prototype id must be letters, digits, and dashes")
        }
    }

    /// One plain file name: letters, digits, and dashes, at most 64.
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
    }

    public var path: String { "\(Self.directory)/\(prototypeID).html" }

    public var summary: String {
        let pageText = "\(pages.count) page\(pages.count == 1 ? "" : "s")"
        return previousPrototypeID == nil ? "✨ Make it real · \(pageText)" : "✨ Revise prototype · \(pageText)"
    }

    var manifest: PrototypeManifest {
        PrototypeManifest(
            prototypeID: prototypeID,
            previousPrototypeID: previousPrototypeID,
            path: path,
            pages: Sketch(pages: pages).manifest.pages
        )
    }
}

/// A prototype request as the agent reads it: where to write, and every page
/// without its render.
struct PrototypeManifest: Encodable {
    var prototypeID: String
    var previousPrototypeID: String?
    var path: String
    var pages: [SketchManifestPage]

    private enum CodingKeys: String, CodingKey {
        case prototypeID = "prototype_id", previousPrototypeID = "previous_prototype_id", path, pages
    }
}

/// One prototype the agent wrote, as the IDE read it from the project.
public struct PrototypeArtifact: Codable, Sendable, Equatable, Identifiable {
    /// Largest prototype the IDE sends. A self-contained page is far smaller.
    public static let maxBytes = 2 * 1024 * 1024
    /// What the device enforces on top of the page's own rules: inline style
    /// and script only, data images, and no network of any kind.
    public static let contentSecurityPolicy =
        "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; connect-src 'none'"

    /// The project the prototype belongs to; ids repeat across projects.
    public var projectID: String?
    public var id: String
    public var title: String
    public var html: String
    public var updatedAt: Date

    public init(projectID: String?, id: String, title: String, html: String, updatedAt: Date) {
        self.projectID = projectID
        self.id = id
        self.title = title
        self.html = html
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey { case projectID = "project_id", id, title, html, updatedAt }

    /// The prototype's `<title>`, or a plain fallback.
    public static func title(fromHTML html: String) -> String {
        guard let range = html.range(of: "<title[^>]*>([^<]*)</title>", options: [.regularExpression, .caseInsensitive]) else {
            return "Prototype"
        }
        let element = String(html[range])
        let start = element.firstIndex(of: ">").map { element.index(after: $0) } ?? element.startIndex
        let end = element.range(of: "</", options: .backwards)?.lowerBound ?? element.endIndex
        let text = element[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Prototype" : String(text.prefix(80))
    }

    /// The page with `contentSecurityPolicy` as the very first thing the
    /// parser reads after the doctype. Placing it first, rather than inside
    /// the page's own `<head>`, means no markup before it (a comment, a
    /// script) can hide it or run ahead of it. A policy the page sets itself
    /// still applies; browsers enforce every policy, so it can only tighten.
    public var lockedDownHTML: String {
        let meta = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(Self.contentSecurityPolicy)\">"
        let trimmed = html.drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        if let doctype = trimmed.range(of: "^<!doctype[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            return String(trimmed[..<doctype.upperBound]) + meta + String(trimmed[doctype.upperBound...])
        }
        return meta + trimmed
    }
}

/// The prototypes in the followed project, newest first. The device drops
/// any it holds that are not listed.
public struct PrototypeList: Codable, Sendable, Equatable {
    public var projectID: String?
    public var prototypes: [PrototypeSummary]

    public init(projectID: String?, prototypes: [PrototypeSummary]) {
        self.projectID = projectID
        self.prototypes = prototypes
    }

    private enum CodingKeys: String, CodingKey { case projectID = "project_id", prototypes }
}

public struct PrototypeSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var updatedAt: Date

    public init(id: String, title: String, updatedAt: Date) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
    }
}
