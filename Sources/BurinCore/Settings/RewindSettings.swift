import Foundation

/// What the desktop app does after you choose a message to rewind to. The
/// `rewind` block in `~/.burin/config.json`; the raw values are its wire form.
public enum RewindConfirmation: String, Codable, Sendable, Equatable, CaseIterable {
    /// Show the preview and let the person choose.
    case preview
    /// Rewind the conversation and restore files without asking.
    case conversationAndFiles
    /// Rewind only the conversation without asking.
    case conversationOnly
}

public struct RewindSettings: Codable, Equatable, Sendable {
    public var confirmation: RewindConfirmation

    public init(confirmation: RewindConfirmation = .preview) {
        self.confirmation = confirmation
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // A value this build does not know falls back to asking.
        confirmation = (try? values.decodeIfPresent(RewindConfirmation.self, forKey: .confirmation))
            .flatMap { $0 } ?? .preview
    }

    public static func load(path: String = BurinPlatformPaths.burinFile("config.json")) -> Self {
        (try? BurinConfigFile.read(path: path, keyPath: ["rewind"], defaultValue: Self())) ?? Self()
    }

    @discardableResult
    public static func update(
        path: String = BurinPlatformPaths.burinFile("config.json"),
        _ mutate: (inout Self) -> Void
    ) throws -> Self {
        try BurinConfigFile.update(path: path, keyPath: ["rewind"], defaultValue: Self()) { mutate(&$0) }
    }
}
