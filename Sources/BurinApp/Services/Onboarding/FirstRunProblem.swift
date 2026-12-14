//
//  FirstRunProblem.swift
//  burin
//

import Foundation

/// What can go wrong while the first-run wizard prepares the demo project.
///
/// Typed so the wizard's one error slot can say what happened in product words.
/// The subsystem's own output — `git` stderr, a bundle path — is carried as a
/// diagnostic instead of being handed to the reader, which is how a failed
/// clone reached the wizard as raw stderr and a missing fixture reached it as
/// "The file doesn't exist." with no subject at all (#6669).
enum FirstRunProblem: LocalizedError {
    /// The bundled demo project is not in this build's resources.
    case demoProjectMissingFromBuild(diagnostic: String)
    /// Preparing the demo project's git repository failed.
    case demoProjectSetupFailed(diagnostic: String)

    var summary: String {
        switch self {
        case .demoProjectMissingFromBuild:
            return "Burin's demo project is missing from this build."
        case .demoProjectSetupFailed:
            return "Burin could not set up the demo project."
        }
    }

    var remedy: String {
        switch self {
        case .demoProjectMissingFromBuild:
            return "Reinstall Burin to restore it, or open a folder of your own to get started."
        case .demoProjectSetupFailed:
            return "Open a folder of your own instead — you can try the demo again later."
        }
    }

    var diagnostic: String {
        switch self {
        case .demoProjectMissingFromBuild(let diagnostic), .demoProjectSetupFailed(let diagnostic):
            return diagnostic
        }
    }

    var errorDescription: String? { String(localized: "\(summary) \(remedy)") }

    /// The sentence the wizard shows for anything that fails behind its single
    /// error slot.
    ///
    /// Onboarding is the one screen a new user cannot skip, and three different
    /// subsystems report into that slot — the demo project, the wizard's own
    /// state store, and Foundation. A typed problem already speaks product
    /// words; anything else is a subsystem talking to itself, so it is logged
    /// and the reader gets a sentence with a way forward.
    static func message(for error: Error, log: (String) -> Void = { _ in }) -> String {
        if let problem = error as? FirstRunProblem {
            log(problem.diagnostic)
            return problem.errorDescription ?? problem.summary
        }
        log((error as NSError).description)
        return "Burin could not finish setting up. Restart Burin and try again, "
            + "or open a folder of your own to get started."
    }
}
