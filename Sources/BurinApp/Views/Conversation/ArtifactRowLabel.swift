//
//  ArtifactRowLabel.swift
//  burin
//

import BurinCore
import Foundation

/// The name an agent-emitted artifact takes in the transcript when Harn did not
/// title it.
///
/// The fallback used to be `artifact.kind.rawValue`, so an untitled artifact
/// appeared in the transcript as `vega-lite` — a wire token naming a spec
/// format, in the row's own name slot. `ArtifactKind.unknown` made it worse: an
/// artifact kind this build does not recognize put whatever Harn sent straight
/// into the transcript (#6669).
enum ArtifactRowLabel {
    static func label(for artifact: ArtifactEntry) -> String {
        if let title = artifact.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }
        return fallbackLabel(for: artifact.kind)
    }

    /// What each render family is called in the product. An unrecognized kind
    /// gets the family-neutral word rather than its wire value, because the
    /// reader can still open it — `fallback` text is what actually renders.
    static func fallbackLabel(for kind: ArtifactKind) -> String {
        switch kind {
        case .vegaLite:
            return L10n.Chat.artifactChart
        case .mermaid:
            return L10n.Chat.artifactDiagram
        case .table:
            return L10n.Chat.artifactTable
        case .file:
            return L10n.Chat.artifactFile
        case .unknown:
            return L10n.Chat.artifactAttachment
        }
    }
}
