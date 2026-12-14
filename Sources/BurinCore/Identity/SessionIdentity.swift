import BurinHostCoreBindings

/// Native projection of the shared session identity derivation.
public struct SessionIdentity: Equatable, Sendable {
    public let canonical: String
    public let short: String

    public init(canonical: String) {
        self.canonical = canonical
        self.short = Self.shortID(for: canonical)
    }

    public static let shortIDLength = Int(BurinHostCoreBindings.sessionShortIdLength())

    public static func shortID(for canonical: String) -> String {
        BurinHostCoreBindings.shortSessionId(canonical: canonical)
    }
}
