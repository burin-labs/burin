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

    public static func openInBrowser(_ url: URL = sessionsURL()) {
        guard FeatureFlags.shared.isVisible(.workbenchPortal) else { return }
        NSWorkspace.shared.open(url)
    }
}
