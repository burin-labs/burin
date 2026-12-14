import BurinHostCoreBindings

/// Serializes cold-path native calls to one immutable Rust catalog.
/// Rust owns catalog validation, selection and inventory normalization.
public actor HostCoreDefaults {
    public typealias Supply = BurinHostCoreBindings.DefaultModelSupply
    public typealias InventoryEntry = BurinHostCoreBindings.ProviderInventoryEntry
    public typealias InventoryObservation = BurinHostCoreBindings.ProviderInventory
    public typealias Route = BurinHostCoreBindings.ModelRoute
    public typealias Membership = BurinHostCoreBindings.ModelMembership
    public typealias RouteFacts = BurinHostCoreBindings.RouteFacts
    public typealias RouteProbe = BurinHostCoreBindings.RouteProbe
    public typealias RouteReadinessState = BurinHostCoreBindings.RouteReadinessState
    public typealias RouteReadiness = BurinHostCoreBindings.RouteReadiness

    public static func suggestedModelDisclosure(provider: String) -> String {
        BurinHostCoreBindings.suggestedModelDisclosure(provider: provider)
    }

    public static func automaticRoutingDisclosure() -> String {
        BurinHostCoreBindings.automaticRoutingDisclosure()
    }

    public static func undisclosedHostedProviders(_ disclosed: [String]?, configured: [String]) -> [String] {
        BurinHostCoreBindings.undisclosedHostedProviders(disclosed: disclosed, configured: configured)
    }

    public static func addedHostedProviderNotice(_ names: [String]) -> String {
        BurinHostCoreBindings.addedHostedProviderNotice(names: names)
    }

    private let catalog: BurinHostCoreBindings.HostCoreCatalog

    public init(catalogJSON: String) throws {
        catalog = try BurinHostCoreBindings.HostCoreCatalog(catalogJson: catalogJSON)
    }

    /// Hosted provider id to every credential name that unlocks it, the rule
    /// the terminal app's first-run check uses too.
    public static func hostedCredentialSets(catalogJSON: String) throws -> [String: [String]] {
        let catalog = try BurinHostCoreBindings.HostCoreCatalog(catalogJson: catalogJSON)
        return Dictionary(
            catalog.hostedCredentialSets().map { ($0.provider, $0.names) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public func defaultModel(supply: Supply, inventory: [InventoryEntry]) throws -> Route? {
        try catalog.selectDefaultModel(supply: supply, inventory: inventory)
    }

    public func recommendedLocalModel() -> Route? {
        catalog.recommendedLocalModel()
    }

    public func routeReadiness(facts: RouteFacts) -> RouteReadiness {
        catalog.routeReadiness(facts: facts)
    }

    public func providerDefaultModel(provider: String) -> Route? {
        catalog.providerDefaultModel(provider: provider)
    }

    public func installedDefaultModel(provider: String, inventory: [InventoryEntry]) throws -> Route? {
        try catalog.installedDefaultModel(provider: provider, inventory: inventory)
    }

    public func contains(provider: String, modelID: String, inventory: [InventoryEntry]) throws -> Membership {
        try catalog.contains(provider: provider, modelId: modelID, inventory: inventory)
    }
}
