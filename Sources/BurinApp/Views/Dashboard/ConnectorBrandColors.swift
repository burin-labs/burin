//
//  ConnectorBrandColors.swift
//  burin
//
//  Third-party connector brand hues. These are content, not chrome: a reader
//  identifies GitHub, Linear, and Slack by their own colors, so they
//  stay fixed while the workbench follows the selected theme pack. Burin's own
//  surfaces (Harn) and generic references are chrome and resolve
//  through `BurinColors` at the call site instead.
//
//  `scripts/check-chrome-colors.harn` allowlists this file as the single owner
//  of connector brand values.
//

import SwiftUI

enum ConnectorBrandColors {
    /// GitHub's mark blue.
    static let github = Color(red: 0.13, green: 0.42, blue: 0.85)

    /// Linear's indigo.
    static let linear = Color(red: 0.36, green: 0.38, blue: 0.89)

    /// Slack's green.
    static let slack = Color(red: 0.18, green: 0.65, blue: 0.42)
}
