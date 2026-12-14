//
//  BurinWorkbenchPortalLauncher.swift
//  BurinApp
//
//  Companion to the Rust TUI's `/portal open` launcher. Opens the
//  workbench portal in the user's default browser. The portal itself
//  lives in `burin-portal/` (Hono on 127.0.0.1:4175) and is brought
//  up either by the TUI's `/portal open` slash command or by the user
//  starting the `burin-portal/` server manually — this launcher is a
//  pure navigation helper, not a process spawner.
//
//  When the IDE later embeds the portal in a WKWebView side panel,
//  this helper becomes one of two entry points; the URL constants
//  stay shared between both surfaces.
//

import AppKit
import Foundation
import BurinCore

public enum BurinWorkbenchPortalLauncher {

    /// Base URL — overridable via `BURIN_PORTAL_URL` for staging/dev
    /// deployments. Defaults to the canonical localhost port.
    public static var baseURL: URL {
        if let raw = ProcessInfo.processInfo.environment["BURIN_PORTAL_URL"],
           let url = URL(string: raw) {
            return url
        }
        return URL(string: "http://127.0.0.1:4175")!
    }

    public static func sessionsURL() -> URL {
        baseURL.appendingPathComponent("sessions")
    }

    public static func sessionBreakdownURL(project: String, sessionId: String) -> URL? {
        // Use URLComponents so the path is built from raw segments — that
        // way URL itself emits the right percent-encoding (including for
        // slashes inside ids) instead of re-decoding our pre-encoded text.
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let safeProject = project.addingPercentEncoding(withAllowedCharacters: pathSegmentCharacters) ?? project
        let safeSession = sessionId.addingPercentEncoding(withAllowedCharacters: pathSegmentCharacters) ?? sessionId
        components.percentEncodedPath = "/sessions/\(safeProject)/\(safeSession)"
        return components.url
    }

    /// Path-segment characters as defined by RFC 3986 `pchar` minus `/`,
    /// which is the standard "encode as path segment" set in URLComponents
    /// terms. Forward slashes inside ids and projects get encoded so they
    /// don't split the path.
    private static let pathSegmentCharacters: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return allowed
    }()

    public static func openInBrowser(_ url: URL = sessionsURL()) {
        guard FeatureFlags.shared.isVisible(.workbenchPortal) else { return }
        NSWorkspace.shared.open(url)
    }
}
