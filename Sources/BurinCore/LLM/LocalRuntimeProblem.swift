//
//  LocalRuntimeProblem.swift
//  BurinCore
//

import Foundation

/// Which local model runtime a problem is about.
public enum LocalRuntimeKind: String, Sendable, Equatable {
    case ollama
    case llamaServer
}

/// Why a model runtime on this Mac cannot serve the selected model.
///
/// BurinCore probes and classifies; the host owns the product words, the same
/// split `HarnPromptFailureNotice` uses for Harn's terminal facts. The
/// preflights used to return a ready-made English string, which is why raw HTTP
/// status codes, `URLError` text, and a `brew install …` transcript reached the
/// chat — and why the status banner and the chat path could disagree about the
/// same fact (#6669).
///
/// Every case carries a `diagnostic`: the probe's own wording, for logs and
/// traces. It is deliberately the only place raw output can travel, so a future
/// case cannot leak one by accident.
public enum LocalRuntimeProblem: Sendable, Equatable {
    /// The runtime's endpoint did not answer at all.
    case notRunning(kind: LocalRuntimeKind, diagnostic: String)
    /// It answered, but not with a model list Burin could read.
    case unreadableModelList(kind: LocalRuntimeKind, diagnostic: String)
    /// It is running but does not serve the selected model.
    case modelNotServed(kind: LocalRuntimeKind, model: String, available: [String])
    /// Burin tried to start it and could not.
    case couldNotStart(kind: LocalRuntimeKind, diagnostic: String)

    public var kind: LocalRuntimeKind {
        switch self {
        case .notRunning(let kind, _),
             .unreadableModelList(let kind, _),
             .couldNotStart(let kind, _):
            return kind
        case .modelNotServed(let kind, _, _):
            return kind
        }
    }

    /// The probe's own wording. Log and trace surfaces only.
    public var diagnostic: String {
        switch self {
        case .notRunning(let kind, let diagnostic),
             .unreadableModelList(let kind, let diagnostic),
             .couldNotStart(let kind, let diagnostic):
            return "\(kind.rawValue): \(diagnostic)"
        case .modelNotServed(let kind, let model, let available):
            let served = available.isEmpty ? "none" : available.joined(separator: ", ")
            return "\(kind.rawValue): \(model) not served; serving \(served)"
        }
    }
}
