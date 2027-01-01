import Foundation
import AppKit
import BurinCore

extension CommandKey {
    init?(key: String, flags: NSEvent.ModifierFlags) {
        var modifiers: Set<Modifier> = []
        if flags.contains(.control) { modifiers.insert(.ctrl) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.alt) }
        if flags.contains(.command) { modifiers.insert(.cmd) }
        self.init(modifiers: modifiers, key: key)
    }

    /// Recording and dispatch must agree on the identity of a physical key.
    init?(event: NSEvent) {
        let characters = event.charactersIgnoringModifiers?.lowercased()
        let functionKey = characters?.unicodeScalars.first.flatMap { scalar -> String? in
            guard (UInt32(NSF1FunctionKey)...UInt32(NSF24FunctionKey)).contains(scalar.value) else { return nil }
            return "f\(scalar.value - UInt32(NSF1FunctionKey) + 1)"
        }
        guard let key = Self.namedKeyCodes[event.keyCode] ?? functionKey ?? characters,
              !key.isEmpty else { return nil }
        self.init(key: key, flags: event.modifierFlags)
    }

    var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.ctrl) { flags.insert(.control) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.alt) { flags.insert(.option) }
        if modifiers.contains(.cmd) { flags.insert(.command) }
        return flags
    }

    private static let namedKeyCodes: [UInt16: String] = [
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
        98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
        105: "f13", 107: "f14", 113: "f15", 106: "f16", 64: "f17", 79: "f18", 80: "f19", 90: "f20",
        126: "up", 125: "down", 123: "left", 124: "right", 51: "backspace", 117: "delete",
        36: "enter", 76: "enter", 53: "escape", 48: "tab", 49: "space",
        115: "home", 119: "end", 116: "pageup", 121: "pagedown", 114: "insert"
    ]
}

struct Keybinding: Equatable, Sendable {
    let keystroke: CommandKey
    let action: KeybindingAction

    var key: String { keystroke.key }
    var modifierFlags: NSEvent.ModifierFlags { keystroke.modifierFlags }
    var assignment: EffectiveBinding { EffectiveBinding(key: keystroke, commandId: action.commandId, source: .user) }

    var displayString: String {
        let symbols: [(CommandKey.Modifier, String)] = [(.ctrl, "⌃"), (.alt, "⌥"), (.shift, "⇧"), (.cmd, "⌘")]
        return symbols.filter { keystroke.modifiers.contains($0.0) }.map(\.1).joined()
            + (Self.keySymbols[key] ?? key.uppercased())
    }

    /// The symbols macOS menus print for keys that have no letter.
    private static let keySymbols: [String: String] = [
        "up": "↑", "down": "↓", "left": "←", "right": "→",
        "enter": "↩", "escape": "⎋", "tab": "⇥", "space": "␣", "backspace": "⌫", "delete": "⌦",
        "home": "↖", "end": "↘", "pageup": "⇞", "pagedown": "⇟", "plus": "+"
    ]

    init(key: String, modifiers: UInt, action: KeybindingAction) {
        // Only static catalog declarations use this initializer. Recorded and
        // imported keys cross CommandKey's failable construction interface.
        self.init(keystroke: CommandKey(key: key, flags: NSEvent.ModifierFlags(rawValue: modifiers))!, action: action)
    }

    init(keystroke: CommandKey, action: KeybindingAction) {
        self.keystroke = keystroke
        self.action = action
    }

}
