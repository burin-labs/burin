//
//  TranscriptStoreEvent.swift
//  BurinCore
//

/// Delta emitted on `TranscriptStore.subscribe()` for non-SwiftUI
/// consumers (CLI, TUI bridge). One event per applied mutation, in
/// commit order.
public enum TranscriptStoreEvent: Sendable {
    /// A new entry was appended at the end of `entries`.
    case appended(TranscriptEntry)
    /// An existing entry was patched in place. `entry` is the post-patch
    /// snapshot (full value) so subscribers don't need a parallel store.
    case updated(id: String, entry: TranscriptEntry)
    /// An existing entry was removed.
    case removed(id: String)
    /// `clear` mutation was applied — entries are now empty.
    case cleared
}
