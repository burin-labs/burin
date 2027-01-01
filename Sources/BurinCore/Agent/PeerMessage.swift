//
//  PeerMessage.swift
//  BurinCore
//
//  IDE-surface parity of the Rust `peer_message` host capability
//  (`crates/burin-tui/host/src/peer_message.rs`): a per-recipient structured
//  mailbox so two agents sharing one machine exchange addressed coordination
//  messages. The local backend of the Agent Coordination Protocol
//  (`docs/design/agent-coordination-protocol.md`) — the productized form of the
//  ad-hoc `~/.burin/coordination/*.ndjson` channel.
//
//  Mirrors the presence-lease substrate exactly: a DIRECTORY of
//  one-file-per-message under `<projectRoot>/.burin/agents/<session>.inbox/`, so
//  a sender only ever writes the recipient's files and the recipient only ever
//  reads/removes its own — no multi-writer contention on any single document.
//  The same JSON envelope the Rust host writes, so a TUI/headless agent and an
//  IDE agent can exchange messages.
//
//  Kept free of UI / `Security` / `AppKit` imports so it stays in cross-platform
//  BurinCore.
//

import Foundation

/// One coordination message. A2A-`Message`-shaped (`id`, `from`/`to`, a `kind`,
/// and a text/data body), Codable to the exact JSON shape the Rust host writes.
public struct PeerMessage: Codable, Equatable, Sendable {
    public var id: String
    public var from: String
    public var to: String
    public var ts: Int
    /// log | msg | question | handoff | hw | done | intent_query | intent_verdict.
    public var kind: String
    public var text: String
    public var refs: [String]
    /// Optional structured payload. For `intent_query`: `{ "paths": [...] }`;
    /// for `intent_verdict`: `{ "verdict": "release" | "keep" }`.
    public var data: JSONValue?
    public var replyTo: String

    enum CodingKeys: String, SnakeCaseCodingKey { case id, from, to, ts, kind, text, refs, data, replyTo }

    public init(
        id: String,
        from: String,
        to: String,
        ts: Int,
        kind: String,
        text: String = "",
        refs: [String] = [],
        data: JSONValue? = nil,
        replyTo: String = ""
    ) {
        self.id = id
        self.from = from
        self.to = to
        self.ts = ts
        self.kind = kind
        self.text = text
        self.refs = refs
        self.data = data
        self.replyTo = replyTo
    }
}

// The message `data` field carries arbitrary structured payloads via the
// shared schema-light `JSONValue` from the Harn host boundary.

/// Per-recipient mailbox store. Parity with the Rust `peer_message` ops:
/// `send` (write into a recipient's inbox), `poll` (read + remove my messages),
/// `peek` (read without removing).
public struct PeerMessageStore: Sendable {
    public let projectRoot: String

    public init(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    private var agentsDirURL: URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("agents", isDirectory: true)
    }

    private func inboxPath(for session: String) -> String {
        ".burin/agents/\(PeerPresenceStore.sanitize(session)).inbox"
    }

    private func inboxDirURL(for session: String) -> URL {
        agentsDirURL.appendingPathComponent(
            "\(PeerPresenceStore.sanitize(session)).inbox",
            isDirectory: true
        )
    }

    private func messageURL(to recipient: String, messageId: String) -> URL {
        inboxDirURL(for: recipient)
            .appendingPathComponent("\(PeerPresenceStore.sanitize(messageId)).json")
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static func nowSeconds() -> Int { Int(Date().timeIntervalSince1970) }

    /// Deliver a message into the recipient's inbox atomically. Returns the
    /// message id on success.
    @discardableResult
    public func send(_ message: PeerMessage) -> String? {
        let dir = inboxDirURL(for: message.to)
        do {
            if let link = ProjectHousekeeping.link(on: inboxPath(for: message.to), in: projectRoot) { throw link }
            try BurinGitignoreManager.ensureProjectBurinSubdirectory(
                projectRoot: projectRoot,
                relativePath: "agents"
            )
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try Self.encoder.encode(message)
            try data.write(to: messageURL(to: message.to, messageId: message.id), options: .atomic)
            return message.id
        } catch {
            return nil
        }
    }

    /// Read every message addressed to `session`, sorted by `ts` then `id`.
    private func readInbox(for session: String) -> [(URL, PeerMessage)] {
        let dir = inboxDirURL(for: session)
        guard
            ProjectHousekeeping.link(on: inboxPath(for: session), in: projectRoot) == nil,
            let entries = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil
            )
        else { return [] }
        var out: [(URL, PeerMessage)] = []
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasSuffix(".json"), !name.contains(".json.tmp.") else { continue }
            guard
                let data = try? Data(contentsOf: url),
                let msg = try? JSONDecoder().decode(PeerMessage.self, from: data)
            else { continue }
            out.append((url, msg))
        }
        return out.sorted { lhs, rhs in
            lhs.1.ts != rhs.1.ts ? lhs.1.ts < rhs.1.ts : lhs.1.id < rhs.1.id
        }
    }

    /// Read AND remove all messages addressed to `session` (optionally filtered
    /// by `kind`), in `ts` order.
    public func poll(session: String, kind: String?) -> [PeerMessage] {
        var delivered: [PeerMessage] = []
        for (url, msg) in readInbox(for: session) {
            if let want = kind, msg.kind != want { continue }
            // Remove first so a crash mid-loop can't redeliver.
            try? ProjectHousekeeping.removeFile("\(inboxPath(for: session))/\(url.lastPathComponent)", in: projectRoot)
            delivered.append(msg)
        }
        return delivered
    }

    /// Read messages addressed to `session` WITHOUT removing them.
    public func peek(session: String, kind: String?) -> [PeerMessage] {
        readInbox(for: session)
            .map { $0.1 }
            .filter { kind == nil || $0.kind == kind }
    }

    /// Mint a fresh, roughly time-ordered message id.
    public static func newMessageID() -> String {
        "\(nowSeconds())-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))"
    }
}
