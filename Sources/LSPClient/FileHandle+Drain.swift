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

#if canImport(ObjectiveC)
/// For the JSON-RPC library's read loop, which is endless and has no pool: given
/// the pipe itself, it keeps every reply in memory until the server stops.
final class PooledFileHandle: FileHandle, @unchecked Sendable {
    private let source: FileHandle

    init(_ source: FileHandle) {
        self.source = source
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var fileDescriptor: Int32 { source.fileDescriptor }

    // What `read(upToCount:)` calls.
    override func __readDataUp(toLength length: Int) throws -> Data {
        try autoreleasepool { try source.read(upToCount: length) ?? Data() }
    }

    override func close() throws { try source.close() }
}
#endif
