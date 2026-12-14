import BurinCore

/// Loads the turn's immutable metadata input without holding the main actor.
///
/// Conversation setup is main-actor isolated, while the owning metadata store
/// performs filesystem reads. Keeping that hop here gives every IDE session
/// entry point the same liveness contract and one injectable test seam.
enum DirectoryMetadataSnapshotLoader {
    typealias Load = @Sendable (String) -> DirectoryMetadataStore?

    static func load(
        projectRoot: String,
        using loader: @escaping Load = { DirectoryMetadataStore.load(from: $0) }
    ) async -> DirectoryMetadataStore? {
        await Task.detached(priority: .userInitiated) {
            loader(projectRoot)
        }.value
    }
}
