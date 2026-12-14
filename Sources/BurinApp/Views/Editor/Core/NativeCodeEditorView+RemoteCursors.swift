//
//  NativeCodeEditorView+RemoteCursors.swift
//  BurinApp
//
//  Wires the `.agentCursorPresence` notification (posted by
//  `AgentFollowState`) into the editor coordinator, maintains a
//  [peerId: RemoteCursorState] dictionary, and drives the CALayer-backed
//  overlay. Carets older than `RemoteCursorOverlay.staleThreshold` are
//  swept periodically so a finished agent doesn't leave a ghost caret.
//

import AppKit
import Foundation

import BurinCore

extension Notification.Name {
    /// The agent's cursor moved; userInfo matches `PeerAwarenessPayload`.
    static let agentCursorPresence = Notification.Name("burin.editor.agentCursorPresence")
}

extension NativeCodeEditorView.Coordinator {

    /// Install the overlay as a subview of the text view if it isn't
    /// already wired up. Safe to call repeatedly.
    func ensureRemoteCursorOverlay() {
        guard let textView, cursorOverlay == nil else { return }
        let overlay = RemoteCursorOverlay(textView: textView)
        overlay.frame = textView.bounds
        textView.addSubview(overlay)
        cursorOverlay = overlay
    }

    /// Register the agent-cursor observer and start the stale-cursor
    /// pruner. Called from `installNotificationObservers()`.
    func installAgentCursorObservers() {
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .agentCursorPresence,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                // Parse the non-Sendable Notification into a Sendable payload
                // here (the observer body) so only Sendable values reach the
                // main-actor handler.
                guard let payload = PeerAwarenessPayload(userInfo: notification.userInfo) else { return }
                MainActor.assumeIsolated { self?.handlePeerAwareness(payload) }
            }
        )

        startStaleCursorTimerIfNeeded()
    }

    /// Process a `peer_awareness` notification. The payload mirrors
    /// the relay's wire format and `AgentFollowState.broadcastAwareness`.
    func handlePeerAwareness(_ payload: PeerAwarenessPayload) {
        // Filter on file. If the payload carries a `filePath` that doesn't
        // match this coordinator, ignore it so the overlay only paints
        // cursors for the active file.
        if let path = payload.filePath, !path.isEmpty,
           let mine = filePath, path != mine {
            return
        }

        let nsColor = peerColor(hex: payload.colorHex, seed: payload.peerId)
        let state = RemoteCursorState(
            peerId: payload.peerId,
            name: payload.name,
            color: nsColor,
            line: payload.line,
            col: payload.col,
            selectionAnchor: payload.selectionAnchor,
            selectionHead: payload.selectionHead,
            lastUpdated: Date()
        )
        remoteCursors[payload.peerId] = state
        pushOverlayState()
    }

    /// Remove peers that haven't sent awareness in `staleThreshold`.
    /// Cheap and idempotent.
    func pruneStaleRemoteCursors() {
        guard !remoteCursors.isEmpty else { return }
        let threshold = Date().addingTimeInterval(-RemoteCursorOverlay.staleThreshold)
        let initial = remoteCursors.count
        remoteCursors = remoteCursors.filter { $0.value.lastUpdated > threshold }
        if remoteCursors.count != initial {
            pushOverlayState()
        }
    }

    private func startStaleCursorTimerIfNeeded() {
        guard cursorPruneTimer == nil else { return }
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            // The timer is added to RunLoop.main below, so it fires on the
            // main thread; the assumeIsolated hop is a synchronous assertion.
            MainActor.assumeIsolated { self?.pruneStaleRemoteCursors() }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorPruneTimer = timer
    }

    private func pushOverlayState() {
        ensureRemoteCursorOverlay()
        cursorOverlay?.setRemoteCursors(remoteCursors)
    }

    private func peerColor(hex: String, seed: String) -> NSColor {
        if let color = NSColor.peer(hex: hex, seed: seed) {
            return color
        }
        return .systemBlue
    }
}

extension NSColor {
    /// Mirrors `Color.peer(hex:seed:)` — parses a 6-digit hex, falling
    /// back to a deterministic colour from the seed so peers without a
    /// valid hex still get distinct caret colours.
    static func peer(hex: String, seed: String) -> NSColor? {
        if let parsed = NSColor(hexString: hex) {
            return parsed
        }
        return deterministicColor(seed: seed)
    }

    static func deterministicColor(seed: String) -> NSColor {
        // Shared FNV-1a with `Color.deterministic` via `ContentHasher` so a
        // caret and its peer badge resolve to the same hue.
        let hue = CGFloat(ContentHasher.hash(seed) % 360) / 360.0
        return NSColor(hue: hue, saturation: 0.62, brightness: 0.78, alpha: 1.0)
    }

    convenience init?(hexString: String) {
        var trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") { trimmed.removeFirst() }
        guard trimmed.count == 6, let value = UInt64(trimmed, radix: 16) else { return nil }
        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

/// Sendable snapshot of a `.agentCursorPresence` notification's payload,
/// parsed off the non-Sendable `Notification` so the main-actor coordinator
/// receives only Sendable values across the observer boundary.
struct PeerAwarenessPayload: Sendable {
    let filePath: String?
    let peerId: String
    let line: Int
    let col: Int
    let name: String
    let colorHex: String
    let selectionAnchor: Int?
    let selectionHead: Int?

    init?(userInfo: [AnyHashable: Any]?) {
        guard let info = userInfo,
              let peerId = info["userId"] as? String, !peerId.isEmpty,
              let cursorInfo = info["cursor"] as? [String: Any],
              let line = cursorInfo["line"] as? Int,
              let col = cursorInfo["col"] as? Int else {
            return nil
        }
        self.filePath = info["filePath"] as? String
        self.peerId = peerId
        self.line = line
        self.col = col
        self.name = (info["name"] as? String) ?? "Peer"
        self.colorHex = (info["color"] as? String) ?? ""
        if let selection = info["selection"] as? [String: Any] {
            self.selectionAnchor = selection["anchor"] as? Int
            self.selectionHead = selection["head"] as? Int
        } else {
            self.selectionAnchor = nil
            self.selectionHead = nil
        }
    }
}
