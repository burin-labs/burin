import Foundation

/// IDE-facing representation of a worker artifact projected from Harn's public
/// run-view schema.
///
/// Public run views intentionally expose compact artifact summaries. File and
/// command affordances stay optional so live worker lifecycle artifacts can use
/// the same model without reopening private run-record internals.
public struct WorkerArtifact: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let title: String
    public let preview: String?
    public let path: String?
    public let filePaths: [String]
    public let command: String?

    public init(
        id: String,
        kind: String,
        title: String,
        preview: String? = nil,
        path: String? = nil,
        filePaths: [String] = [],
        command: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.preview = preview
        self.path = path
        self.filePaths = filePaths
        self.command = command
    }
}

extension WorkerArtifact {
    /// Synthetic artifacts derived from the worker's lifecycle paths
    /// (run log + worker snapshot). Surfaces the same affordances even
    /// when the worker emitted no explicit `artifacts[]` entries.
    public static func syntheticLifecycle(
        runPath: String?,
        snapshotPath: String?
    ) -> [WorkerArtifact] {
        var artifacts: [WorkerArtifact] = []
        if let runPath = runPath?.nilIfEmpty {
            artifacts.append(
                WorkerArtifact(
                    id: "run-log:\(runPath)",
                    kind: "run_log",
                    title: "Run log",
                    path: runPath
                )
            )
        }
        if let snapshotPath = snapshotPath?.nilIfEmpty {
            artifacts.append(
                WorkerArtifact(
                    id: "snapshot:\(snapshotPath)",
                    kind: "worker_snapshot",
                    title: "Worker snapshot",
                    path: snapshotPath
                )
            )
        }
        return artifacts
    }

    public static func humanizedKind(_ kind: String) -> String {
        humanizeKind(kind)
    }

    private static func humanizeKind(_ kind: String) -> String {
        kind
            .split(separator: "_")
            .map { $0.capitalized }
            .joined(separator: " ")
    }
}
