//
//  LiveSessionStatusItem.swift
//  BurinApp
//
//  macOS menu-bar status item showing "N agents running" — surfaces the
//  live agent count persistently so users can confirm at a glance that
//  work goes on while the IDE is in the background.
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
                item.representedObject = entry.projectRoot
                item.toolTip = entry.task.isEmpty ? entry.projectRoot : entry.task
                menu.addItem(item)
            }
        }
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
        guard let project = sender.representedObject as? String else { return }
        SystemIntegrationActionDispatcher.dispatch(.openProject(path: project))
    }
}
