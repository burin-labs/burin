//
//  HarnPipeReaderSet.swift
//  BurinCore
//
//  Owns the child pipe read descriptors of a Harn VM subprocess and the
//  threads that drain them.
//

import Foundation

/// Drains a child process's pipe read ends with threads the bridge owns.
///
/// Foundation's `readabilityHandler` is deliberately not used here. It attaches
/// a libdispatch read source to a duplicate of the descriptor, and the
/// descriptor's real lifetime is then split between three parties: the handler
/// setter, the source's asynchronous cancel handler, and `FileHandle`'s own
/// close. On Linux that split is observable as a segmentation fault on the
/// libdispatch manager thread — `_dispatch_event_loop_drain` dereferencing a
/// muxnote for a pipe whose source is being torn down — which reached CI as a
/// signal-11 crash of the Swift test bundle under the Harn bridge suites.
///
/// A blocking reader thread has none of that machinery. `read(2)` returns 0 at
/// EOF, the reader closes the descriptor it alone owns, and the pipe is never
/// registered with libdispatch's event loop at all. The same trade was already
/// made in `HarnCLIProcessRunner` for capture determinism.
///
/// Each reader is the single owner of its descriptor: nothing else in the
/// bridge closes it, so no thread can read a descriptor number another party
/// closed and the process reused.
final class HarnPipeReaderSet: @unchecked Sendable {
    /// 64 KiB matches the default Linux pipe capacity, so a busy VM is drained
    /// in whole-buffer reads instead of many short ones.
    private static let readChunkBytes = 64 * 1024

    private let lock = NSLock()
    private var activeCount = 0
    private var finishedSemaphores: [DispatchSemaphore] = []

    /// True while either reader thread has not yet reached EOF.
    var hasActiveReaders: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeCount > 0
    }

    /// Start draining `handle` on a dedicated thread.
    ///
    /// - Parameters:
    ///   - handle: the pipe read end. The reader closes it after EOF; callers
    ///     must not close it themselves.
    ///   - label: thread name, so a stuck reader is identifiable in a
    ///     backtrace.
    ///   - onEndOfFile: invoked once, after the final byte has been handed to
    ///     `onData` and before the descriptor is closed.
    ///   - onData: invoked for each chunk read, on the reader thread.
    func start(
        handle: FileHandle,
        label: String,
        onEndOfFile: @escaping @Sendable () -> Void = {},
        onData: @escaping @Sendable (Data) -> Void
    ) {
        let descriptor = handle.fileDescriptor
        let finished = DispatchSemaphore(value: 0)
        lock.lock()
        activeCount += 1
        finishedSemaphores.append(finished)
        lock.unlock()

        let thread = Thread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: Self.readChunkBytes)
            readLoop: while true {
                let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                    read(descriptor, raw.baseAddress, raw.count)
                }
                if bytesRead > 0 {
                    onData(Data(buffer[0..<bytesRead]))
                    continue
                }
                if bytesRead == 0 {
                    break readLoop  // EOF: the last writer closed its end.
                }
                if errno == EINTR {
                    continue
                }
                // EBADF or any other terminal read error: stop draining rather
                // than spin. The descriptor close below is still ours to do.
                break readLoop
            }
            onEndOfFile()
            try? handle.close()
            self?.readerDidFinish()
            finished.signal()
        }
        thread.name = label
        // Blocking pipe drains do not need a default 512 KiB+ stack, and a
        // long-lived VM can have several bridges alive at once.
        thread.stackSize = 256 * 1024
        thread.start()
    }

    /// Wait for every reader to reach EOF, bounded by `timeout`.
    ///
    /// A reader that has not finished keeps its descriptor; giving up on the
    /// join never closes a descriptor out from under a blocked `read(2)`.
    func joinAll(timeout: TimeInterval) {
        lock.lock()
        let semaphores = finishedSemaphores
        lock.unlock()
        let deadline = DispatchTime.now() + timeout
        for semaphore in semaphores where semaphore.wait(timeout: deadline) == .success {
            // For the next one who waits.
            semaphore.signal()
        }
    }

    private func readerDidFinish() {
        lock.lock()
        activeCount -= 1
        lock.unlock()
    }
}
