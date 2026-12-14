//
//  ConversationTitleSupport.swift
//  burin
//
//  Small helper for conversation title generation preferences and cleanup.
//  The conversation flow owns when titles are generated; this file keeps the
//  transformation logic testable without reintroducing a service singleton.
//

import Foundation
import BurinCore

enum ConversationTitleSupport {
    /// Whether sessions are titled at all, from the shared `sessionTitles`
    /// setting in config.json. The terminal reads the same block.
    static func autoGenerateTitlesEnabled(path: String = SessionTitleSettings.configPath()) -> Bool {
        SessionTitleSettings.load(path: path).mode != .off
    }

    /// Turn titling on (keeping a chosen mode) or off in the shared setting.
    static func setAutoGenerateTitles(_ enabled: Bool, path: String = SessionTitleSettings.configPath()) {
        _ = try? SessionTitleSettings.update(path: path) { settings in
            if !enabled {
                settings.mode = .off
            } else if settings.mode == .off {
                settings.mode = SessionTitleSettings().mode
            }
        }
    }

    static func promptSeed(from firstUserMessage: String) -> String {
        guard firstUserMessage.hasPrefix("[") else {
            return firstUserMessage
        }
        let parts = firstUserMessage.components(separatedBy: "```\n\n")
        return parts.count > 1 ? parts.last ?? String(firstUserMessage.prefix(200)) : String(firstUserMessage.prefix(200))
    }

    static func cleanTitle(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (title.hasPrefix("\"") && title.hasSuffix("\"")) || (title.hasPrefix("'") && title.hasSuffix("'")) {
            title = String(title.dropFirst().dropLast())
        }
        if title.hasSuffix(".") {
            title.removeLast()
        }
        if title.count > 50 {
            title = String(title.prefix(47)) + "..."
        }
        return title.isEmpty ? SessionTitleNaming.placeholder : title
    }
}
