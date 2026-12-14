import Foundation

/// Desktop file-tree caption generation preferences in the shared config file.
/// Repository-authored captions remain available when generation is off.
public struct FileBlurbSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var model: String
    public var dailySpendCapUSD: Double
    public var maxPathsPerPass: Int
    public var rescanIntervalSeconds: Int

    public init(
        enabled: Bool = false,
        model: String = "auto",
        dailySpendCapUSD: Double = 0.25,
        maxPathsPerPass: Int = 16,
        rescanIntervalSeconds: Int = 3600
    ) {
        self.enabled = enabled
        self.model = model
        self.dailySpendCapUSD = dailySpendCapUSD
        self.maxPathsPerPass = maxPathsPerPass
        self.rescanIntervalSeconds = rescanIntervalSeconds
        normalize()
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = FileBlurbSettings()
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? defaults.enabled
        model = try values.decodeIfPresent(String.self, forKey: .model) ?? defaults.model
        dailySpendCapUSD = try values.decodeIfPresent(Double.self, forKey: .dailySpendCapUSD)
            ?? defaults.dailySpendCapUSD
        maxPathsPerPass = try values.decodeIfPresent(Int.self, forKey: .maxPathsPerPass)
            ?? defaults.maxPathsPerPass
        rescanIntervalSeconds = try values.decodeIfPresent(Int.self, forKey: .rescanIntervalSeconds)
            ?? defaults.rescanIntervalSeconds
        normalize()
    }

    public static func load(path: String = BurinPlatformPaths.burinFile("config.json")) -> Self {
        (try? BurinConfigFile.read(path: path, keyPath: ["fileBlurbs"], defaultValue: Self())) ?? Self()
    }

    @discardableResult
    public static func update(
        path: String = BurinPlatformPaths.burinFile("config.json"),
        _ mutate: (inout Self) -> Void
    ) throws -> Self {
        try BurinConfigFile.update(path: path, keyPath: ["fileBlurbs"], defaultValue: Self()) { value in
            mutate(&value)
            value.normalize()
        }
    }

    private mutating func normalize() {
        model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.isEmpty { model = "auto" }
        dailySpendCapUSD = dailySpendCapUSD.isFinite ? min(max(dailySpendCapUSD, 0), 100) : 0
        maxPathsPerPass = min(max(maxPathsPerPass, 1), 128)
        rescanIntervalSeconds = min(max(rescanIntervalSeconds, 60), 86_400)
    }
}
