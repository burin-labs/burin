//
//  ErrorFormatting.swift
//  burin
//
//  Shared helpers for consistent user-facing error formatting.
//

import Foundation

enum ErrorFormatting {
    static func message(prefix: String, error: Error) -> String {
        "\(prefix): \(error.localizedDescription)"
    }
}
