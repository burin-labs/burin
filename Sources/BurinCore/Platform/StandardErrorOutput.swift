//
//  StandardErrorOutput.swift
//  BurinCore
//
//  Cross-platform, Swift-6-safe writes to the process's standard error.
//

import Foundation

/// Testable writer used by `writeToStandardError`. Production defaults to
/// `FileHandle.standardError`; tests may install a capture hook.
enum StandardErrorOutput {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var installedWriter: (@Sendable (String) -> Void)?

    static func write(_ message: String) {
        lock.lock()
        let writer = installedWriter
        lock.unlock()
        if let writer {
            writer(message)
            return
        }
        try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
    }

    /// Install a process-wide capture hook. Returns a token that restores the
    /// previous writer when released.
    @discardableResult
    static func installWriter(
        _ writer: @escaping @Sendable (String) -> Void
    ) -> StandardErrorWriterToken {
        lock.lock()
        let previous = installedWriter
        installedWriter = writer
        lock.unlock()
        return StandardErrorWriterToken {
            lock.lock()
            installedWriter = previous
            lock.unlock()
        }
    }
}

final class StandardErrorWriterToken: @unchecked Sendable {
    private let restore: @Sendable () -> Void
    private let once = NSLock()
    private var restored = false

    init(restore: @escaping @Sendable () -> Void) {
        self.restore = restore
    }

    deinit { restoreOnce() }

    func restoreOnce() {
        once.lock()
        defer { once.unlock() }
        guard !restored else { return }
        restored = true
        restore()
    }
}

/// Write `message` to standard error.
///
/// Avoids the C global `stderr`, which is a top-level mutable `var` on Glibc
/// (Linux) and therefore "not concurrency-safe because it involves shared
/// mutable state" under Swift 6 strict concurrency. `FileHandle.standardError`
/// is a type-level accessor (not a mutable global) and is safe to use for a
/// synchronous write from any isolation domain.
func writeToStandardError(_ message: String) {
    StandardErrorOutput.write(message)
}
