import Foundation

/// Whether read-only `gh` commands may use the person's GitHub login. Burin's
/// program asks, saves the first answer and applies it; Settings changes it.
public struct GitHubCliLoginSettings: Codable, Equatable, Sendable {
    public enum Decision: String, Codable, Sendable {
        case allowed
        case declined
    }

    public var decision: Decision?

    public init(decision: Decision? = nil) {
        self.decision = decision
    }

    public static func load(path: String = BurinPlatformPaths.burinFile("config.json")) -> Self {
        (try? BurinConfigFile.read(path: path, keyPath: ["githubCliLogin"], defaultValue: Self())) ?? Self()
    }

    @discardableResult
    public static func save(
        _ decision: Decision, path: String = BurinPlatformPaths.burinFile("config.json")
    ) throws -> Self {
        try BurinConfigFile.update(path: path, keyPath: ["githubCliLogin"], defaultValue: Self()) {
            $0.decision = decision
        }
    }
}
