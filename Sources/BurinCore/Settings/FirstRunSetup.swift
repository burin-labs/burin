//
//  FirstRunSetup.swift
//  BurinCore
//
//  The first-run setup card the IDE shows, projected from the contract the
//  terminal app asks too (`burin_host_core::first_run`). The rule for when it
//  appears, its copy, its order and its default all come from the host core;
//  this file only maps the generated types onto BurinCore's own.
//

import Foundation
import BurinHostCoreBindings

public struct FirstRunSetupOption: Equatable, Sendable {
    public let id: String
    public let label: String
    /// Choosing it records trust for the folder.
    public let trust: Bool
    /// The destination to save, when the card asked for one.
    public let destination: InferenceReach?
}

public struct FirstRunSetupCard: Equatable, Sendable {
    public let title: String
    public let question: String
    public let detail: String
    public let options: [FirstRunSetupOption]
    /// Trusts the folder the person opened and keeps requests on this device.
    public let defaultIndex: Int

    /// The card for what a host knows as a folder opens, or nil when nothing
    /// is pending.
    public static func card(
        trustPending: Bool,
        hostedCredential: Bool,
        destinationSaved: Bool
    ) -> FirstRunSetupCard? {
        let facts = FirstRunFacts(
            trustPending: trustPending,
            hostedCredential: hostedCredential,
            destinationSaved: destinationSaved
        )
        guard let card = firstRunCard(facts: facts) else { return nil }
        return FirstRunSetupCard(
            title: card.title,
            question: card.question,
            detail: card.detail,
            options: card.options.map { option in
                FirstRunSetupOption(
                    id: option.id,
                    label: option.label,
                    trust: option.trust,
                    destination: option.destination.map(InferenceReach.init(hostCore:))
                )
            },
            defaultIndex: Int(card.defaultIndex)
        )
    }
}

extension InferenceReach {
    /// Exhaustive, so a destination added to the host core fails to compile
    /// here until the persisted Swift projection learns it.
    init(hostCore reach: BurinHostCoreBindings.InferenceReach) {
        switch reach {
        case .localOnly: self = .localOnly
        case .hostedOpenWeight: self = .hostedOpenWeight
        case .anyHosted: self = .anyHosted
        }
    }
}
