//
//  HarnReviewChangeset.swift
//  BurinCore
//
//  Harn's review checkpoints projected onto Burin's review surfaces.
//

import Foundation

public struct HarnReviewChangeset: Sendable, Equatable {
    public struct Counts: Sendable, Equatable {
        public let filesStructural: Int
        public let filesReshapedOnly: Int
        public let filesDegraded: Int
        public let symbolsAdded: Int
        public let symbolsRemoved: Int
        public let symbolsMoved: Int
        public let symbolsRenamed: Int
        public let signaturesChanged: Int
        public let exportedSignaturesChanged: Int

        fileprivate init(_ value: ACPValue?) {
            let object = value?.objectValue ?? [:]
            self.filesStructural = object["files_structural"]?.intValue ?? 0
            self.filesReshapedOnly = object["files_reshaped_only"]?.intValue ?? 0
            self.filesDegraded = object["files_degraded"]?.intValue ?? 0
            self.symbolsAdded = object["symbols_added"]?.intValue ?? 0
            self.symbolsRemoved = object["symbols_removed"]?.intValue ?? 0
            self.symbolsMoved = object["symbols_moved"]?.intValue ?? 0
            self.symbolsRenamed = object["symbols_renamed"]?.intValue ?? 0
            self.signaturesChanged = object["signatures_changed"]?.intValue ?? 0
            self.exportedSignaturesChanged = object["exported_signatures_changed"]?.intValue ?? 0
        }
    }

    public struct Symbol: Sendable, Equatable {
        public let name: String
        public let kind: String
        public let path: String
        public let line: Int
        public let signature: String
        public let exported: Bool?

        fileprivate init?(_ value: ACPValue?) {
            guard let object = value?.objectValue,
                  let name = object["name"]?.stringValue,
                  let kind = object["kind"]?.stringValue
            else {
                return nil
            }
            self.name = name
            self.kind = kind
            self.path = object["path"]?.stringValue ?? ""
            self.line = object["line"]?.intValue ?? 0
            self.signature = object["signature"]?.stringValue ?? ""
            self.exported = object["exported"]?.boolValue
        }
    }

    public struct Change: Sendable, Equatable {
        public let kind: String
        public let before: Symbol?
        public let after: Symbol?

        fileprivate init?(_ value: ACPValue) {
            guard let object = value.objectValue,
                  let kind = object["kind"]?.stringValue
            else {
                return nil
            }
            self.kind = kind
            self.before = Symbol(object["before"])
            self.after = Symbol(object["after"])
        }
    }

    public struct CandidateCaller: Sendable, Equatable {
        public let path: String
        public let line: Int
        public let signature: String

        fileprivate init?(_ value: ACPValue) {
            guard let object = value.objectValue,
                  let path = object["path"]?.stringValue
            else {
                return nil
            }
            self.path = path
            self.line = object["line"]?.intValue ?? 0
            self.signature = object["signature"]?.stringValue ?? ""
        }
    }

    public struct CandidateCallers: Sendable, Equatable {
        public let symbolName: String
        public let relation: String
        public let matchKind: String
        public let precision: String
        public let callers: [CandidateCaller]

        fileprivate init?(_ value: ACPValue) {
            guard let object = value.objectValue,
                  let symbolName = object["symbol_name"]?.stringValue
            else {
                return nil
            }
            self.symbolName = symbolName
            self.relation = object["relation"]?.stringValue ?? ""
            self.matchKind = object["match_kind"]?.stringValue ?? ""
            self.precision = object["precision"]?.stringValue ?? ""
            self.callers = (object["callers"]?.arrayValue ?? []).compactMap(CandidateCaller.init)
        }
    }

    public let status: String
    public let counts: Counts
    public let changes: [Change]
    public let candidateCallers: [CandidateCallers]

    public var semanticChangeCount: Int {
        counts.symbolsAdded
            + counts.symbolsRemoved
            + counts.symbolsMoved
            + counts.symbolsRenamed
            + counts.signaturesChanged
    }

    public var candidateCallerCount: Int {
        candidateCallers.reduce(0) { $0 + $1.callers.count }
    }

    init?(checkpoint: [String: ACPValue]) {
        guard checkpoint["schema"]?.stringValue == "harn.review_changeset.v1" else {
            return nil
        }
        self.status = checkpoint["status"]?.stringValue ?? "degraded"
        self.counts = Counts(checkpoint["counts"])
        self.changes = (checkpoint["changes"]?.arrayValue ?? []).compactMap(Change.init)
        self.candidateCallers = (checkpoint["candidate_callers"]?.arrayValue ?? [])
            .compactMap(CandidateCallers.init)
    }
}

/// Which half of Harn's end-of-turn review an event came from.
public enum HarnReviewStage: Sendable, Equatable {
    /// The reserved terminal verifier: Harn runs the project's own checks.
    case verifier
    /// The completion judge: a model call reviewing the finished turn.
    case judge
}

/// Where a review episode is in its lifecycle.
public enum HarnReviewPhase: Sendable, Equatable {
    /// The review is running and holding the turn open. The only phase that
    /// arrives while the user is actually waiting.
    case started
    /// The review accepted the work.
    case passed
    /// The review rejected the work and the turn is ending unverified.
    case failed
    /// The review rejected the work and the agent gets another attempt.
    case retrying
    /// The review reached no verdict: it timed out, could not start, had
    /// nothing to check, or was switched off. Never a pass.
    case notRun
}

/// Harn's verifier/judge window projected onto one typed phase (bc#6934).
///
/// The window costs real wall clock while producing no tool call and no
/// streamed text, so without this projection the IDE shows "Thinking…" for the
/// whole of it. Mirrors `ReviewStage`/`ReviewPhase` in the TUI's protocol crate
/// deliberately: the wire vocabulary is Harn's, and both surfaces read it the
/// same way rather than each inventing a mapping.
public struct HarnReviewActivity: Sendable, Equatable {
    public let stage: HarnReviewStage
    public let phase: HarnReviewPhase
    /// Harn's own reason/next-step line, when it supplied one.
    public let detail: String?

}
