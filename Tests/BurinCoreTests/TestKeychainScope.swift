import Foundation

/// Service prefix for the opt-in real-Keychain lane.
///
/// One owner for the shape so a new test cannot invent its own prefix and
/// escape the teardown contract. Every item written under this prefix is
/// deletable by `HarnSecretProvider.deleteAllCreatedItems()`, which the lane's
/// helpers call on both the success and failure paths.
enum TestKeychainScope {
    /// Shared root. Anything under it is test residue by definition, never a
    /// real credential, which is what made an earlier keychain backlog safe to
    /// identify after the fact.
    static let servicePrefixRoot = "com.burin-labs.burin-code.harn.tests."

    static func servicePrefix() -> String {
        "\(servicePrefixRoot)\(UUID().uuidString)."
    }
}
