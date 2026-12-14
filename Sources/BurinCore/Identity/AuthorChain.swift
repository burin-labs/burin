//
//  AuthorChain.swift
//  BurinCore
//
//  Swift representation of the RFC 8693 actor chain that drives
//  authorship disclosure (Identity program, Epic B). The chain is the
//  single fact "who acted, on whose behalf, in what order": the
//  originating human is `sub`, and each acting agent is a nested `act`
//  with the most-recent actor outermost. Burin builds this chain for a
//  commit/PR and hands it to Harn's `std/disclosure`, which owns all
//  byline/trailer rendering — Swift never assembles trailers itself.
//

import Foundation

/// One identity in the actor chain: the originating human or an acting
/// agent. `subject` is the stable RFC 8693 subject id (e.g.
/// `user:riley`, `agent:burin`); the remaining fields are the
/// disclosure profile Harn renders from.
public struct AuthorPrincipal: Equatable, Sendable {
    public let subject: String
    public let name: String
    public let email: String
    /// GitHub login (or `[bot]` handle), when known. Drives the GitHub
    /// author-mode display; optional because commit attribution only
    /// needs name + email.
    public let login: String?
    public let isHuman: Bool

    public init(subject: String, name: String, email: String, login: String? = nil, isHuman: Bool) {
        self.subject = subject
        self.name = name
        self.email = email
        self.login = login
        self.isHuman = isHuman
    }

    /// The `[disclosure.identities."<subject>"]` profile Harn consumes.
    var disclosureProfile: [String: Any] {
        var profile: [String: Any] = [
            "name": name,
            "email": email,
            "human": isHuman
        ]
        if let login, !login.isEmpty {
            profile["github"] = login
        }
        return profile
    }
}

/// An ordered actor chain: the originating `human` plus zero or more
/// `agents` that acted on their behalf, most-recent (current) first.
public struct AuthorChain: Equatable, Sendable {
    public let human: AuthorPrincipal
    /// Acting agents, current actor first. Empty for an unassisted human
    /// commit.
    public let agents: [AuthorPrincipal]

    public init(human: AuthorPrincipal, agents: [AuthorPrincipal] = []) {
        self.human = human
        self.agents = agents
    }

    /// All principals from current actor down to the originating human,
    /// matching Harn's chain-subject ordering (current → … → origin).
    public var principals: [AuthorPrincipal] {
        agents + [human]
    }

    /// True when at least one agent acted on the human's behalf.
    public var isDelegated: Bool {
        !agents.isEmpty
    }

    /// The nested RFC 8693 `{sub, act:{sub, …}}` chain object. The human
    /// is `sub`; agents nest under it with the current actor as the
    /// outermost `act` and the oldest actor deepest.
    public var chainObject: [String: Any] {
        var act: [String: Any]?
        for agent in agents.reversed() {
            var node: [String: Any] = ["sub": agent.subject]
            if let act {
                node["act"] = act
            }
            act = node
        }
        var chain: [String: Any] = ["sub": human.subject]
        if let act {
            chain["act"] = act
        }
        return chain
    }

    /// Map of subject → disclosure profile for every principal.
    public var identitiesObject: [String: Any] {
        var identities: [String: Any] = [:]
        for principal in principals {
            identities[principal.subject] = principal.disclosureProfile
        }
        return identities
    }
}
