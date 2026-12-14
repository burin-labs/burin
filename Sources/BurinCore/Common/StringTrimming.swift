// StringTrimming.swift
//
// Canonical "collapse-to-nil" helpers for string fields. These two variants
// were reimplemented ~35x across BurinCore and BurinApp; the names below were
// chosen to make the trim-vs-no-trim distinction unmissable at the call site.
//
// CRITICAL: the two helpers are NOT interchangeable.
//   - `trimmedNonEmpty` trims leading/trailing whitespace+newlines BEFORE the
//     empty check and returns the *trimmed* value. Use it for human-entered
//     fields, parsed config, and anywhere surrounding whitespace is noise.
//   - `nilIfEmpty` checks `isEmpty` with NO trimming and returns the value
//     unchanged. Use it where a whitespace-only string is meaningful, or where
//     the source is already known to be trimmed and a re-trim would be wasted.
//
// Migrate each call site to the variant matching its prior behavior exactly;
// never blanket-swap one for the other.

import Foundation

public extension String {
    /// Trims whitespace and newlines, then returns `nil` when the result is
    /// empty. Returns the trimmed (not the original) value otherwise.
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns `nil` when the string is empty, otherwise the string unchanged.
    /// Performs NO trimming — a whitespace-only string is treated as non-empty.
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

public extension Optional where Wrapped == String {
    /// Optional-chaining convenience for ``String/trimmedNonEmpty``.
    var trimmedNonEmpty: String? { self?.trimmedNonEmpty }

    /// Optional-chaining convenience for ``String/nilIfEmpty``.
    var nilIfEmpty: String? { self?.nilIfEmpty }
}
