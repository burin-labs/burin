import Foundation

extension HarnWorkerStatus {
    /// Lifecycle-terminal states the worker can no longer transition
    /// out of. Mirrors `WorkerEvent::is_terminal` in `harn-vm`.
    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .stopped, .cancelled:
            return true
        case .running, .progressed, .awaitingInput, .suspended:
            return false
        }
    }

    /// Parse a wire status string. Returns `nil` for values outside the
    /// canonical set — callers can render that bucket as "unknown" or
    /// drop the worker from terminal/inbox views.
    public init?(wireValue: String?) {
        guard let raw = wireValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        self.init(rawValue: raw.lowercased())
    }
}
