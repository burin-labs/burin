//
//  LaunchOrigin.swift
//  BurinCore
//
//  Distinguishes a from-source checkout launch from an installed product so
//  setup copy can name a command the audience can actually run.
//

import Foundation

public enum LaunchOrigin: Sendable {
    /// True when this process is not running from a packaged `.app`.
    ///
    /// `swift test` and `swift run` use an xctest / debug binary, so they
    /// count as from-source. A shipped or `make install` app is `.app`.
    public static var isFromSource: Bool {
        isFromSource(bundlePath: Bundle.main.bundlePath)
    }

    public static func isFromSource(bundlePath: String) -> Bool {
        // Xcode.app, Terminal.app, and other host tools also contain `.app`.
        // Only a packaged Burin product is "installed".
        for component in bundlePath.split(separator: "/") where component.hasSuffix(".app") {
            if isProductApp(String(component)) { return false }
        }
        return true
    }

    private static func isProductApp(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "burin.app" || lower.hasPrefix("burin ") && lower.hasSuffix(".app")
    }
}
