// Native projection of the Rust host core. This adapter transports observations
// and routes; HostCoreDefaults owns selection and normalization.

import Foundation

extension ProviderRegistry {
    public typealias DefaultModelSupply = HostCoreDefaults.Supply
    public typealias RouteFacts = HostCoreDefaults.RouteFacts
    public typealias RouteProbe = HostCoreDefaults.RouteProbe
    public typealias RouteReadinessState = HostCoreDefaults.RouteReadinessState

    public struct RouteReadiness: Sendable, Equatable {
        public let state: RouteReadinessState
        public let suggestion: ResolvedModel?
    }

    public enum DefaultSelectionError: Error, LocalizedError, Sendable {
        case catalogUnavailable
        case catalogChanged

        public var errorDescription: String? {
            switch self {
            case .catalogUnavailable: return "The model catalog is not ready or has no usable default."
            case .catalogChanged: return "The model catalog changed while the selection was loading."
            }
        }
    }

    /// Preserve observations verbatim. An absent provider is unknown; an empty
    /// array is a successful measurement of no installed models.
    public struct LocalModelInventory: Sendable, Equatable {
        public static let unknown = LocalModelInventory()
        private let installed: [String: [String]]

        public init(_ installed: [String: [String]] = [:]) {
            self.installed = installed
        }

        var entries: [HostCoreDefaults.InventoryEntry] {
            installed.sorted { $0.key < $1.key }.map { entry in
                HostCoreDefaults.InventoryEntry(
                    provider: entry.key,
                    inventory: .measured(modelIds: entry.value)
                )
            }
        }
    }

    /// Identifies the immutable effective catalog used by an async request.
    public var defaultSelectionIdentity: ObjectIdentifier? {
        withStorage { $0.defaultSelectionPolicy.map(ObjectIdentifier.init) }
    }

    public func defaultModel(
        for supply: DefaultModelSupply,
        localInventory: LocalModelInventory = .unknown
    ) async throws -> ResolvedModel? {
        let policy = try selectionPolicy()
        let route = try await policy.defaultModel(supply: supply, inventory: localInventory.entries)
        try requireCurrent(policy)
        return route.map(Self.projectRoute)
    }

    public func installedDefaultModel(
        provider: String,
        localInventory: LocalModelInventory
    ) async throws -> ResolvedModel? {
        let policy = try selectionPolicy()
        let route = try await policy.installedDefaultModel(provider: provider, inventory: localInventory.entries)
        try requireCurrent(policy)
        return route.map(Self.projectRoute)
    }

    /// The catalog's recommended local model whatever is installed, so a
    /// surface can name it when selection settled for another installed model.
    public func recommendedLocalModel() async throws -> ResolvedModel? {
        let policy = try selectionPolicy()
        let route = await policy.recommendedLocalModel()
        try requireCurrent(policy)
        return route.map(Self.projectRoute)
    }

    /// The catalog's own default for `provider`, never catalog order.
    public func providerDefaultModel(provider: String) async throws -> ResolvedModel? {
        let policy = try selectionPolicy()
        let route = await policy.providerDefaultModel(provider: provider)
        try requireCurrent(policy)
        return route.map(Self.projectRoute)
    }

    public func routeReadiness(facts: RouteFacts) async throws -> RouteReadiness {
        let policy = try selectionPolicy()
        let result = await policy.routeReadiness(facts: facts)
        try requireCurrent(policy)
        return RouteReadiness(state: result.state, suggestion: result.suggestion.map(Self.projectRoute))
    }

    /// `nil` means unread inventory rather than an observed absence.
    public func contains(
        provider: String, modelID: String, localInventory: LocalModelInventory
    ) async throws -> Bool? {
        let policy = try selectionPolicy()
        let membership = try await policy.contains(
            provider: provider, modelID: modelID, inventory: localInventory.entries
        )
        try requireCurrent(policy)
        switch membership {
        case .unknown: return nil
        case .installed: return true
        case .absent: return false
        }
    }

    private func selectionPolicy() throws -> HostCoreDefaults {
        guard let policy = withStorage({ $0.defaultSelectionPolicy }) else {
            throw DefaultSelectionError.catalogUnavailable
        }
        return policy
    }

    private func requireCurrent(_ policy: HostCoreDefaults) throws {
        guard withStorage({ $0.defaultSelectionPolicy === policy }) else {
            throw DefaultSelectionError.catalogChanged
        }
    }

    private static func projectRoute(_ route: HostCoreDefaults.Route) -> ResolvedModel {
        ResolvedModel(modelID: route.modelId, provider: route.provider, alias: route.alias, toolFormat: route.toolFormat)
    }
}
