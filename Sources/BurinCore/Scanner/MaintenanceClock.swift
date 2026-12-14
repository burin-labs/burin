//
//  MaintenanceClock.swift
//  BurinCore
//
//  Pluggable clock + scheduler abstraction for the incremental context
//  maintenance coordinator. Production wires the wall-clock backend; tests
//  pass a virtual clock so behavior is determined by enqueue ordering and
//  explicit time advancement rather than dispatch-source races.
//

import Foundation

public protocol MaintenanceCancellable: AnyObject, Sendable {
    func cancel()
}

public struct MaintenanceClock: Sendable {
    public let now: @Sendable () -> Date
    public let schedule: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> any MaintenanceCancellable

    public init(
        now: @escaping @Sendable () -> Date,
        schedule: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> any MaintenanceCancellable
    ) {
        self.now = now
        self.schedule = schedule
    }

    /// Wall-clock backend that fires handlers on `queue` via `DispatchSource`.
    public static func wallClock(queue: DispatchQueue) -> MaintenanceClock {
        MaintenanceClock(
            now: { Date() },
            schedule: { delay, handler in
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + delay)
                timer.setEventHandler(handler: handler)
                timer.resume()
                return DispatchTimerCancellable(timer: timer)
            }
        )
    }
}

private final class DispatchTimerCancellable: MaintenanceCancellable, @unchecked Sendable {
    private let timer: DispatchSourceTimer

    init(timer: DispatchSourceTimer) {
        self.timer = timer
    }

    func cancel() {
        timer.cancel()
    }
}
