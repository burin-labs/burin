//
//  MutexBox.swift
//  BurinCore
//
//  Cross-platform mutex wrapper that mirrors the public API of
//  OSAllocatedUnfairLock<State> so existing call sites using
//  `.withLock { state in ... }` port unchanged from macOS to Linux.
//
//  On Apple platforms where OSAllocatedUnfairLock exists, this is still
//  implemented with NSLock for simplicity — the modest perf delta vs. an
//  unfair lock is immaterial at our call sites (LSP server registry
//  updates, diagnostics cache writes, workspace-root edits), all of which
//  happen at human interaction rates, not in a hot path.
//

import Foundation

public final class MutexBox<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    public init(initialState: State) {
        self.state = initialState
    }

    @discardableResult
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}
