//
//  PackageIndex.swift
//  burin
//
//  Reads the `harn-package-index` — the git-pinned TOML registry that backs
//  extension discovery (GitHub Pages today; gateway redirect later). The
//  marketplace browse surface lists these entries and cross-references the
//  ExtensionRegistry for installed-state.
//

import Foundation
import TOMLDecoder

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Default registry URL — mirrors harn's `DEFAULT_PACKAGE_REGISTRY_URL`.
public let defaultPackageRegistryURL =
    "https://packages.harnlang.com/harn-package-index.toml"

public struct PackageIndex: Codable, Sendable, Equatable {
    public let version: Int
    public let package: [PackageIndexEntry]

    public init(version: Int, package: [PackageIndexEntry]) {
        self.version = version
        self.package = package
    }

    /// Parse the index from TOML text.
    public static func parse(toml: String) throws -> PackageIndex {
        try TOMLDecoder().decode(PackageIndex.self, from: toml)
    }

    /// Fetch + parse the index over HTTP. Networked; not exercised in unit tests.
    public static func fetch(
        from urlString: String = defaultPackageRegistryURL,
        session: URLSession = .shared
    ) async throws -> PackageIndex {
        guard let url = URL(string: urlString) else {
            throw PackageIndexError.invalidURL(urlString)
        }
        let (data, _) = try await session.data(from: url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw PackageIndexError.notUTF8
        }
        return try parse(toml: text)
    }
}

public enum PackageIndexError: Error, Equatable {
    case invalidURL(String)
    case notUTF8
}

public struct PackageIndexEntry: Codable, Sendable, Equatable, Identifiable {
    public let name: String
    public let description: String?
    public let repository: String?
    public let license: String?
    public let harn: String?
    public let exports: [String]?
    public let docsURL: String?
    public let provenance: String?
    public let connectorContract: String?
    public let version: [PackageIndexVersion]?

    public var id: String { name }

    /// Newest declared version string, if any (last entry wins — the index
    /// appends chronologically).
    public var latestVersion: String? { version?.last?.version }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case name, description, repository, license, harn, exports, provenance, version, docsURL,
            connectorContract
    }

    public init(
        name: String,
        description: String? = nil,
        repository: String? = nil,
        license: String? = nil,
        harn: String? = nil,
        exports: [String]? = nil,
        docsURL: String? = nil,
        provenance: String? = nil,
        connectorContract: String? = nil,
        version: [PackageIndexVersion]? = nil
    ) {
        self.name = name
        self.description = description
        self.repository = repository
        self.license = license
        self.harn = harn
        self.exports = exports
        self.docsURL = docsURL
        self.provenance = provenance
        self.connectorContract = connectorContract
        self.version = version
    }
}

public struct PackageIndexVersion: Codable, Sendable, Equatable {
    public let version: String
    public let git: String?
    public let rev: String?
    public let package: String?
    public let provenance: String?

    public init(
        version: String, git: String? = nil, rev: String? = nil,
        package: String? = nil, provenance: String? = nil
    ) {
        self.version = version
        self.git = git
        self.rev = rev
        self.package = package
        self.provenance = provenance
    }
}
