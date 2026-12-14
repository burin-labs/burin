//
//  ComposerEscapeMonitor.swift
//  burin
//
//  Routes Escape for one chat composer: stop the running turn, or open rewind
//  on Escape-Escape. The composer is disabled while a run cannot be steered,
//  which drops its focus, so the monitor also claims Escape when nothing in
//  its window has focus and its pane is the focused one. Any other focused
//  view (editor, terminal, search field) keeps its own Escape.
//

import AppKit
import SwiftUI

struct ComposerEscapeMonitor: NSViewRepresentable {
    struct Context {
        var composerIsFocused: () -> Bool
        var paneIsFocused: () -> Bool
        var popupOwnsEscape: () -> Bool
        var isProcessing: () -> Bool
        var composerIsEmpty: () -> Bool
        var stopTurn: () -> Void
        var openRewind: () -> Void
    }

    let context: Context

    func makeNSView(context: NSViewRepresentableContext<Self>) -> MonitorView {
        MonitorView(context: self.context)
    }

    func updateNSView(_ view: MonitorView, context: NSViewRepresentableContext<Self>) {
        view.context = self.context
    }

    final class MonitorView: NSView {
        var context: Context
        private var chord = ComposerEscapeChord()
        // Main-actor writes; the last release only removes the event monitor.
        private nonisolated(unsafe) var monitor: Any?

        init(context: Context) {
            self.context = context
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeMonitor()
            } else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self else { return event }
                    return self.handle(event) ? nil : event
                }
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        private func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard event.keyCode == 53,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]).isEmpty,
                  let window, event.window === window, window.attachedSheet == nil,
                  ownsEscape(in: window),
                  !context.popupOwnsEscape()
            else { return false }
            switch chord.press(at: Date(), isProcessing: context.isProcessing(), composerIsEmpty: context.composerIsEmpty()) {
            case .stopTurn:
                context.stopTurn()
                return true
            case .openRewind:
                context.openRewind()
                return true
            case .passThrough:
                return false
            }
        }

        private func ownsEscape(in window: NSWindow) -> Bool {
            if context.composerIsFocused() { return true }
            guard context.paneIsFocused() else { return false }
            let responder = window.firstResponder
            return responder == nil || responder === window
        }
    }
}
