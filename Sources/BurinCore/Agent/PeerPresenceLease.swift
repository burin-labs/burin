//
//  PeerPresenceLease.swift
//  BurinCore
//
//  Per-checkout live-presence primitive for concurrent-agent coordination
//  (Phase-1). The IDE-surface parity of the Rust `presence_lease` module in
//  `crates/burin-tui/host/src/presence_lease.rs`: same on-disk JSON shape, same
//  liveness rule, same safety-biased decision policy, same glob-overlap test, so
//  a TUI/headless agent and an IDE agent sharing ONE working copy see each other.
//
//  A DIRECTORY of one-file-per-agent under
//  `<projectRoot>/.burin/agents/<sessionId>.presence.json` avoids multi-writer
//  contention: every agent only ever writes its OWN file (atomically) and reads
//  the others'. Liveness requires BOTH a live pid (`kill(pid, 0) == 0`, mirroring
//  `DaemonProtocol.isRunning`) AND a fresh heartbeat — a process can die without
//  unlinking its file, and a stuck process keeps its pid alive without progress.
//
//  Kept free of UI / `Security` / `AppKit` imports so it stays in cross-platform
//  BurinCore with a `Darwin`/`Glibc` pid liveness facade.
//

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One agent's on-disk presence lease. Codable to the exact JSON shape the Rust
/// host writes (`sessionId`, `pid`, `host`, `surface`, `startedAt`,
/// `heartbeatAt`, `hotPaths`).
public struct PeerPresenceLease: Codable, Equatable, Sendable {
    public var sessionId: String
    public var pid: Int32
    public var host: String
    /// "ide" | "tui" | "headless".
    public var surface: String
    public var startedAt: Int
    public var heartbeatAt: Int
    public var hotPaths: [String]

    public init(
        sessionId: String,
        pid: Int32,
        host: String,
        surface: String,
        startedAt: Int,
        heartbeatAt: Int,
        hotPaths: [String] = []
    ) {
        self.sessionId = sessionId
        self.pid = pid
        self.host = host
        self.surface = surface
        self.startedAt = startedAt
        self.heartbeatAt = heartbeatAt
        self.hotPaths = hotPaths
    }
}

/// The decision the coordination start-gate acts on.
public enum PeerPresenceVerdict: String, Sendable {
    /// No live peer or no overlap — safe to proceed in this checkout.
    case proceed
    /// A live peer claims overlapping hot paths — pivot to an isolated worktree.
    case takeWorktree = "take_worktree"
    /// Pivot was needed but could not be performed — escalate to the user.
    case requestPermission = "request_permission"
}

/// Reads, writes, scans, and decides on per-checkout presence leases. The
/// IDE-surface counterpart of the Rust host capability `project.peer_presence`.
public struct PeerPresenceStore: Sendable {
    /// Heartbeats older than this (seconds) mark a lease stale even if the pid is
    /// alive. Mirrors the daemon's ~30s liveness window and the Rust constant.
    public static let staleAfterSeconds: Int = 30

    private static let agentsDirComponent = ".burin/agents"

    public let projectRoot: String

    public init(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    // MARK: - Paths

    private var agentsDirURL: URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("agents", isDirectory: true)
    }

    private func remove(_ name: String) throws {
        try ProjectHousekeeping.removeFile("\(Self.agentsDirComponent)/\(name)", in: projectRoot)
    }

    private func leaseURL(for sessionId: String) -> URL {
        agentsDirURL.appendingPathComponent("\(Self.sanitize(sessionId)).presence.json")
    }

    /// Reduce an arbitrary session id to a filename-safe token (no separators, no
    /// leading/trailing dots) so a lease file can never escape `.burin/agents/`.
    /// Parity with the Rust `sanitize`.
    static func sanitize(_ sessionId: String) -> String {
        let mapped = String(sessionId.map { ch -> Character in
            if ch.isASCII, ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "." {
                return ch
            }
            return "_"
        })
        let trimmed = mapped.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return trimmed.isEmpty ? "session" : trimmed
    }

    // MARK: - Liveness

    static func nowSeconds() -> Int {
        Int(Date().timeIntervalSince1970)
    }

