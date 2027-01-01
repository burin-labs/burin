/// Whether read-only `gh` commands may use the person's GitHub login. Burin's
/// program asks, saves the first answer and applies it; Settings changes it.
public struct GitHubCliLoginSettings: Codable {
    enum Decision: String, Codable { case allowed, declined }
    var decision: Decision?

    public static var isAllowed: Bool {
        let saved = try? BurinConfigFile.read(path: file, keyPath: ["githubCliLogin"], defaultValue: Self())
        return saved?.decision == .allowed
    }

    public static func save(allowed: Bool) throws {
        _ = try BurinConfigFile.update(path: file, keyPath: ["githubCliLogin"], defaultValue: Self()) {
            $0.decision = allowed ? .allowed : .declined
        }
    }

    private static var file: String { BurinPlatformPaths.burinFile("config.json") }
}
