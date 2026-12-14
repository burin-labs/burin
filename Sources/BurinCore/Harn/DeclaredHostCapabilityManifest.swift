//
//  DeclaredHostCapabilityManifest.swift
//  BurinCore
//
//  The bundled host-capability declaration is a first-class load result.
//  Collapsing a missing, unreadable, empty, or undecodable file into `[:]`
//  made attach's "every declared capability is bound" precondition pass
//  vacuously — the exact failure the guard exists to catch.
//

import Foundation

enum DeclaredHostCapabilityManifest {
    struct Contract {
        let operations: [String: [String]]
        let optionalOperations: Set<String>
    }

    private struct Requirement: Decodable {
        let optional: Bool?
    }

    private struct Metadata: Decodable { let operations: [String: Requirement] }

    private enum Capability: Decodable {
        case names([String])
        case metadata([String: Requirement])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let names = try? container.decode([String].self) {
                self = .names(names)
            } else {
                self = .metadata(try container.decode(Metadata.self).operations)
            }
        }
    }
    enum LoadError: Error, Equatable, Sendable {
        case resourceMissing
        case unreadable(String)
        case decodeFailed(String)
        case emptyDeclaration

        var diagnostic: String {
            switch self {
            case .resourceMissing:
                return "bundled harn-static-check-capabilities.json was not in the resource bundle"
            case .unreadable(let detail):
                return "bundled harn-static-check-capabilities.json could not be read: \(detail)"
            case .decodeFailed(let detail):
                return "bundled harn-static-check-capabilities.json failed to decode: \(detail)"
            case .emptyDeclaration:
                return "bundled harn-static-check-capabilities.json declared no host capabilities"
            }
        }

        /// Token that makes `missingDeclaredHostCapabilities()` non-empty so
        /// attach cannot treat a load failure as "nothing was declared".
        var missingCapabilitySentinel: String {
            "declared-manifest-unavailable: \(diagnostic)"
        }
    }

    static func bundledURL(
        in bundle: Bundle = BurinCoreResources.bundle
    ) -> URL? {
        bundle.url(forResource: "harn-static-check-capabilities", withExtension: "json")
    }

    static func load(
        url: URL? = bundledURL()
    ) -> Result<[String: [String]], LoadError> {
        loadContract(url: url).map(\.operations)
    }

    static func loadContract(
        url: URL? = bundledURL()
    ) -> Result<Contract, LoadError> {
        guard let url else {
            return .failure(.resourceMissing)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .failure(.unreadable(error.localizedDescription))
        }
        let manifest: [String: Capability]
        do {
            manifest = try JSONDecoder().decode([String: Capability].self, from: data)
        } catch {
            return .failure(.decodeFailed(String(describing: error)))
        }
        if manifest.isEmpty {
            return .failure(.emptyDeclaration)
        }
        var operations: [String: [String]] = [:]
        var optionalOperations: Set<String> = []
        for (namespace, capability) in manifest {
            switch capability {
            case .names(let names): operations[namespace] = names
            case .metadata(let metadata):
                operations[namespace] = metadata.keys.sorted()
                for (operation, requirement) in metadata where requirement.optional == true {
                    optionalOperations.insert("\(namespace).\(operation)")
                }
            }
        }
        guard operations.values.contains(where: { !$0.isEmpty }) else {
            return .failure(.emptyDeclaration)
        }
        return .success(Contract(operations: operations, optionalOperations: optionalOperations))
    }
}
