import Foundation

final class ManualDateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var dates: [Date]

    init(_ dates: [Date]) {
        self.dates = dates
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        guard !dates.isEmpty else {
            preconditionFailure("ManualDateClock exhausted")
        }
        return dates.removeFirst()
    }
}
