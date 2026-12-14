import Foundation

public enum HarnViewDecodeError: Error, LocalizedError, Equatable {
    case unsupportedSchema(expected: String, actual: String, version: UInt32)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let expected, let actual, let version):
            return "Unsupported Harn view schema \(actual) v\(version); expected \(expected) v1."
        }
    }
}

extension HarnRunView {
    /// Decodes `harn runs view --json` output, accepting only the v1 run view.
    public static func decodeV1(_ data: Data) throws -> HarnRunView {
        let view = try JSONDecoder().decode(HarnRunView.self, from: data)
        guard view.schema == harnRunViewV1Schema, view.schemaVersion == 1 else {
            throw HarnViewDecodeError.unsupportedSchema(
                expected: harnRunViewV1Schema, actual: view.schema, version: view.schemaVersion
            )
        }
        return view
    }
}

extension HarnSessionView {
    /// Decodes `harn runs view --session --json` output, accepting only the v1 session view.
    public static func decodeV1(_ data: Data) throws -> HarnSessionView {
        let view = try JSONDecoder().decode(HarnSessionView.self, from: data)
        guard view.schema == harnSessionViewV1Schema, view.schemaVersion == 1 else {
            throw HarnViewDecodeError.unsupportedSchema(
                expected: harnSessionViewV1Schema, actual: view.schema, version: view.schemaVersion
            )
        }
        return view
    }
}

extension HarnRunViewUsage {
    /// True when `totalCost` covers only the calls Harn could price.
    public var isCostPartial: Bool {
        unpricedCalls > 0 || usageUnknownCalls > 0
    }
}

extension HarnRunViewArtifact {
    public func workerArtifact(index: Int) -> WorkerArtifact {
        let kind = kind.isEmpty ? "artifact" : kind
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return WorkerArtifact(
            id: id.isEmpty ? "harn-view-artifact:\(index)" : id,
            kind: kind,
            title: title.isEmpty ? WorkerArtifact.humanizedKind(kind) : title,
            preview: preview,
            path: nil,
            filePaths: [],
            command: nil
        )
    }
}
