//
//  ProjectContextReadiness+PersonSummary.swift
//  BurinCore
//
//  Plain-language projection of context readiness for primary UI. The
//  `oneLineSummary` key=value line stays the agent, trace, and `/context`
//  wording; panels a person reads use these instead.
//

import Foundation

public extension ProjectContextReadiness {
    /// Short readiness label: "Ready", "Partly ready", or "Incomplete".
    ///
    /// `executionReadiness` reads "blocked" whenever any context piece is
    /// missing, which a person takes to mean the agent could not work.
    var personStateLabel: String {
        if ready { return "Ready" }
        return executionReadiness == "ready_with_gaps" ? "Partly ready" : "Incomplete"
    }

    /// One headline sentence. What is missing belongs in the item list
    /// (`personArtifacts`), not here.
    var personSummary: String {
        if ready { return "Burin knows this project." }
        if executionReadiness == "ready_with_gaps" { return "Burin knows most of this project." }
        return "Burin hasn't finished reading this project yet."
    }

    /// Items to list under the headline: missing ones first, so what is
    /// still to come shows before what loaded.
    var personArtifacts: [ProjectContextReadinessArtifact] {
        let missing = artifacts.filter { $0.freshness == "missing" }
        return missing + traceArtifacts
    }
}

public extension ProjectContextReadinessArtifact {
    /// Freshness in words a person reads ("Out of date", not "stale").
    var personFreshness: String {
        switch freshness {
        case "ready", "live", "cached": return "Up to date"
        case "partial": return "Partial"
        case "stale": return "Out of date"
        case "gaps": return "Has gaps"
        case "missing": return "Missing"
        case "review_due": return "Review due"
        case "pending": return "Pending"
        default:
            let words = freshness.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }
}
