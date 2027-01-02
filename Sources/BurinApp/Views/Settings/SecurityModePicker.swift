//
//  SecurityModePicker.swift
//  burin
//
//  Prompt-injection defense posture control for Settings > Agent.
//

import SwiftUI
import BurinCore

struct SecurityModePicker: View {
    @AppStorage(SecurityDetectionMode.defaultsKey)
    private var rawMode = SecurityDetectionMode.spotlight.rawValue

    private var mode: SecurityDetectionMode {
        SecurityDetectionMode(rawValue: rawMode) ?? .spotlight
    }

    var body: some View {
        SettingsLabeledSegmentedPicker(
            title: SettingsRow.promptInjectionDefense.title,
            selection: Binding(get: { mode }, set: { rawMode = $0.rawValue })
        ) {
            ForEach(SecurityDetectionMode.allCases, id: \.self) { mode in
                Text(Self.label(for: mode)).tag(mode)
            }
        } footer: {
            Text(Self.description(for: mode))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)
        }
    }

    nonisolated static func label(for mode: SecurityDetectionMode) -> String {
        switch mode {
        case .spotlight: return String(localized: "Spotlight")
        case .strict: return String(localized: "Strict")
        case .localMl: return String(localized: "Word check")
        case .off: return String(localized: "Off")
        }
    }

    private static func description(for mode: SecurityDetectionMode) -> String {
        switch mode {
        case .spotlight:
            return String(localized: """
            Recommended. Frames untrusted web and MCP content as data, and asks before an agent \
            that has seen untrusted content can exfiltrate, delete, or read a secret.
            """)
        case .strict:
            return String(localized: """
            Everything in Spotlight, plus per-line marking of untrusted content for the strongest \
            framing.
            """)
        case .localMl:
            return String(localized: """
            Everything in Spotlight, plus a check that looks for suspicious wording in outside content. \
            When it finds some, the agent must also ask before changing files. It only knows common \
            phrases, so it can miss things.
            """)
        case .off:
            return String(localized: """
            Disables prompt-injection defenses. Only safe for offline sessions with no untrusted \
            inputs and no secrets present.
            """)
        }
    }
}
