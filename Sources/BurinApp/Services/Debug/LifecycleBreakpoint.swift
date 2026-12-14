//
//  LifecycleBreakpoint.swift
//  BurinApp
//
//  Harn-lifecycle breakpoint filters surfaced through DAP
//  `setExceptionBreakpoints` (harn#1868 / S-17). Burin's IDE owns the
//  toggle set so a debug session resumes with whatever lifecycle
//  breakpoints the user enabled on the previous run.
//

import BurinCore
import Foundation
import LSPClient

/// The three lifecycle breakpoint families harn-dap recognises.
///
/// Filter ids match the DAP `setExceptionBreakpoints` filter ids the
/// harn-dap adapter advertises in its `Capabilities.exceptionBreakpointFilters`
/// (so this enum is the contract on the IDE side; harn-dap is the
/// contract on the adapter side, kept in sync via S-17 tests).
enum LifecycleBreakpoint: String, Sendable, Equatable, CaseIterable, Codable {
    case suspend = "break-on-suspend"
    case resume = "break-on-resume"
    case drainDecision = "break-on-drain-decision"

    /// Sentence-case label rendered in the Breakpoints sidebar toggles.
    var displayLabel: String {
        switch self {
        case .suspend: return "Stop on agent suspend"
        case .resume: return "Stop on agent resume"
        case .drainDecision: return "Stop on drain decision"
        }
    }

    /// SF Symbol shown alongside the toggle.
    var symbolName: String {
        switch self {
        case .suspend: return "pause.circle"
        case .resume: return "play.circle"
        case .drainDecision: return "scroll"
        }
    }

    static let persistenceKey = "burin.debug.lifecycleBreakpoints"

    static func restorePersisted(
        defaults: UserDefaults = .standard
    ) -> Set<LifecycleBreakpoint> {
        guard let raw = defaults.array(forKey: persistenceKey) as? [String] else {
            return []
        }
        return Set(raw.compactMap(LifecycleBreakpoint.init(rawValue:)))
    }

    static func persist(
        _ set: Set<LifecycleBreakpoint>,
        defaults: UserDefaults = .standard
    ) {
        let raw = set.map(\.rawValue).sorted()
        defaults.set(raw, forKey: persistenceKey)
    }
}

extension DebugManager {
    /// Push the current `lifecycleBreakpoints` toggles to the adapter.
    /// Safe to call when no session is live — it returns immediately.
    @MainActor
    func syncLifecycleBreakpoints() async {
        guard let client = client else { return }
        let filters = lifecycleBreakpoints.map(\.rawValue).sorted()
        do {
            _ = try await client.setExceptionBreakpoints(filters: filters)
        } catch {
            appendOutput(
                category: "console",
                text: "Failed to sync lifecycle breakpoints: \(error.localizedDescription)"
            )
        }
    }

    /// Toggle a single lifecycle filter. Used by the Breakpoints sidebar
    /// rows.
    @MainActor
    func toggleLifecycleBreakpoint(_ filter: LifecycleBreakpoint) {
        if lifecycleBreakpoints.contains(filter) {
            lifecycleBreakpoints.remove(filter)
        } else {
            lifecycleBreakpoints.insert(filter)
        }
    }
}