    /// Whether `pid` is alive. `kill(pid, 0)` returns 0 when the process exists.
    static func pidAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        #if canImport(Darwin)
        return Darwin.kill(pid, 0) == 0
        #elseif canImport(Glibc)
        return Glibc.kill(pid, 0) == 0
        #else
        // No cheap probe; the heartbeat-freshness check is the liveness signal.
        return true
        #endif
    }

    /// A lease is live when its pid is alive AND its heartbeat is fresh.
    static func isLive(_ lease: PeerPresenceLease, now: Int) -> Bool {
        let fresh = (now - lease.heartbeatAt) < staleAfterSeconds
        return fresh && pidAlive(lease.pid)
    }

    // MARK: - I/O

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private func readLease(at url: URL) -> PeerPresenceLease? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PeerPresenceLease.self, from: data)
    }

    /// Write `lease` to its own file atomically (temp + rename via `.atomic`).
    @discardableResult
    public func writeLease(_ lease: PeerPresenceLease) -> Bool {
        do {
            if let link = ProjectHousekeeping.link(on: Self.agentsDirComponent, in: projectRoot) { throw link }
            try FileManager.default.createDirectory(
                at: agentsDirURL,
                withIntermediateDirectories: true
            )
            let data = try Self.encoder.encode(lease)
            try data.write(to: leaseURL(for: lease.sessionId), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Scan every lease, pruning dead/stale/corrupt files (other than
    /// `keepSession`, the caller's own), and return the LIVE peers.
    public func scanLivePeers(keepSession: String) -> [PeerPresenceLease] {
        let keep = Self.sanitize(keepSession)
        let now = Self.nowSeconds()
        guard
            ProjectHousekeeping.link(on: Self.agentsDirComponent, in: projectRoot) == nil,
            let entries = try? FileManager.default.contentsOfDirectory(
                at: agentsDirURL,
                includingPropertiesForKeys: nil
            )
        else {
            // No directory yet => no peers (the single-agent fast path).
            return []
        }

        var live: [PeerPresenceLease] = []
        for url in entries where url.lastPathComponent.hasSuffix(".presence.json") {
            guard let lease = readLease(at: url) else {
                // Corrupt => prune opportunistically.
                try? remove(url.lastPathComponent)
                continue
            }
            let isSelf = Self.sanitize(lease.sessionId) == keep
            if Self.isLive(lease, now: now) {
                if !isSelf { live.append(lease) }
            } else if !isSelf {
                try? remove(url.lastPathComponent)
            }
        }
        return live
    }

    /// Refresh my lease's heartbeat. No-op if my lease was never written.
    @discardableResult
    public func heartbeat(sessionId: String) -> Bool {
        guard !sessionId.isEmpty,
              var lease = readLease(at: leaseURL(for: sessionId))
        else { return false }
        lease.heartbeatAt = Self.nowSeconds()
        return writeLease(lease)
    }

    /// Remove my lease on clean shutdown.
    @discardableResult
    public func release(sessionId: String) -> Bool {
        let url = leaseURL(for: sessionId)
        guard !sessionId.isEmpty, FileManager.default.fileExists(atPath: url.path) else { return false }
        return (try? remove(url.lastPathComponent)) != nil
    }

    // MARK: - Decision policy

    /// Pure policy: given live peers and my intended hot paths, decide. No I/O.
    public static func decide(
        peers: [PeerPresenceLease],
        myHotPaths: [String]
    ) -> PeerPresenceVerdict {
        guard !peers.isEmpty else { return .proceed }
        for peer in peers where peerOverlaps(peer, myHotPaths: myHotPaths) {
            return .takeWorktree
        }
        return .proceed
    }

    /// A peer (or me) that declared NO hot paths is treated as "might touch
    /// anything" — conservative overlap. Otherwise compare globs pairwise.
    static func peerOverlaps(_ peer: PeerPresenceLease, myHotPaths: [String]) -> Bool {
        if peer.hotPaths.isEmpty || myHotPaths.isEmpty { return true }
        for mine in myHotPaths {
            for theirs in peer.hotPaths where globsOverlap(mine, theirs) {
                return true
            }
        }
        return false
    }

    /// Build my lease for this process from caller-supplied intent.
    public func myLease(
        sessionId: String,
        surface: String,
        hotPaths: [String],
        startedAt: Int = 0
    ) -> PeerPresenceLease {
        let now = Self.nowSeconds()
        return PeerPresenceLease(
            sessionId: sessionId,
            pid: ProcessInfo.processInfo.processIdentifier,
            host: ProcessInfo.processInfo.hostName,
            surface: surface,
            startedAt: startedAt == 0 ? now : startedAt,
            heartbeatAt: now,
            hotPaths: hotPaths
        )
    }
}

// MARK: - Glob overlap (parity with the Rust `globs_overlap`)

extension PeerPresenceStore {
    /// Whether two path globs could touch overlapping files. Supports the small
    /// vocabulary the start-gate seeds (`*`, `**`, literal segments). Conservative
    /// by design — prefer a worktree pivot on a near-miss over a clobber.
    public static func globsOverlap(_ a: String, _ b: String) -> Bool {
        let na = normalizeGlob(a)
        let nb = normalizeGlob(b)
        if na.isEmpty || nb.isEmpty { return false }
        return segOverlap(na.split(separator: "/").map(String.init),
                          nb.split(separator: "/").map(String.init))
    }

    private static func normalizeGlob(_ g: String) -> String {
        var s = g.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("./") { s.removeFirst(2) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func segOverlap(_ p: [String], _ o: [String]) -> Bool {
        switch (p.first, o.first) {
        case (nil, nil):
            return true
        case (nil, _), (_, nil):
            // One side exhausted => the other is a deeper path under it => overlap
            // (directory-prefix semantics).
            return true
        case let (ps?, os?):
            if ps == "**" {
                return segOverlap(Array(p.dropFirst()), o)
                    || (!o.isEmpty && segOverlap(p, Array(o.dropFirst())))
            } else if os == "**" {
                return segOverlap(p, Array(o.dropFirst()))
                    || (!p.isEmpty && segOverlap(Array(p.dropFirst()), o))
            } else if segTokenOverlap(ps, os) {
                return segOverlap(Array(p.dropFirst()), Array(o.dropFirst()))
            } else {
                return false
            }
        }
    }

    private static func segTokenOverlap(_ a: String, _ b: String) -> Bool {
        if a == "*" || b == "*" { return true }
        if a.contains("*") || b.contains("*") {
            let aPrefix = String(a.prefix { $0 != "*" })
            let bPrefix = String(b.prefix { $0 != "*" })
            return aPrefix.hasPrefix(bPrefix) || bPrefix.hasPrefix(aPrefix)
        }
        return a == b
    }
}
