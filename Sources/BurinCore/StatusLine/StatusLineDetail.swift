//
//  StatusLineDetail.swift
//  BurinCore
//
//  The IDE half of the status-line detail setting: the same two levels as the
//  TUI, off the same `tui.statusLine` leaf in `~/.burin/config.json`. Which
//  chips a level keeps is one priority floor over the chips' priorities, both
//  generated from `spec/status-line-items.json`.
//

import Foundation

/// How much of the status line to show.
///
/// The raw values are the wire contract shared with the Rust twin
/// (`burin_tui_state::StatusLineDetail`) and with any hand-edited config file.
public enum StatusLineDetail: String, CaseIterable, Codable, Sendable {
    /// Keep what the session is doing; drop how it is configured.
    case simplified
    /// Every chip.
    case standard

    public static let `default`: StatusLineDetail = .standard

    /// Whether `item` is drawn at this level.
    public func shows(_ item: StatusLineItem) -> Bool {
        switch self {
        case .simplified: return item.priority >= StatusLineItem.simplifiedPriorityFloor
        case .standard: return true
        }
    }
}

/// Reader/writer for the `tui.statusLine` leaf, through the same locked,
/// delta-shaped subtree update the TUI uses, so neither surface drops the
/// other's keys.
public enum StatusLineDetailSettings {
    static let keyPath = ["tui", "statusLine"]

    /// Absolute path to the shared machine-global config file.
    public static func configPath() -> String {
        BurinPlatformPaths.burinFile("config.json")
    }

    /// Read the persisted level; any missing, unreadable or unrecognised value
    /// resolves to the shipped `.standard`.
    public static func load(path: String = configPath()) -> StatusLineDetail {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let tui = root[keyPath[0]] as? [String: Any],
              let raw = tui[keyPath[1]] as? String else {
            return .default
        }
        return StatusLineDetail(rawValue: raw) ?? .default
    }

    /// Persist `detail` without disturbing unrelated config keys.
    public static func persist(_ detail: StatusLineDetail, path: String = configPath()) throws {
        _ = try BurinConfigFile.update(
            path: path,
            keyPath: keyPath,
            defaultValue: StatusLineDetail.default.rawValue
        ) { (value: inout String) in
            value = detail.rawValue
        }
    }
}
