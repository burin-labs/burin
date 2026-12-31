import Foundation

extension FileHandle {
    /// Waits for the next output; empty at the end. For loops that run as long
    /// as their process: without a pool of its own, every block such a loop has
    /// read stays in memory until the loop ends.
    public func nextOutput() -> Data {
        #if canImport(ObjectiveC)
        return autoreleasepool { availableData }
        #else
        return availableData
        #endif
    }

    /// Reads to the end and keeps nothing, so that a process never blocks on a
    /// full pipe.
    func discardOutput() {
        while !Task.isCancelled, !nextOutput().isEmpty {}
    }
}
