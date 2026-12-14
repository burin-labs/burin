//
//  ProviderRegistry+CatalogLoad.swift
//  BurinCore
//
//  The bundled catalog's load result is a first-class outcome. Swallowing a
//  missing or malformed file used to produce an empty registry that looked
//  healthy until the first model access trapped the process.
//

import Foundation

extension ProviderRegistry {
    /// Why the bundled provider catalog could not become a registry.
    public enum CatalogLoadError: Error, Equatable, Sendable {
        case resourceMissing
        case unreadable(String)
        case decodeFailed(String)

        public var diagnostic: String {
            switch self {
            case .resourceMissing:
                return "bundled provider-catalog.json was not in the resource bundle"
            case .unreadable(let detail):
                return "bundled provider-catalog.json could not be read: \(detail)"
            case .decodeFailed(let detail):
                return "bundled provider-catalog.json failed to decode: \(detail)"
            }
        }
    }

    static var emptyStorage: Storage {
        Storage(
            providers: [],
            aliases: [],
            variants: [],
            models: [],
            families: [],
            qcDefaults: [:]
        )
    }

    /// Load the same bundled-catalog path the shared registry uses, from
    /// supplied bytes. `nil` is a missing resource, not an empty catalog.
    static func loadCatalog(from data: Data?) -> (storage: Storage, error: CatalogLoadError?) {
        guard let data else {
            return (emptyStorage, .resourceMissing)
        }
        do {
            let catalog = try JSONDecoder().decode(HarnProviderCatalog.self, from: data)
            if catalog.providers.isEmpty && catalog.models.isEmpty {
                return (
                    emptyStorage,
                    .decodeFailed("catalog decoded but contained no providers or models")
                )
            }
            guard let json = String(data: data, encoding: .utf8) else {
                throw RefreshError.invalidEncoding
            }
            var projected = storage(from: catalog)
            projected.defaultSelectionPolicy = try HostCoreDefaults(catalogJSON: json)
            projected.hostedCredentialSets = try HostCoreDefaults.hostedCredentialSets(catalogJSON: json)
            return (projected, nil)
        } catch {
            return (emptyStorage, .decodeFailed(String(describing: error)))
        }
    }

    static func bundledCatalogLoad() -> Result<Data, CatalogLoadError> {
        guard let url = BurinCoreResources.bundle.url(
            forResource: "provider-catalog",
            withExtension: "json",
            subdirectory: "provider-catalog"
        ) else {
            return .failure(.resourceMissing)
        }
        do {
            return .success(try Data(contentsOf: url))
        } catch {
            return .failure(.unreadable(error.localizedDescription))
        }
    }

    static func loadBundledCatalog() -> (storage: Storage, error: CatalogLoadError?) {
        switch bundledCatalogLoad() {
        case .success(let data):
            return loadCatalog(from: data)
        case .failure(let error):
            return (emptyStorage, error)
        }
    }
}
