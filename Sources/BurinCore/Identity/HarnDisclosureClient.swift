//
//  HarnDisclosureClient.swift
//  BurinCore
//
//  Bridges the commit/PR flow to Harn's `std/disclosure` (Identity B1–B3)
//  so authorship trailers and the human/bot author choice are rendered
//  by Harn from the actor chain — Swift never assembles trailers itself.
//  Stages a request and pipeline under `.burin/ipc`, runs it, and reads the prefixed JSON.
//

import Foundation

/// A principal as Harn surfaces it for display: just the disclosure
/// label and role, no email.
public struct DisclosurePrincipalLabel: Decodable, Equatable, Sendable {
    public let subject: String
    public let role: String
    public let label: String
    public let human: Bool?
}

/// The git identity Harn selected for an author/co-author slot.
public struct DisclosureAuthor: Decodable, Equatable, Sendable {
    public let subject: String
    public let name: String
    public let email: String
    public let login: String?
    public let human: Bool?

    /// `Name <email>` form for `git commit --author`.
    public var gitSignature: String {
        "\(name) <\(email)>"
    }
}

/// The rendered commit/PR disclosure for one actor chain + author mode.
public struct CommitDisclosure: Decodable, Equatable, Sendable {
    public let ok: Bool
    /// `human` or `bot`.
    public let authorMode: String
    /// `human_author_agent_coauthor` or `bot_author`.
    public let mode: String
    /// Commit message with trailers applied (unchanged in bot mode).
    public let message: String
    /// The trailer block alone (empty in bot mode).
    public let trailers: String
    /// Identity the PR should be opened as: `user` or `github_app`.
    public let authIdentity: String
    public let commitAuthIdentity: String
    public let pullRequestAuthIdentity: String
    /// True when the commit author must not be overridden to a human
    /// (bot mode routes to the GitHub App identity instead).
    public let omitCustomCommitAuthor: Bool
    /// The git author Harn selected (human in human mode, agent in bot).
    public let author: DisclosureAuthor?
    /// The co-author trailer subject, when present (human mode only).
    public let coAuthor: DisclosureAuthor?
    /// Chain principals, current actor first, for UI display.
    public let principals: [DisclosurePrincipalLabel]

    enum CodingKeys: String, SnakeCaseCodingKey {
        case ok, message, trailers, mode, author, principals, authorMode, authIdentity, commitAuthIdentity,
            pullRequestAuthIdentity, omitCustomCommitAuthor, coAuthor
    }
}

public enum HarnDisclosureClient {
    public typealias BinaryResolver = @Sendable (HarnVMConfig) -> String?

    static let resultPrefix = "BURIN_DISCLOSURE_RESULT:"

    /// Render the disclosure for `chain` under `mode`, applying trailers
    /// to `message`. Returns `nil` on any failure (missing binary,
    /// pipeline error, decode failure) — disclosure is best-effort and
    /// must never block committing.
    public static func render(
        chain: AuthorChain,
        mode: AuthorMode,
        message: String,
        projectRoot: String,
        timeout: TimeInterval = 20,
        binaryResolver: BinaryResolver = { HarnVMBridge.findHarnBinary(config: $0) }
    ) async -> CommitDisclosure? {
        let request: [String: Any] = [
            "chain": chain.chainObject,
            "identities": chain.identitiesObject,
            "author_mode": mode.rawValue,
            "message": message,
            // The folder's own disclosure settings count once it is trusted.
            "project_root": WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) ? projectRoot : ""
        ]
        let vmConfig = HarnVMConfig(
            timeoutSeconds: timeout,
            extraEnvironment: HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot)
        )
        guard let inputData = try? JSONSerialization.data(
            withJSONObject: request,
            options: [.sortedKeys]
        ),
            let pipelineSource = loadPipelineSource(),
            let binaryPath = binaryResolver(vmConfig),
            let files = HarnIPCInvocationStaging.writeInvocation(
                projectRoot: projectRoot,
                directoryPrefix: "harn-disclosure",
                pipelineSource: pipelineSource,
                inputData: inputData
            ) else {
            return nil
        }
        defer { files.cleanup() }

        do {
            let currentDirectory = projectRoot.isEmpty
                ? FileManager.default.currentDirectoryPath
                : projectRoot
            var environment = HarnVMBridge.harnProcessEnvironment(extra: vmConfig.extraEnvironment)
            environment["PWD"] = currentDirectory
            let arguments = files.runArguments()
            let result = try SubprocessDrain.run(
                executable: binaryPath,
                arguments: arguments,
                currentDirectory: currentDirectory,
                environment: environment,
                timeout: timeout,
                drainQueueLabel: "burin.harn-disclosure.drain"
            )
            guard result.exitCode == 0,
                  let json = extractResult(from: result.stdout),
                  let data = json.data(using: .utf8) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(CommitDisclosure.self, from: data)
            return decoded.ok ? decoded : nil
        } catch {
            return nil
        }
    }

    /// The bundled `std/disclosure` IPC pipeline source. It is run from
    /// source (not precompiled bytecode) so it lives under
    /// `Resources/pipelines`, outside the host-pipeline bytecode gate.
    static func loadPipelineSource() -> String? {
        guard let url = BurinCoreResources.bundle.url(
            forResource: "disclosure-ipc",
            withExtension: "harn",
            subdirectory: "pipelines"
        ) else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    static func extractResult(from stdout: String) -> String? {
        stdout.components(separatedBy: .newlines)
            .last { $0.hasPrefix(resultPrefix) }
            .map { String($0.dropFirst(resultPrefix.count)) }
    }
}
