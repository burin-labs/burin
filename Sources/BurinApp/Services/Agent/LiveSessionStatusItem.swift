//
//  LiveSessionStatusItem.swift
//  BurinApp
//
//  macOS menu-bar status item showing "N agents running" — surfaces the
//  live agent count persistently so users can confirm at a glance that
//  the external `harn serve api` is making progress while the IDE is in
//  the background. Replaces the debug-only inline counter the Sessions
//  pane used to be the only home for.
//
//  Driven directly off `HarnSessionRegistry.shared.liveCount` via Combine.
//  No-op on test runs (Process bundle missing) so unit tests don't paint
//  a status item.
//

import AppKit
import Combine
import Foundation
import BurinCore

@MainActor
final class LiveSessionStatusItem {
    static let shared = LiveSessionStatusItem()

    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []

    private init() {}

    func install() {
        guard statusItem == nil else { return }
        // Don't paint a menu-bar item in headless test runs.
        guard NSApplication.shared.activationPolicy() == .regular else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        item.button?.image = NSImage(
            systemSymbolName: "bolt.horizontal.circle",
            accessibilityDescription: "Burin agents"
        )
        statusItem = item

        // Subscribe to live-count changes and rerender. Combine on
        // @Published gives us coalesced updates without us having to do
        // any debouncing of our own.
        //
        // Read the registry's settled state rather than the incoming value:
        // `@Published` fires in `willSet`, so pairing the new `entries` with
        // the registry's `liveCount` would mix post- and pre-mutation state.
        HarnSessionRegistry.shared.$entries
            .sinkOnMainActor { [weak self] _ in
                guard let self else { return }
                let registry = HarnSessionRegistry.shared
                self.render(liveCount: registry.liveCount, entries: registry.entries)
            }
            .store(in: &cancellables)

        render(liveCount: HarnSessionRegistry.shared.liveCount, entries: HarnSessionRegistry.shared.entries)
    }

    func teardown() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
        }
        statusItem = nil
        cancellables.removeAll()
    }

    // MARK: - Render

    private func render(liveCount: Int, entries: [HarnSessionEntry]) {
        guard let button = statusItem?.button else { return }
        if liveCount == 0 {
            button.title = ""
            button.toolTip = String(localized: "No Burin agents running")
            button.image = NSImage(
                systemSymbolName: "bolt.horizontal.circle",
                accessibilityDescription: "Burin agents"
            )
        } else {
            button.title = " \(liveCount)"
            button.toolTip = liveCount == 1
                ? "1 Burin agent running"
                : "\(liveCount) Burin agents running"
            button.image = NSImage(
                systemSymbolName: "bolt.horizontal.circle.fill",
                accessibilityDescription: "Burin agents"
            )
        }
        statusItem?.menu = buildMenu(entries: entries)
    }

    private func buildMenu(entries: [HarnSessionEntry]) -> NSMenu {
        let menu = NSMenu()
        let runtimeMode = LocalAgentServerSettings.runtimeMode
        let header = NSMenuItem(
            title: runtimeMode == .externalServe
                ? "External runtime: harn serve api"
                : "In-process runtime: harn serve acp",
            action: nil,
            keyEquivalent: ""
        )
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let liveEntries = entries.filter {
            $0.state == .running || $0.state == .paused || $0.state == .starting
        }.prefix(8)
        if liveEntries.isEmpty {
            let item = NSMenuItem(title: String(localized: "No live agents"), action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for entry in liveEntries {
                let title = "\(stateGlyph(entry.state)) \(entry.label)"
                let item = NSMenuItem(title: title, action: #selector(openSession(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.id.uuidString
                item.toolTip = entry.task.isEmpty ? entry.projectRoot : entry.task
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let openAttach = NSMenuItem(
            title: String(localized: "Open agent attach…"),
            action: #selector(openAttachWindow(_:)),
            keyEquivalent: ""
        )
        openAttach.target = self
        menu.addItem(openAttach)
        return menu
    }

    private func stateGlyph(_ state: HarnSessionState) -> String {
        switch state {
        case .running: return "●"
        case .paused: return "◐"
        case .starting: return "○"
        case .finished: return "✓"
        case .stopped: return "■"
        case .failed: return "✗"
        }
    }

    @objc private func openSession(_ sender: NSMenuItem) {
        // Selecting a session from the menu bar focuses the IDE attach
        // window; the attach view's session list does the actual focus
        // (focusedSessionID is observed by ConversationManager). This
        // keeps menu-bar selection on the same code path as the in-window
        // session click, so we never need a parallel "open session by id"
        // notification subscriber.
        LocalAgentAttachWindow.open()
    }

    @objc private func openAttachWindow(_ sender: NSMenuItem) {
        LocalAgentAttachWindow.open()
    }
}
