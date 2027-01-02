//
//  GitService+Disclosure.swift
//  burin
//
//  Authorship disclosure for the commit flow (Identity B5). Builds the
//  RFC 8693 actor chain for an agent-assisted change (you + the Burin
//  agent) and hands it to Harn's `std/disclosure`, which renders the
//  Co-Authored-By trailer (human mode) or routes the commit to the
//  agent author (bot mode). No trailer text is assembled in Swift.
//

import BurinCore
import Foundation

/// How a commit should be authored after disclosure, ready to feed to
/// `git commit`.
struct CommitAuthorshipPlan {
    /// Commit message with disclosure trailers applied by Harn.
    let message: String
    /// `Name <email>` for `git commit --author`, or `nil` to keep the
    /// repo's configured author. Set only in bot mode, where the agent
    /// authors the commit directly.
    let authorOverride: String?
    /// Resolved chain principals (current actor first) for UI display.
    let principals: [AuthorPrincipal]
}

extension GitService {
    /// Read a single `git config` value for the active repo.
    func gitConfigValue(_ key: String) async -> String? {
        guard let root = projectRoot else { return nil }
        let value = await runGit(["config", "--get", key], at: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// The human principal for the active repo, sourced from `git config`
    /// (falling back to the OS account so disclosure still renders on a
    /// repo without `user.*` set).
    func humanAuthorPrincipal() async -> AuthorPrincipal {
        let name = await gitConfigValue("user.name") ?? NSFullUserName()
        let email = await gitConfigValue("user.email") ?? "\(NSUserName())@localhost"
        return AuthorPrincipal(
            subject: "user:\(email)",
            name: name,
            email: email,
            login: nil,
            isHuman: true
        )
    }

    /// The live actor chain for an agent-assisted change: you, with the
    /// Burin agent acting on your behalf. The agent identity comes from
    /// the per-repo `.burin/author-mode.toml` (overridable without code).
    func authorChain(config: AuthorModeConfig) async -> AuthorChain {
        let human = await humanAuthorPrincipal()
        return AuthorChain(human: human, agents: [config.agent.principal()])
    }

    /// Resolve how `message` should be committed under `mode`. Always
    /// returns a usable plan: if Harn disclosure is unavailable the
    /// original message is committed unchanged rather than blocking.
    func planDisclosedCommit(
        message: String,
        mode: AuthorMode
    ) async -> CommitAuthorshipPlan {
        let config = AuthorModeConfigStore.forCommit(projectRoot: projectRoot).with(mode: mode)
        let chain = await authorChain(config: config)
        let fallbackPrincipals = chain.principals

        guard let root = projectRoot,
              let disclosure = await HarnDisclosureClient.render(
                  chain: chain,
                  mode: mode,
                  message: message,
                  projectRoot: root
              ) else {
            return CommitAuthorshipPlan(
                message: message,
                authorOverride: nil,
                principals: fallbackPrincipals
            )
        }

        // Bot mode authors the commit as the agent; human mode keeps the
        // repo's configured author (already the human) and only adds the
        // co-author trailer.
        let authorOverride = mode == .bot ? disclosure.author?.gitSignature : nil
        return CommitAuthorshipPlan(
            message: disclosure.message,
            authorOverride: authorOverride,
            principals: fallbackPrincipals
        )
    }
}
