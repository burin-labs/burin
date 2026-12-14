//
//  ComposerEscapeChord.swift
//  BurinApp
//
//  What Escape does in the chat composer. Matches the terminal app: the first
//  Escape stops a running turn; a second one within about a second, on an
//  empty composer, opens rewind.
//

import Foundation

enum ComposerEscapeAction: Equatable {
    case stopTurn
    case openRewind
    /// Leave the key to the focused control (clearing a draft, closing a popup).
    case passThrough
}

struct ComposerEscapeChord {
    static let window: TimeInterval = 1.0

    private var lastPress: Date?

    mutating func press(at now: Date, isProcessing: Bool, composerIsEmpty: Bool) -> ComposerEscapeAction {
        let previous = lastPress
        lastPress = now
        if isProcessing { return .stopTurn }
        guard composerIsEmpty,
              let previous,
              now.timeIntervalSince(previous) <= Self.window
        else { return .passThrough }
        lastPress = nil
        return .openRewind
    }
}
